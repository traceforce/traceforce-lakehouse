# The session-warehouse check (checks.tf), with mocked providers (no Azure or Snowflake access).
# Terraform's Snowflake session has no warehouse, so apply stops at the check: nothing that waits for
# it (the Iceberg storage account, the storage integration, the external volume) is created.
#
#   cd terraform/azure/snowflake && terraform init -backend=false && terraform test
#
# Needs Terraform >= 1.7 (mock providers).

mock_provider "azurerm" {
  mock_data "azurerm_client_config" {
    defaults = { subscription_id = "00000000-0000-0000-0000-000000000001", tenant_id = "00000000-0000-0000-0000-000000000002" }
  }
  mock_data "azurerm_resources" {
    defaults = { resources = [{ location = "eastus2", name = "acmelogs", id = "/x", type = "Microsoft.Storage/storageAccounts", tags = {}, resource_group_name = "rg" }] }
  }
}
mock_provider "azuread" {}
mock_provider "time" {}

mock_provider "snowflake" {
  mock_resource "snowflake_execute" {
    defaults = { query_results = [{ WAREHOUSE = "" }] }
  }
  # The provider validates identifier formats even when mocked, so the qualified names are realistic.
  mock_resource "snowflake_database" {
    defaults = { fully_qualified_name = "\"traceforce_lakehouse\"" }
  }
  mock_resource "snowflake_schema" {
    defaults = { fully_qualified_name = "\"traceforce_lakehouse\".\"traceforce\"" }
  }
  mock_resource "snowflake_account_role" {
    defaults = { fully_qualified_name = "\"traceforce_lakehouse_reader\"" }
  }
  mock_resource "snowflake_warehouse" {
    defaults = { fully_qualified_name = "\"traceforce_lakehouse\"" }
  }
}

variables {
  logs_storage_account_name    = "acmelogs"
  logs_resource_group_name     = "rg-logs"
  logs_container_name          = "logs"
  iceberg_storage_account_name = "acmeiceberg"
}

run "refuses_session_without_warehouse" {
  expect_failures = [snowflake_execute.session_warehouse]
}
