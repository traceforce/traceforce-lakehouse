# TraceForce finding reviewer: a Cloud Run job that runs hourly. It claims findings from TraceForce, reads their
# session from the lakehouse's agent_events and their evidence from the logs bucket, asks Gemini on Vertex AI in this
# project (in the lakehouse's US or EU multi-region), writes an explanation file next to the evidence and reports a
# verdict. Limits (conversations per claim, daily calls) are TraceForce settings, not inputs here.

data "google_project" "this" {}

locals {
  project       = data.google_project.this.project_id
  reviewer_name = "traceforce-finding-reviewer"
  # The job runs where the lakehouse is: its region, or a region in its multi-region.
  reviewer_region = lookup({ US = "us-central1", EU = "europe-west1" }, upper(var.bigquery_connection.location), lower(var.bigquery_connection.location))
  # The job's timeout: 30 minutes, under the hourly schedule, so runs never overlap. It is the maximum on AWS Lambda,
  # where the AWS version runs, so every cloud claims for the same window. The job gets the same value
  # (JOB_TIMEOUT_SECONDS): it stops claiming 10 minutes before it and finishes what it claimed.
  reviewer_timeout_seconds = 1800
}

resource "google_project_service" "reviewer_apis" {
  for_each           = toset(["run.googleapis.com", "cloudscheduler.googleapis.com", "aiplatform.googleapis.com", "secretmanager.googleapis.com"])
  service            = each.value
  disable_on_destroy = false
}

# The job's identity: Gemini on Vertex, queries on agent_events, objects in the logs bucket, its secret. Nothing else.
resource "google_service_account" "reviewer" {
  account_id   = local.reviewer_name
  display_name = "TraceForce finding reviewer"
}

resource "google_project_iam_member" "reviewer" {
  for_each = toset(["roles/aiplatform.user", "roles/bigquery.jobUser"])
  project  = local.project
  role     = each.value
  member   = google_service_account.reviewer.member
}

resource "google_bigquery_dataset_iam_member" "reviewer" {
  dataset_id = var.dataset_id
  role       = "roles/bigquery.dataViewer"
  member     = google_service_account.reviewer.member
}

# agent_events is a managed Iceberg table: reading it also needs the lakehouse's connection.
resource "google_bigquery_connection_iam_member" "reviewer" {
  connection_id = var.bigquery_connection.connection_id
  location      = var.bigquery_connection.location
  role          = "roles/bigquery.connectionUser"
  member        = google_service_account.reviewer.member
}

# Reads the evidence objects and writes the explanation files next to them, under TraceForce's prefix only. The job
# reads and writes by name and never lists. IAM conditions on a bucket need uniform bucket-level access.
resource "google_storage_bucket_iam_member" "reviewer" {
  bucket = var.logs_bucket
  role   = "roles/storage.objectUser"
  member = google_service_account.reviewer.member

  dynamic "condition" {
    for_each = var.logs_prefix == "" ? [] : [var.logs_prefix]
    content {
      title       = "traceforce-prefix-only"
      description = "Only the objects under TraceForce's prefix"
      expression  = "resource.name.startsWith(\"projects/_/buckets/${var.logs_bucket}/objects/${condition.value}/\")"
    }
  }
}

# The org's API client, as one secret (client ID and secret), like the collectors.
resource "google_secret_manager_secret" "reviewer_credential" {
  depends_on = [google_project_service.reviewer_apis]
  secret_id  = "${local.reviewer_name}-credential"
  replication {
    auto {}
  }
}

resource "google_secret_manager_secret_version" "reviewer_credential" {
  secret = google_secret_manager_secret.reviewer_credential.id
  secret_data = jsonencode({
    client_id     = var.traceforce_client_id
    client_secret = var.traceforce_client_secret
  })
}

resource "google_secret_manager_secret_iam_member" "reviewer" {
  secret_id = google_secret_manager_secret.reviewer_credential.id
  role      = "roles/secretmanager.secretAccessor"
  member    = google_service_account.reviewer.member
}

resource "google_cloud_run_v2_job" "reviewer" {
  depends_on          = [google_project_service.reviewer_apis, google_secret_manager_secret_version.reviewer_credential, google_secret_manager_secret_iam_member.reviewer]
  name                = local.reviewer_name
  location            = local.reviewer_region
  deletion_protection = false

  template {
    template {
      service_account = google_service_account.reviewer.email
      timeout         = "${local.reviewer_timeout_seconds}s"
      # A retry would claim a second batch; the reviewer refuses one anyway. TraceForce hands out unreported findings again.
      max_retries = 0

      containers {
        image = var.image
        resources {
          limits = { cpu = "1", memory = "2Gi" } # 4 conversations at a time, each up to 50,000 session rows
        }
        env {
          name  = "GOMEMLIMIT" # under the 2Gi limit: Go's GC frees memory harder before the job runs out
          value = "1800MiB"
        }
        env {
          name  = "GCP_PROJECT"
          value = local.project
        }
        env {
          name  = "LAKE" # the lakehouse's engine
          value = "bigquery"
        }
        env {
          name  = "BIGQUERY_DATASET"
          value = var.dataset_id
        }
        env {
          name  = "REVIEW_BUCKET"
          value = var.logs_bucket
        }
        env {
          name  = "JOB_TIMEOUT_SECONDS"
          value = tostring(local.reviewer_timeout_seconds)
        }
        env {
          name  = "TRACEFORCE_API_URL"
          value = var.traceforce_api_url
        }
        env {
          name = "TRACEFORCE_CREDENTIAL" # {"client_id": ..., "client_secret": ...}
          value_source {
            secret_key_ref {
              secret  = google_secret_manager_secret.reviewer_credential.secret_id
              version = "latest"
            }
          }
        }
      }
    }
  }
}

# Cloud Scheduler runs the job as its own account, which may only run this job.
resource "google_service_account" "reviewer_scheduler" {
  account_id   = "traceforce-reviewer-scheduler"
  display_name = "TraceForce finding reviewer schedule"
}

resource "google_cloud_run_v2_job_iam_member" "reviewer_scheduler" {
  name     = google_cloud_run_v2_job.reviewer.name
  location = local.reviewer_region
  role     = "roles/run.invoker"
  member   = google_service_account.reviewer_scheduler.member
}

# New IAM grants take a few minutes to reach every Google service. A run before that gets 403 from Vertex AI or
# BigQuery, and each of its findings loses one of its two tries. Thus the schedule starts after this wait, and apply
# returns after it, so a manual run right after apply works too. Same wait as the lakehouse module (terraform/gcp).
resource "time_sleep" "iam_propagation" {
  depends_on = [
    google_project_iam_member.reviewer,
    google_bigquery_dataset_iam_member.reviewer,
    google_bigquery_connection_iam_member.reviewer,
    google_storage_bucket_iam_member.reviewer,
    google_secret_manager_secret_iam_member.reviewer,
    google_cloud_run_v2_job_iam_member.reviewer_scheduler,
  ]
  triggers        = { sa = google_service_account.reviewer.member }
  create_duration = "180s"
}

resource "google_cloud_scheduler_job" "reviewer" {
  depends_on = [time_sleep.iam_propagation]
  name       = local.reviewer_name
  region     = local.reviewer_region
  schedule   = "0 * * * *"
  time_zone  = "Etc/UTC"

  retry_config {
    retry_count = 0 # the next run is an hour away
  }

  http_target {
    http_method = "POST"
    uri         = "https://run.googleapis.com/v2/projects/${local.project}/locations/${local.reviewer_region}/jobs/${google_cloud_run_v2_job.reviewer.name}:run"
    oauth_token {
      service_account_email = google_service_account.reviewer_scheduler.email
      scope                 = "https://www.googleapis.com/auth/cloud-platform"
    }
  }
}
