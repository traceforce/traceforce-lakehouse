# A stage authenticates through a STORAGE INTEGRATION; the external volume cannot serve it.
# Scoped to the raw container only, so it grants nothing on the Iceberg side.
resource "snowflake_storage_integration_azure" "raw" {
  depends_on                = [snowflake_execute.session_warehouse] # checks.tf: fail fast
  name                      = "traceforce_lakehouse_raw"
  storage_allowed_locations = [local.container_root]
  azure_tenant_id           = data.azuread_client_config.current.tenant_id
  enabled                   = true
}

resource "snowflake_stage_external_azure" "raw" {
  name                = "raw_landing_zone"
  database            = module.core.database_name
  schema              = module.core.schema_name
  url                 = local.container_root
  storage_integration = snowflake_storage_integration_azure.raw.name

  file_format {
    json {}
  }
}

# The external tables reading this stage are in core (external_tables.tf); core.tf passes it their
# locations.
