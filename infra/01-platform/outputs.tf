output "tenant_id" {
  value = data.azurerm_client_config.current.tenant_id
}

output "subscription_id" {
  value = var.subscription_id
}

output "resource_group" {
  value = azurerm_resource_group.this.name
}

output "databricks_host" {
  value = "https://${azurerm_databricks_workspace.this.workspace_url}"
}

output "databricks_workspace_resource_id" {
  value = azurerm_databricks_workspace.this.id
}

output "access_connector_id" {
  value = azurerm_databricks_access_connector.onelake.id
}

output "access_connector_principal_id" {
  value = azurerm_databricks_access_connector.onelake.identity[0].principal_id
}

output "fabric_capacity_name" {
  value = azurerm_fabric_capacity.this.name
}

output "fabric_workspace_id" {
  value = fabric_workspace.this.id
}

output "ci_client_id" {
  description = "Set as the AZURE_CLIENT_ID variable in GitHub."
  value       = azuread_application.ci.client_id
}
