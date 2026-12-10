#!/usr/bin/env bash
# Put the demo back to its starting state (run before every rehearsal and on the day):
#   - Fabric capacity resumed, SQL warehouse started
#   - seed data, row filter mapping and tools rewritten to the known state
#   - prod and staging apps running v1 from main
#   - the v2 demo pull request closed and its branch deleted
# shellcheck source=scripts/lib.sh
source "$(dirname "$0")/lib.sh"
databricks_env

DEMO_BRANCH="${DEMO_BRANCH:-demo/v2-friendly-prompt}"

say "Resume Fabric capacity"
az fabric capacity resume --resource-group "$(envget resource_group)" --capacity-name "$(envget fabric_capacity_name)" 2>/dev/null \
  || warn "Capacity already active (or 'az extension add --name microsoft-fabric' is missing)."

say "Start SQL warehouse"
databricks warehouses start "$(envget warehouse_id)" --no-wait >/dev/null 2>&1 || true

say "Close the v2 pull request and delete $DEMO_BRANCH"
if command -v gh >/dev/null; then
  for n in $(gh pr list --head "$DEMO_BRANCH" --state open --json number --jq '.[].number'); do
    gh pr close "$n" --comment "Demo reset." >/dev/null && echo "closed PR #$n"
  done
  git -C "$REPO_ROOT" push origin --delete "$DEMO_BRANCH" >/dev/null 2>&1 && echo "deleted remote $DEMO_BRANCH" || true
  git -C "$REPO_ROOT" branch -D "$DEMO_BRANCH" >/dev/null 2>&1 || true
fi

say "Redeploy v1 from main to staging and prod"
git -C "$REPO_ROOT" fetch -q origin main
if ! git -C "$REPO_ROOT" diff --quiet origin/main -- agent/app; then
  die "agent/app in your checkout differs from origin/main. Check out main (git switch main && git pull) and re-run."
fi
SHA="$(git -C "$REPO_ROOT" rev-parse --short origin/main)"
for target in staging prod; do
  BUNDLE_VAR_agent_version="v1-$SHA" bundle deploy -t "$target"
  BUNDLE_VAR_agent_version="v1-$SHA" bundle run agent -t "$target"
done

say "Reseed data and grants"
bundle run setup -t prod --params reset=true

say "Pre-flight"
python3 "$REPO_ROOT/scripts/preflight.py"
