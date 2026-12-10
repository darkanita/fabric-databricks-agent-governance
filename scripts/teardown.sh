#!/usr/bin/env bash
# Remove everything the demo created, in reverse order. Asks before it starts.
#   ./scripts/teardown.sh            # interactive
#   ./scripts/teardown.sh --yes      # no prompt (careful)
# shellcheck source=scripts/lib.sh
source "$(dirname "$0")/lib.sh"

[[ -f "$ENV_FILE" ]] || die "No $ENV_FILE: nothing was deployed from this machine."
if [[ "${1:-}" != "--yes" ]]; then
  echo "This deletes resource group $(envget resource_group), the Databricks workspace, catalog $(envget catalog),"
  echo "the Fabric capacity and workspace, the CI service principal and the agent identity."
  read -r -p "Type the resource group name to continue: " answer
  [[ "$answer" == "$(envget resource_group)" ]] || die "Cancelled."
fi

databricks_env

say "Destroy the agent bundle (apps and jobs)"
for target in prod staging; do bundle destroy -t "$target" --auto-approve || warn "bundle destroy $target failed"; done

say "Delete the agent identity and blueprint"
if [[ -f "$STATE_DIR/agent_identity.json" ]] && command -v pwsh >/dev/null; then
  pwsh "$REPO_ROOT/scripts/entra/agent_identity.ps1" -Action Delete -TenantId "$(envget tenant_id)" || warn "agent identity delete failed"
fi

say "Destroy Unity Catalog layer"
tf 02-unity-catalog destroy -input=false -auto-approve \
  -var "databricks_host=$(envget databricks_host)" \
  -var "access_connector_id=$(envget access_connector_id)" \
  -var "onelake_url=$(envget onelake_url)" \
  -var "ci_client_id=$(envget ci_client_id)" \
  -var "fabric_workspace_id=$(envget fabric_workspace_id)" \
  -var "fabric_databricks_connection_id=${FABRIC_DATABRICKS_CONNECTION_ID:-}" \
  || warn "02-unity-catalog destroy failed; the workspace goes away with the resource group anyway"

say "Delete the OneLake storage item"
python3 "$REPO_ROOT/scripts/fabric_storage.py" delete --workspace-id "$(envget fabric_workspace_id)" || true

say "Destroy platform layer"
tf 01-platform destroy -input=false -auto-approve

rm -f "$ENV_FILE"
say "Teardown complete. Unity Catalog metastore and Fabric tenant settings were not changed."
