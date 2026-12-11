output "dataset_id" {
  description = "BigQuery dataset holding the lakehouse tables."
  value       = google_bigquery_dataset.lakehouse.dataset_id
}

output "agent_events_fqn" {
  description = "Fully qualified table name for GoogleSQL."
  value       = "${local.project}.${var.dataset_id}.agent_events"
}

output "exports_root" {
  description = "Where TraceForce's export job writes <table>/dt=YYYY-MM-DD/<HHMMSS>.jsonl.gz"
  value       = local.exports_root
}

output "logs_bucket" {
  description = "The logs bucket, for the AI finding reviewer module (terraform/gcp-finding-reviewer)."
  value       = var.logs_bucket
}

output "logs_prefix" {
  description = "TraceForce's key prefix in the logs bucket, for the AI finding reviewer module: its access stops there."
  value       = var.logs_prefix
}

output "bigquery_connection" {
  description = "The BigQuery connection agent_events is read through, for the AI finding reviewer module."
  value = {
    connection_id = google_bigquery_connection.gcs.connection_id
    location      = google_bigquery_connection.gcs.location
  }
}
