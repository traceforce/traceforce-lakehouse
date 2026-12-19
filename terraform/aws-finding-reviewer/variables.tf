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

variable "logs_kms_key_arn" {
  description = "The logs bucket's customer-managed KMS key (module.traceforce_lakehouse.logs_kms_key_arn), null for SSE-S3: the reviewer decrypts the evidence and encrypts its explanation files with it."
  type        = string
  default     = null
}

variable "athena_workgroup" {
  description = "The lakehouse's Athena workgroup (module.traceforce_lakehouse.athena_workgroup)."
  type        = string
}

variable "agent_events_fqn" {
  description = "The lakehouse's agent_events table for Athena (module.traceforce_lakehouse.agent_events_fqn): the reviewer reads the sessions there."
  type        = string

  validation {
    condition     = can(regex("^\"[^\"]+\"\\.\"[^\"]+\"\\.\"[^\"]+\"$", var.agent_events_fqn))
    error_message = "agent_events_fqn is \"catalog\".\"namespace\".\"table\", as the lakehouse module writes it."
  }
}

variable "query_policy_json" {
  description = "The lakehouse's read-only query policy (module.traceforce_lakehouse.query_policy_json), attached to the reviewer's role."
  type        = string
}

# --- Rendered by the TraceForce console ---

variable "reviewer_zip" {
  description = "Path to the reviewer package (reviewer.zip) the TraceForce console gives."
  type        = string
  default     = "reviewer.zip"
}

variable "traceforce_api_url" {
  description = "The TraceForce API, e.g. https://api.traceforce.co."
  type        = string
}

variable "traceforce_client_id" {
  description = "Client ID of one of your TraceForce API clients (Settings > API Clients). Stored in this account's Secrets Manager secret and in the Terraform state."
  type        = string
  sensitive   = true

  validation {
    condition     = length(trimspace(var.traceforce_client_id)) > 0
    error_message = "traceforce_client_id must not be empty."
  }
}

variable "traceforce_client_secret" {
  description = "Client secret of that TraceForce API client. Stored in this account's Secrets Manager secret and in the Terraform state."
  type        = string
  sensitive   = true

  validation {
    condition     = length(trimspace(var.traceforce_client_secret)) > 0
    error_message = "traceforce_client_secret must not be empty."
  }
}
