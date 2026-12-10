terraform {
  required_version = ">= 1.9"

  required_providers {
    databricks = {
      source  = "databricks/databricks"
      version = "~> 1.147"
    }
    fabric = {
      source  = "microsoft/fabric"
      version = "~> 1.16"
    }
  }
}

# Workspace-level provider, authenticated with your `az login` session.
provider "databricks" {
  host      = var.databricks_host
  auth_type = "azure-cli"
}

# Mirrored Azure Databricks catalog is a preview resource in the Fabric provider.
provider "fabric" {
  use_cli = true
  preview = true
}
