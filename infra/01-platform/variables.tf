variable "subscription_id" {
  description = "Azure subscription to deploy into."
  type        = string
}

variable "location" {
  description = "Azure region. Pick one where Databricks Apps, Unity Gateway and Fabric are all available."
  type        = string
  default     = "eastus2"
}

variable "prefix" {
  description = "Short lowercase prefix for every resource name (3-10 chars)."
  type        = string
  default     = "agentgov"

  validation {
    condition     = can(regex("^[a-z][a-z0-9]{2,9}$", var.prefix))
    error_message = "prefix must be 3-10 lowercase letters or digits, starting with a letter."
  }
}

variable "fabric_sku" {
  description = "Fabric capacity SKU. F2 is enough for mirroring and a Power BI report; pause it when idle."
  type        = string
  default     = "F2"
}

variable "fabric_admins" {
  description = "Fabric capacity admins: UPNs for users, object IDs for service principals. Include the presenter."
  type        = list(string)
}

variable "github_repository" {
  description = "owner/name of the GitHub repo whose Actions deploy the agent (OIDC trust)."
  type        = string
  default     = "darkanita/fabric-databricks-agent-governance"
}

variable "tags" {
  type = map(string)
  default = {
    project = "one-governance-two-platforms"
    purpose = "conference-demo"
  }
}
