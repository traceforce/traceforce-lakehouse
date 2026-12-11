# --- From the lakehouse module (module.traceforce_lakehouse outputs) ---

variable "logs_bucket" {
  description = "The lakehouse's logs bucket (module.traceforce_lakehouse.logs_bucket): the reviewer reads the evidence there and writes its explanation files next to it."
  type        = string
}

variable "logs_prefix" {
  description = "TraceForce's key prefix in the logs bucket (module.traceforce_lakehouse.logs_prefix). The reviewer may use only the objects under it."
  type        = string

  validation {
    condition     = !startswith(var.logs_prefix, "/") && !endswith(var.logs_prefix, "/")
    error_message = "logs_prefix must not start or end with '/'."
  }
}

variable "dataset_id" {
  description = "The lakehouse dataset (module.traceforce_lakehouse.dataset_id)."
  type        = string

  validation {
    condition     = var.dataset_id == "traceforce_lakehouse"
    error_message = "The reviewer reads the traceforce_lakehouse dataset: keep the lakehouse module's default dataset_id."
  }
}

variable "bigquery_connection" {
  description = "The lakehouse's BigQuery connection (module.traceforce_lakehouse.bigquery_connection): agent_events is read through it."
  type = object({
    connection_id = string
    location      = string
  })
}

# --- Rendered by the TraceForce console ---

variable "image" {
  description = "The reviewer image the TraceForce console gives."
  type        = string
}

variable "traceforce_api_url" {
  description = "The TraceForce API, e.g. https://api.traceforce.co."
  type        = string
}

variable "traceforce_client_id" {
  description = "Client ID of one of your TraceForce API clients (Settings > API Clients). Stored in this project's Secret Manager secret and in the Terraform state."
  type        = string
  sensitive   = true

  validation {
    condition     = length(trimspace(var.traceforce_client_id)) > 0
    error_message = "traceforce_client_id must not be empty."
  }
}

variable "traceforce_client_secret" {
  description = "Client secret of that TraceForce API client. Stored in this project's Secret Manager secret and in the Terraform state."
  type        = string
  sensitive   = true

  validation {
    condition     = length(trimspace(var.traceforce_client_secret)) > 0
    error_message = "traceforce_client_secret must not be empty."
  }
}
