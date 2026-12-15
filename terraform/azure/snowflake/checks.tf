# Creating the Iceberg tables (and the alert's grant, compute.tf) needs a warehouse in Terraform's
# own Snowflake session, before this module's warehouse exists. No data source exposes the
# session's warehouse, so this is checked during apply; CURRENT_WAREHOUSE() needs no warehouse
# itself. The Iceberg storage account, the storage integration and the external volume wait for it
# (and the role assignments and Iceberg tables wait for those), so a failure stops before any of
# them and before the admin-consent step. The database, schema and warehouse may already exist by
# then; rerunning apply after the fix continues from there.
resource "snowflake_execute" "session_warehouse" {
  execute = "SELECT 1"
  revert  = "SELECT 1"
  query   = "SELECT COALESCE(CURRENT_WAREHOUSE(), '') AS WAREHOUSE"

  lifecycle {
    postcondition {
      condition     = length(self.query_results) > 0 && try(self.query_results[0]["WAREHOUSE"], "") != ""
      error_message = "Terraform's Snowflake session has no warehouse (or this check's query failed), and creating the Iceberg tables needs one (this module's own warehouse doesn't exist yet). Give the deploy user a default warehouse: ALTER USER <deploy user> SET DEFAULT_WAREHOUSE = <an existing warehouse>; or set warehouse = \"<an existing warehouse>\" in the snowflake provider block. Then run terraform apply again; it continues where it stopped."
    }
  }
}
