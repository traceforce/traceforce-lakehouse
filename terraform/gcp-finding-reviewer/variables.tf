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
  description = "The lakehouse dataset (module.traceforce_lakehouse.dataset_id): the reviewer reads agent_events there."
  type        = string
}

variable "bigquery_connection" {
  description = "The lakehouse's BigQuery connection (module.traceforce_lakehouse.bigquery_connection): agent_events is read through it."
  type = object({
    connection_id = string
    location      = string
  })

  # The reviewer calls Gemini in the us or eu multi-region, the only Vertex AI locations that keep the lakehouse's data
  # in its region (the reviewer's VertexLocation). Elsewhere every run fails at startup, so apply refuses. The EU
  # regions are those in EU member states: London and Zurich are not.
  validation {
    condition = (
      contains(["us", "eu"], lower(var.bigquery_connection.location)) ||
      startswith(lower(var.bigquery_connection.location), "us-") ||
      contains(["europe-central2", "europe-north1", "europe-north2", "europe-southwest1", "europe-west1", "europe-west3",
      "europe-west4", "europe-west8", "europe-west9", "europe-west10", "europe-west12"], lower(var.bigquery_connection.location))
    )
    error_message = "The AI finding reviewer needs a lakehouse in the US or the EU: Gemini on Vertex AI has no endpoint that keeps the data in ${var.bigquery_connection.location}. Remove the finding reviewer module from main.tf."
  }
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
