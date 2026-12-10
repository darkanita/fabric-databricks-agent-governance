locals {
  # Spaces in principal names are fine for grants; service principals are
  # referenced by application (client) ID.
  ci_principal = var.ci_client_id
}

# ---------------------------------------------------------------------------
# One copy of data: Unity Catalog managed storage on OneLake (Beta/Preview)
# ---------------------------------------------------------------------------

resource "databricks_storage_credential" "onelake" {
  name    = "${var.catalog_name}_onelake_cred"
  comment = "Access Connector identity; the only principal in the OneLake ReadWrite role."

  azure_managed_identity {
    access_connector_id = var.access_connector_id
  }
}

resource "databricks_external_location" "onelake" {
  name            = "${var.catalog_name}_onelake"
  url             = var.onelake_url
  credential_name = databricks_storage_credential.onelake.name
  comment         = "Azure Databricks Storage item in the Fabric workspace."
}

resource "databricks_catalog" "this" {
  name         = var.catalog_name
  storage_root = databricks_external_location.onelake.url
  # Demo only: lets teardown drop the catalog with its tables.
  force_destroy = true
  comment       = "One Governance, Two Platforms demo. Managed tables live in OneLake."

  depends_on = [databricks_external_location.onelake]
}

resource "databricks_schema" "sales" {
  catalog_name  = databricks_catalog.this.name
  name          = "sales"
  force_destroy = true
  comment       = "Business data the agent answers questions about."
}

resource "databricks_schema" "agent" {
  catalog_name  = databricks_catalog.this.name
  name          = "agent"
  force_destroy = true
  comment       = "Agent tools (UC functions), model service and evaluation set."
}

resource "databricks_schema" "ops" {
  catalog_name  = databricks_catalog.this.name
  name          = "ops"
  force_destroy = true
  comment       = "Governance evidence: traces, inference tables, access mapping."
}

# ---------------------------------------------------------------------------
# Compute for tools and trace storage
# ---------------------------------------------------------------------------

resource "databricks_sql_endpoint" "agent" {
  name                      = "${var.catalog_name}-agent-wh"
  cluster_size              = "2X-Small"
  max_num_clusters          = 1
  auto_stop_mins            = 10
  enable_serverless_compute = true
  warehouse_type            = "PRO"
}

# ---------------------------------------------------------------------------
# Unity Gateway: the only door to the LLM (rate limit, usage, payload logging)
# ---------------------------------------------------------------------------

resource "databricks_ai_gateway_model_service" "agent_llm" {
  parent           = "schemas/${databricks_catalog.this.name}.${databricks_schema.agent.name}"
  model_service_id = "agent_llm"
  comment          = "LLM for the sales-ops agent. All versions call this, so cost and limits are per agent."

  config = {
    routing = {
      destinations = [{
        name                 = "primary"
        destination_type     = "DESTINATION_TYPE_PAY_PER_TOKEN_FOUNDATION_MODEL"
        pay_per_token_config = { model = "models/system.ai.${var.llm_model}" }
      }]
    }

    rate_limits = [{
      key            = "RATE_LIMIT_KEY_SERVICE"
      renewal_period = "RATE_LIMIT_RENEWAL_PERIOD_MINUTE"
      tokens         = var.llm_tokens_per_minute
    }]

    inference_table = {
      parent            = "schemas/${databricks_catalog.this.name}.${databricks_schema.ops.name}"
      table_name_prefix = "agent_llm"
    }
  }
}

# ---------------------------------------------------------------------------
# CI identity inside Databricks
# ---------------------------------------------------------------------------

resource "databricks_service_principal" "ci" {
  application_id = var.ci_client_id
  display_name   = "github-ci"
}

data "databricks_group" "admins" {
  display_name = "admins"
}

# Workspace admin keeps the demo simple (CI deploys apps and jobs). In a real
# project, grant only CAN_MANAGE on the bundle folder, apps and jobs.
resource "databricks_group_member" "ci_admin" {
  group_id  = data.databricks_group.admins.id
  member_id = databricks_service_principal.ci.id
}

resource "databricks_grants" "catalog" {
  catalog = databricks_catalog.this.name

  grant {
    principal  = local.ci_principal
    privileges = ["ALL_PRIVILEGES", "MANAGE"]
  }

  depends_on = [databricks_service_principal.ci]
}

resource "databricks_grants" "model_service" {
  model_service = databricks_ai_gateway_model_service.agent_llm.name

  grant {
    principal  = local.ci_principal
    privileges = ["EXECUTE"]
  }

  depends_on = [databricks_service_principal.ci]
}

# ---------------------------------------------------------------------------
# Fabric: mirror the catalog so Power BI reads the same OneLake files
# ---------------------------------------------------------------------------

resource "fabric_mirrored_azure_databricks_catalog" "this" {
  count = var.fabric_databricks_connection_id == "" ? 0 : 1

  display_name = "${var.catalog_name}_mirror"
  description  = "Read-only view of the Unity Catalog catalog; no data copy."
  workspace_id = var.fabric_workspace_id

  configuration = {
    catalog_name                       = databricks_catalog.this.name
    mirroring_mode                     = "Full"
    databricks_workspace_connection_id = var.fabric_databricks_connection_id
  }

  depends_on = [databricks_schema.sales, databricks_schema.ops]
}
