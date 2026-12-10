variable "databricks_host" {
  description = "Workspace URL, from 01-platform output databricks_host."
  type        = string
}

variable "access_connector_id" {
  description = "Resource ID of the Access Connector, from 01-platform."
  type        = string
}

variable "onelake_url" {
  description = "abfss://<workspaceId>@onelake.dfs.fabric.microsoft.com/<storageItemId>/Files/ printed by scripts/fabric_storage.py. Must use GUIDs, not names."
  type        = string

  validation {
    condition     = can(regex("^abfss://[0-9a-f-]{36}@onelake\\.dfs\\.fabric\\.microsoft\\.com/[0-9a-f-]{36}/Files/$", var.onelake_url))
    error_message = "onelake_url must be the GUID-based OneLake path ending in /Files/."
  }
}

variable "catalog_name" {
  type    = string
  default = "agent_gov"
}

variable "ci_client_id" {
  description = "Application (client) ID of the GitHub CI service principal, from 01-platform."
  type        = string
}

variable "llm_model" {
  description = "Pay-per-token foundation model in system.ai that Unity Gateway routes to. Check `SHOW MODELS IN system.ai` (or Catalog Explorer) in your region."
  type        = string
  default     = "databricks-claude-sonnet-4-5"
}

variable "llm_tokens_per_minute" {
  description = "Service-wide token rate limit enforced by Unity Gateway. Small on purpose: it is a cost control you can show."
  type        = number
  default     = 200000
}

variable "fabric_workspace_id" {
  description = "Fabric workspace ID from 01-platform; the mirrored catalog goes here."
  type        = string
}

variable "fabric_databricks_connection_id" {
  description = <<-EOT
    ID of a Fabric connection to this Databricks workspace (type Azure Databricks workspace).
    Create it once in Fabric (Settings > Manage connections and gateways) because the Terraform provider
    cannot create OAuth2 connections. Leave empty to skip the mirrored catalog and use "Publish to Fabric" in Catalog Explorer instead.
  EOT
  type        = string
  default     = ""
}
