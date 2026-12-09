# AI finding reviewer (traceforce-scout cloud/finding-reviewer): a Cloud Run job that runs every 15 minutes. It
# claims findings from TraceForce, reads their session from agent_events and their evidence from the logs bucket,
# asks Claude on Vertex AI in this project, writes an explanation file next to the evidence and reports a verdict.
# Limits (conversations per run, daily calls) are TraceForce settings, not inputs here. Created only with
# finding_reviewer set.

locals {
  reviewer_enabled = var.finding_reviewer != null
  reviewer_name    = "traceforce-finding-reviewer"
  reviewer_region  = try(var.finding_reviewer.region, "")
}

resource "google_project_service" "reviewer_apis" {
  for_each           = local.reviewer_enabled ? toset(["run.googleapis.com", "cloudscheduler.googleapis.com", "aiplatform.googleapis.com", "secretmanager.googleapis.com"]) : toset([])
  service            = each.value
  disable_on_destroy = false
}

# The job's identity: Claude on Vertex, queries on agent_events, objects in the logs bucket, its secret. Nothing else.
resource "google_service_account" "reviewer" {
  count        = local.reviewer_enabled ? 1 : 0
  account_id   = local.reviewer_name
  display_name = "TraceForce finding reviewer"
}

resource "google_project_iam_member" "reviewer" {
  for_each = local.reviewer_enabled ? toset(["roles/aiplatform.user", "roles/bigquery.jobUser"]) : toset([])
  project  = local.project
  role     = each.value
  member   = google_service_account.reviewer[0].member
}

resource "google_bigquery_dataset_iam_member" "reviewer" {
  count      = local.reviewer_enabled ? 1 : 0
  dataset_id = google_bigquery_dataset.lakehouse.dataset_id
  role       = "roles/bigquery.dataViewer"
  member     = google_service_account.reviewer[0].member
}

# agent_events is a managed Iceberg table: reading it also needs the connection (as sharing.tf).
resource "google_bigquery_connection_iam_member" "reviewer" {
  count         = local.reviewer_enabled ? 1 : 0
  connection_id = google_bigquery_connection.gcs.connection_id
  location      = google_bigquery_connection.gcs.location
  role          = "roles/bigquery.connectionUser"
  member        = google_service_account.reviewer[0].member
}

# Reads the evidence objects and writes the explanation files next to them.
resource "google_storage_bucket_iam_member" "reviewer" {
  count  = local.reviewer_enabled ? 1 : 0
  bucket = var.logs_bucket
  role   = "roles/storage.objectUser"
  member = google_service_account.reviewer[0].member
}

resource "google_secret_manager_secret" "reviewer_client_secret" {
  count      = local.reviewer_enabled ? 1 : 0
  depends_on = [google_project_service.reviewer_apis]
  secret_id  = "${local.reviewer_name}-client-secret"
  replication {
    auto {}
  }
}

resource "google_secret_manager_secret_version" "reviewer_client_secret" {
  count       = local.reviewer_enabled ? 1 : 0
  secret      = google_secret_manager_secret.reviewer_client_secret[0].id
  secret_data = var.finding_reviewer_client_secret

  lifecycle {
    precondition {
      condition     = var.finding_reviewer_client_secret != null && var.finding_reviewer_client_secret != ""
      error_message = "finding_reviewer_client_secret must be set with finding_reviewer."
    }
  }
}

resource "google_secret_manager_secret_iam_member" "reviewer" {
  count     = local.reviewer_enabled ? 1 : 0
  secret_id = google_secret_manager_secret.reviewer_client_secret[0].id
  role      = "roles/secretmanager.secretAccessor"
  member    = google_service_account.reviewer[0].member
}

resource "google_cloud_run_v2_job" "reviewer" {
  count               = local.reviewer_enabled ? 1 : 0
  depends_on          = [google_project_service.reviewer_apis, google_secret_manager_secret_version.reviewer_client_secret, google_secret_manager_secret_iam_member.reviewer]
  name                = local.reviewer_name
  location            = local.reviewer_region
  deletion_protection = false

  template {
    template {
      service_account = google_service_account.reviewer[0].email
      # 14 minutes, under the 15-minute schedule, so runs never overlap. The reviewer stops reviewing at 12 and reports.
      timeout = "840s"
      # A retry would claim a second batch; the reviewer refuses one anyway. TraceForce hands out unreported findings again.
      max_retries = 0

      containers {
        image = var.finding_reviewer.image
        resources {
          limits = { cpu = "1", memory = "2Gi" } # 4 conversations at a time, each up to 50,000 session rows
        }
        env {
          name  = "GCP_PROJECT"
          value = local.project
        }
        env {
          name  = "REVIEW_BUCKET"
          value = var.logs_bucket
        }
        env {
          name  = "TRACEFORCE_API_URL"
          value = var.finding_reviewer.traceforce_api_url
        }
        env {
          name  = "TRACEFORCE_CLIENT_ID"
          value = var.finding_reviewer.traceforce_client_id
        }
        env {
          name = "TRACEFORCE_CLIENT_SECRET"
          value_source {
            secret_key_ref {
              secret  = google_secret_manager_secret.reviewer_client_secret[0].secret_id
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
  count        = local.reviewer_enabled ? 1 : 0
  account_id   = "traceforce-reviewer-scheduler"
  display_name = "TraceForce finding reviewer schedule"
}

resource "google_cloud_run_v2_job_iam_member" "reviewer_scheduler" {
  count    = local.reviewer_enabled ? 1 : 0
  name     = google_cloud_run_v2_job.reviewer[0].name
  location = local.reviewer_region
  role     = "roles/run.invoker"
  member   = google_service_account.reviewer_scheduler[0].member
}

resource "google_cloud_scheduler_job" "reviewer" {
  count      = local.reviewer_enabled ? 1 : 0
  depends_on = [google_cloud_run_v2_job_iam_member.reviewer_scheduler]
  name       = local.reviewer_name
  region     = local.reviewer_region
  schedule   = "*/15 * * * *"
  time_zone  = "Etc/UTC"

  retry_config {
    retry_count = 0 # the next run is 15 minutes away
  }

  http_target {
    http_method = "POST"
    uri         = "https://run.googleapis.com/v2/projects/${local.project}/locations/${local.reviewer_region}/jobs/${google_cloud_run_v2_job.reviewer[0].name}:run"
    oauth_token {
      service_account_email = google_service_account.reviewer_scheduler[0].email
      scope                 = "https://www.googleapis.com/auth/cloud-platform"
    }
  }
}
