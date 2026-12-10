#!/usr/bin/env bash
# One-time GitHub wiring after deploy.sh:
#   - repository variables the workflows read (no secrets: CI uses OIDC)
#   - branch protection on main that requires the quality-gate check
# shellcheck source=scripts/lib.sh
source "$(dirname "$0")/lib.sh"

REPO="${GITHUB_REPOSITORY:-$(gh repo view --json nameWithOwner --jq .nameWithOwner)}"
say "Setting Actions variables on $REPO"
set_var() { gh variable set "$1" --repo "$REPO" --body "$2" >/dev/null && echo "  $1"; }
set_var AZURE_CLIENT_ID          "$(envget ci_client_id)"
set_var AZURE_TENANT_ID          "$(envget tenant_id)"
set_var AZURE_SUBSCRIPTION_ID    "$(envget subscription_id)"
set_var DATABRICKS_HOST          "$(envget databricks_host)"
set_var DATABRICKS_WAREHOUSE_ID  "$(envget warehouse_id)"
set_var UC_CATALOG               "$(envget catalog)"
set_var MODEL_SERVICE            "$(envget model_service)"

say "Requiring the quality-gate check on main"
gh api -X PUT "repos/$REPO/branches/main/protection" --input - >/dev/null <<'JSON'
{
  "required_status_checks": { "strict": false, "contexts": ["quality-gate"] },
  "enforce_admins": true,
  "required_pull_request_reviews": null,
  "restrictions": null
}
JSON
echo "  main now needs a green quality-gate before merge (admins included)."
