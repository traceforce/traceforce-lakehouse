# Child module: the caller's root configuration supplies the azurerm, azuread and snowflake
# providers (and therefore the Azure credentials and Snowflake connection) and the state
# backend. Creating the Iceberg tables needs a warehouse in Terraform's session, before this
# module's warehouse exists: the deploy user's default warehouse, or the provider's warehouse
# argument. See README, "Azure (Snowflake)".
terraform {
  required_version = ">= 1.5"
  required_providers {
    azurerm = {
      source  = "hashicorp/azurerm"
      version = ">= 4.31.0, < 5.0.0" # azurerm_function_app_flex_consumption with https_only (dashboard_relay.tf); also storage_account_id on azurerm_storage_container
    }
    azuread = {
      source  = "hashicorp/azuread"
      version = "~> 3.0"
    }
    snowflake = {
      source  = "snowflakedb/snowflake"
      version = ">= 2.19.0, < 3.0.0" # first release with snowflake_iceberg_table and non-preview Azure stage/integration resources
    }
    archive = {
      source  = "hashicorp/archive"
      version = ">= 2.4"
    }
    time = {
      source  = "hashicorp/time"
      version = ">= 0.9"
    }
  }
}
