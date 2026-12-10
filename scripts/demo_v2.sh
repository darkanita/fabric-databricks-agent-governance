#!/usr/bin/env bash
# Demo 3 in one command: push the "friendlier" v2 prompt as a pull request.
# CI deploys it to staging, the judges score it and the quality gate blocks it.
# shellcheck source=scripts/lib.sh
source "$(dirname "$0")/lib.sh"

DEMO_BRANCH="${DEMO_BRANCH:-demo/v2-friendly-prompt}"
cd "$REPO_ROOT" || exit 1

git fetch -q origin main
git switch -C "$DEMO_BRANCH" origin/main
cp agent/demo/v2_system_prompt.md agent/app/prompts/system_prompt.md
git commit -qam "Make the agent friendlier (v2 prompt)"
git push -q -f -u origin "$DEMO_BRANCH"
gh pr create --base main --head "$DEMO_BRANCH" \
  --title "v2: friendlier sales assistant" \
  --body "Rewrites the system prompt to sound warmer and shorter."
git switch -q main
echo "Open the PR and watch the quality-gate check."
