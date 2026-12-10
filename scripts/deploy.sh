#!/usr/bin/env bash
# One-command deploy of the whole demo. Safe to re-run: every step is idempotent.
#
#   cp infra/01-platform/terraform.tfvars.example infra/01-platform/terraform.tfvars   # fill it in
#   az login
#   ./scripts/deploy.sh
#
# Optional env: FABRIC_DATABRICKS_CONNECTION_ID (see infra/02-unity-catalog/variables.tf),
#               LLM_MODEL (defaults to the Terraform default).
# shellcheck source=scripts/lib.sh
source "$(dirname "$0")/lib.sh"

python3 "$REPO_ROOT/scripts/preflight.py" --tools-only

# 1. Azure, Entra and Fabric workspace -----------------------------------------
say "1/5 Platform: resource group, Databricks, Access Connector, Fabric capacity + workspace, CI identity"
tf 01-platform init -upgrade -input=false >/dev/null
tf 01-platform apply -input=false -auto-approve
for k in tenant_id subscription_id resource_group databricks_host access_connector_id \
         access_connector_principal_id fabric_capacity_name fabric_workspace_id ci_client_id; do
  envset "$k" "$(tfout 01-platform "$k")"
done

# 2. OneLake storage item for Unity Catalog ------------------------------------
say "2/5 OneLake: Azure Databricks Storage item + OneLake security role"
ONELAKE_URL="$(python3 "$REPO_ROOT/scripts/fabric_storage.py" create \
  --workspace-id "$(envget fabric_workspace_id)" \
  --principal-object-id "$(envget access_connector_principal_id)" \
  --tenant-id "$(envget tenant_id)" | tail -n1)"
envset onelake_url "$ONELAKE_URL"
echo "OneLake path: $ONELAKE_URL"

# 3. Unity Catalog, Unity Gateway, warehouse, Fabric mirror --------------------
say "3/5 Unity Catalog on OneLake, Unity Gateway model service, SQL warehouse"
tf 02-unity-catalog init -upgrade -input=false >/dev/null
TF_VARS=(
  -var "databricks_host=$(envget databricks_host)"
  -var "access_connector_id=$(envget access_connector_id)"
  -var "onelake_url=$ONELAKE_URL"
  -var "ci_client_id=$(envget ci_client_id)"
  -var "fabric_workspace_id=$(envget fabric_workspace_id)"
  -var "fabric_databricks_connection_id=${FABRIC_DATABRICKS_CONNECTION_ID:-}"
)
[[ -n "${LLM_MODEL:-}" ]] && TF_VARS+=(-var "llm_model=$LLM_MODEL")
tf 02-unity-catalog apply -input=false -auto-approve "${TF_VARS[@]}"
for k in catalog warehouse_id model_service; do envset "$k" "$(tfout 02-unity-catalog "$k")"; done

# 4. Agent: staging + prod apps, setup job (seed data, tools, grants) ----------
say "4/5 Agent bundle: deploy staging and prod, start apps, seed data"
databricks_env
SHA="$(git -C "$REPO_ROOT" rev-parse --short HEAD 2>/dev/null || echo local)"
for target in staging prod; do
  BUNDLE_VAR_agent_version="v1-$SHA" bundle deploy -t "$target"
  BUNDLE_VAR_agent_version="v1-$SHA" bundle run agent -t "$target"
done
# Setup runs after the apps exist so it can grant their service principals.
bundle run setup -t prod --params reset=true

# 5. Next steps ------------------------------------------------------------------
say "5/5 Done. Remaining one-time steps"
cat <<EOF
  a. GitHub:   ./scripts/github_setup.sh        (repo variables + branch protection on the quality gate)
  b. Identity: pwsh ./scripts/entra/agent_identity.ps1 -Action Create -TenantId $(envget tenant_id)
               then the spike: -Action Test -DatabricksHost $(envget databricks_host)
  c. Fabric:   if you skipped FABRIC_DATABRICKS_CONNECTION_ID, open Catalog Explorer > $(envget catalog) > Publish to Fabric
  d. Check:    python3 scripts/preflight.py
EOF
