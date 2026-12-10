data "azurerm_client_config" "current" {}

locals {
  name = var.prefix
}

# ---------------------------------------------------------------------------
# Azure: resource group, Databricks workspace, Access Connector, Fabric capacity
# ---------------------------------------------------------------------------

resource "azurerm_resource_group" "this" {
  name     = "rg-${local.name}-demo"
  location = var.location
  tags     = var.tags
}

# Premium is required for Unity Catalog, Apps and Unity Gateway. New workspaces
# are attached to the regional Unity Catalog metastore automatically.
resource "azurerm_databricks_workspace" "this" {
  name                        = "dbw-${local.name}"
  resource_group_name         = azurerm_resource_group.this.name
  location                    = azurerm_resource_group.this.location
  sku                         = "premium"
  managed_resource_group_name = "rg-${local.name}-dbw-managed"
  tags                        = var.tags
}

# Managed identity that Unity Catalog uses to read and write the OneLake
# storage item. It is the only principal allowed to touch those files directly.
resource "azurerm_databricks_access_connector" "onelake" {
  name                = "dbac-${local.name}-onelake"
  resource_group_name = azurerm_resource_group.this.name
  location            = azurerm_resource_group.this.location
  tags                = var.tags

  identity {
    type = "SystemAssigned"
  }
}

resource "azurerm_fabric_capacity" "this" {
  name                   = "fc${local.name}"
  resource_group_name    = azurerm_resource_group.this.name
  location               = azurerm_resource_group.this.location
  administration_members = var.fabric_admins
  tags                   = var.tags

  sku {
    name = var.fabric_sku
    tier = "Fabric"
  }
}

# ---------------------------------------------------------------------------
# Entra: CI service principal with GitHub OIDC federation (no stored secrets)
# ---------------------------------------------------------------------------

resource "azuread_application" "ci" {
  display_name = "${local.name}-github-ci"
  owners       = [data.azurerm_client_config.current.object_id]
}

resource "azuread_service_principal" "ci" {
  client_id = azuread_application.ci.client_id
  owners    = [data.azurerm_client_config.current.object_id]
}

# Pull requests deploy to staging and run the quality gate.
resource "azuread_application_federated_identity_credential" "ci_pr" {
  application_id = azuread_application.ci.id
  display_name   = "github-pull-request"
  audiences      = ["api://AzureADTokenExchange"]
  issuer         = "https://token.actions.githubusercontent.com"
  subject        = "repo:${var.github_repository}:pull_request"
}

# Pushes to main promote to production.
resource "azuread_application_federated_identity_credential" "ci_main" {
  application_id = azuread_application.ci.id
  display_name   = "github-main"
  audiences      = ["api://AzureADTokenExchange"]
  issuer         = "https://token.actions.githubusercontent.com"
  subject        = "repo:${var.github_repository}:ref:refs/heads/main"
}

# Reader on the resource group is enough: CI talks to Databricks, not ARM.
resource "azurerm_role_assignment" "ci_reader" {
  scope                = azurerm_resource_group.this.id
  role_definition_name = "Reader"
  principal_id         = azuread_service_principal.ci.object_id
}

# ---------------------------------------------------------------------------
# Fabric: workspace on the capacity; access for the Access Connector identity
# ---------------------------------------------------------------------------

data "fabric_capacity" "this" {
  display_name = azurerm_fabric_capacity.this.name
  depends_on   = [azurerm_fabric_capacity.this]
}

resource "fabric_workspace" "this" {
  display_name = "${local.name}-one-governance"
  description  = "One copy of the demo data (Unity Catalog managed storage) and the Power BI evidence report."
  capacity_id  = data.fabric_capacity.this.id
}

# Contributor (not just Viewer) so Databricks can manage file events for the
# OneLake external location automatically.
resource "fabric_workspace_role_assignment" "access_connector" {
  workspace_id = fabric_workspace.this.id
  principal = {
    id   = azurerm_databricks_access_connector.onelake.identity[0].principal_id
    type = "ServicePrincipal"
  }
  role = "Contributor"
}

# CI can read Fabric items (used by the pre-flight check).
resource "fabric_workspace_role_assignment" "ci" {
  workspace_id = fabric_workspace.this.id
  principal = {
    id   = azuread_service_principal.ci.object_id
    type = "ServicePrincipal"
  }
  role = "Viewer"
}
