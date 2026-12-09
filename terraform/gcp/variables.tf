# --- Values from your TraceForce Storage Provider setup (Settings renders this block) ---

variable "logs_bucket" {
  description = "GCS bucket TraceForce writes agent activity logs to (the Storage Provider you configured in TraceForce Settings). No gs:// prefix."
  type        = string
}

variable "logs_prefix" {
  description = "Key prefix configured for TraceForce in that bucket (may be empty). No leading or trailing slash."
  type        = string
  default     = ""
  validation {
    condition     = !startswith(var.logs_prefix, "/") && !endswith(var.logs_prefix, "/")
    error_message = "logs_prefix must not start or end with '/'."
  }
}

variable "dataset_id" {
  description = "BigQuery dataset that holds the lakehouse tables. Fixed name assumed by the skill and docs; change only if it collides."
  type        = string
  default     = "traceforce_lakehouse"
}

variable "lookback_days" {
  description = "How many upload-day folders the hourly ingest reads (today plus the days before). 3 is plenty on the schedule; raise for a manual catch-up after an outage."
  type        = number
  default     = 3
  validation {
    condition     = var.lookback_days >= 1 && var.lookback_days == floor(var.lookback_days)
    error_message = "lookback_days must be a whole number >= 1."
  }
}

# --- Only when a separate team will query (they get read-only access to the dataset) ---

variable "query_members" {
  description = "GCP IAM members granted read-only (roles/bigquery.dataViewer) on the dataset, e.g. [\"group:security@acme.com\"] or [\"serviceAccount:...\"]. For when the people running Claude Code query from their own project. They also need roles/bigquery.jobUser in THEIR project (not granted here). Empty = no grant."
  type        = list(string)
  default     = []
}

# --- Only with the AI finding reviewer (finding_reviewer.tf; the TraceForce console renders this) ---

variable "finding_reviewer" {
  description = "Runs the AI finding reviewer in this project. image is the reviewer image the console gives; traceforce_client_id is one of your TraceForce API clients (Settings > API Clients); region is where the job and its schedule run. Null = no reviewer."
  type = object({
    image                = string
    traceforce_api_url   = string
    traceforce_client_id = string
    region               = optional(string, "us-central1")
  })
  default = null
}

variable "finding_reviewer_client_secret" {
  description = "Client secret of that TraceForce API client. Kept in this project's Secret Manager and in the Terraform state."
  type        = string
  default     = null
  sensitive   = true
}
