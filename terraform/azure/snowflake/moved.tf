# The Snowflake objects that moved into core (core.tf) when this module switched to it. Without
# these, upgrading would destroy and recreate them, and recreating an Iceberg table deletes its data.
# Keep them permanently: customers can upgrade from any earlier version. A block without an index
# moves every count / for_each instance.
#
# No downgrade past this switch: an earlier version doesn't know module.core and would destroy and
# recreate these objects.

moved {
  from = snowflake_database.lakehouse
  to   = module.core.snowflake_database.lakehouse
}

moved {
  from = snowflake_schema.lakehouse
  to   = module.core.snowflake_schema.lakehouse
}

moved {
  from = snowflake_resource_monitor.lakehouse
  to   = module.core.snowflake_resource_monitor.lakehouse
}

moved {
  from = snowflake_warehouse.lakehouse
  to   = module.core.snowflake_warehouse.lakehouse
}

moved {
  from = snowflake_warehouse.query
  to   = module.core.snowflake_warehouse.query
}

moved {
  from = snowflake_email_notification_integration.task_failures
  to   = module.core.snowflake_email_notification_integration.task_failures
}

moved {
  from = snowflake_execute.alert_viewer
  to   = module.core.snowflake_execute.alert_viewer
}

moved {
  from = snowflake_alert.task_failures
  to   = module.core.snowflake_alert.task_failures
}

moved {
  from = snowflake_external_table.raw_telemetry
  to   = module.core.snowflake_external_table.raw_telemetry
}

moved {
  from = snowflake_external_table.export_src
  to   = module.core.snowflake_external_table.export_src
}

moved {
  from = snowflake_iceberg_table.agent_events
  to   = module.core.snowflake_iceberg_table.agent_events
}

moved {
  from = snowflake_iceberg_table.export
  to   = module.core.snowflake_iceberg_table.export
}

moved {
  from = snowflake_task.ingest
  to   = module.core.snowflake_task.ingest
}

moved {
  from = snowflake_task.export_mirror
  to   = module.core.snowflake_task.export_mirror
}

moved {
  from = snowflake_account_role.reader
  to   = module.core.snowflake_account_role.reader
}

moved {
  from = snowflake_grant_account_role.reader
  to   = module.core.snowflake_grant_account_role.reader
}

moved {
  from = snowflake_grant_privileges_to_account_role.reader_database
  to   = module.core.snowflake_grant_privileges_to_account_role.reader_database
}

moved {
  from = snowflake_grant_privileges_to_account_role.reader_schema
  to   = module.core.snowflake_grant_privileges_to_account_role.reader_schema
}

moved {
  from = snowflake_grant_privileges_to_account_role.reader_tables
  to   = module.core.snowflake_grant_privileges_to_account_role.reader_tables
}

moved {
  from = snowflake_grant_privileges_to_account_role.reader_future_tables
  to   = module.core.snowflake_grant_privileges_to_account_role.reader_future_tables
}

moved {
  from = snowflake_grant_privileges_to_account_role.reader_tasks
  to   = module.core.snowflake_grant_privileges_to_account_role.reader_tasks
}

moved {
  from = snowflake_grant_privileges_to_account_role.reader_future_tasks
  to   = module.core.snowflake_grant_privileges_to_account_role.reader_future_tasks
}

moved {
  from = snowflake_grant_privileges_to_account_role.reader_warehouse
  to   = module.core.snowflake_grant_privileges_to_account_role.reader_warehouse
}

moved {
  from = snowflake_grant_privileges_to_account_role.reader_query_warehouse
  to   = module.core.snowflake_grant_privileges_to_account_role.reader_query_warehouse
}

moved {
  from = snowflake_service_user.query
  to   = module.core.snowflake_service_user.query
}

moved {
  from = snowflake_grant_account_role.query_user
  to   = module.core.snowflake_grant_account_role.query_user
}

moved {
  from = snowflake_oauth_integration_for_custom_clients.dashboards
  to   = module.core.snowflake_oauth_integration_for_custom_clients.dashboards
}

moved {
  from = snowflake_execute.dashboards_roles
  to   = module.core.snowflake_execute.dashboards_roles
}

moved {
  from = snowflake_execute.dashboards_lookup
  to   = module.core.snowflake_execute.dashboards_lookup
}

moved {
  from = snowflake_external_oauth_integration.dashboards
  to   = module.core.snowflake_external_oauth_integration.dashboards
}

moved {
  from = snowflake_account_role.dashboard
  to   = module.core.snowflake_account_role.dashboard
}

moved {
  from = snowflake_grant_account_role.dashboard_reader
  to   = module.core.snowflake_grant_account_role.dashboard_reader
}

moved {
  from = snowflake_grant_account_role.dashboard_users
  to   = module.core.snowflake_grant_account_role.dashboard_users
}
