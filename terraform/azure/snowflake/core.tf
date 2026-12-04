# The Snowflake objects that don't depend on the cloud: database, warehouse, tables, Tasks, alert
# and reader access. This module supplies the Azure side. No depends_on on this block: the stage
# needs core's schema and core's external tables need the stage, which is fine resource by resource
# but would be a cycle at module level. moved.tf moves an existing deployment's objects into it.
module "core" {
  source = "../../snowflake/core"

  external_volume_name = snowflake_external_volume.lakehouse.name
  # The same locations the external tables had before they moved into core: a different string
  # would replace them.
  telemetry_location      = "@${snowflake_stage_external_azure.raw.fully_qualified_name}/${local.prefix_slash}telemetry/"
  exports_location_prefix = "@${snowflake_stage_external_azure.raw.fully_qualified_name}/${local.prefix_slash}_traceforce/lakehouse/exports/"
  raw_ready               = time_sleep.raw_reader_propagation.id
  iceberg_ready           = time_sleep.iceberg_write_propagation.id

  warehouse_size            = var.warehouse_size
  query_warehouse_size      = var.query_warehouse_size
  alarm_notification_email  = var.alarm_notification_email
  lookback_days             = var.lookback_days
  reader_users              = var.reader_users
  credit_notification_users = var.credit_notification_users
  query_user_public_key     = var.query_user_public_key
  dashboard_sign_in         = var.dashboard_sign_in
}
