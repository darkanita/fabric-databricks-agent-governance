# shellcheck shell=bash
# Shared helpers for the demo scripts. Source it, do not run it.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
STATE_DIR="$REPO_ROOT/.demo"
ENV_FILE="$STATE_DIR/env.json"
mkdir -p "$STATE_DIR"

say()  { printf '\n\033[1;34m==> %s\033[0m\n' "$*"; }
warn() { printf '\033[1;33m!! %s\033[0m\n' "$*" >&2; }
die()  { printf '\033[1;31mxx %s\033[0m\n' "$*" >&2; exit 1; }

tf() { terraform -chdir="$REPO_ROOT/infra/$1" "${@:2}"; }
tfout() { terraform -chdir="$REPO_ROOT/infra/$1" output -raw "$2"; }

# Read a value written by deploy.sh into .demo/env.json
envget() { python3 -c "import json,sys; print(json.load(open('$ENV_FILE')).get('$1',''))"; }

envset() {
  python3 - "$ENV_FILE" "$1" "$2" <<'PY'
import json, os, sys
path, key, value = sys.argv[1:]
data = json.load(open(path)) if os.path.exists(path) else {}
data[key] = value
json.dump(data, open(path, "w"), indent=2)
PY
}

databricks_env() {
  DATABRICKS_HOST="$(envget databricks_host)"
  BUNDLE_VAR_catalog="$(envget catalog)"
  BUNDLE_VAR_warehouse_id="$(envget warehouse_id)"
  BUNDLE_VAR_model_service="$(envget model_service)"
  BUNDLE_VAR_ci_client_id="$(envget ci_client_id)"
  export DATABRICKS_HOST BUNDLE_VAR_catalog BUNDLE_VAR_warehouse_id BUNDLE_VAR_model_service BUNDLE_VAR_ci_client_id
  export DATABRICKS_AUTH_TYPE=azure-cli
}

bundle() { (cd "$REPO_ROOT/agent" && databricks bundle "$@"); }
