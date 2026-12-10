#!/usr/bin/env python3
"""Pre-flight check for the live demo. Run it an hour before you go on stage.

    python3 scripts/preflight.py              # check everything
    python3 scripts/preflight.py --fix        # also resume capacity, start warehouse and apps
    python3 scripts/preflight.py --tools-only # just the local CLI tools (used by deploy.sh)

Exit code 0 means every required check passed. Needs: pip install -r scripts/requirements.txt
"""
from __future__ import annotations

import argparse
import json
import os
import shutil
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
ENV = ROOT / ".demo" / "env.json"
DEMO_BRANCH = os.environ.get("DEMO_BRANCH", "demo/v2-friendly-prompt")

results: list[tuple[str, bool, str, bool]] = []  # name, ok, detail, required


def check(name: str, required: bool = True):
    def deco(fn):
        try:
            ok, detail = fn()
        except Exception as err:  # a check must never crash the run
            ok, detail = False, f"{type(err).__name__}: {str(err).splitlines()[0][:160]}"
        results.append((name, ok, detail, required))
        return fn
    return deco


def sh(*cmd: str) -> str:
    return subprocess.run(cmd, check=True, capture_output=True, text=True).stdout.strip()


def tools() -> None:
    for tool, req in [("az", True), ("terraform", True), ("databricks", True), ("python3", True),
                      ("git", True), ("gh", True), ("pwsh", False)]:
        @check(f"tool: {tool}", required=req)
        def _(tool=tool):
            path = shutil.which(tool)
            return bool(path), path or "not installed"


def environment(fix: bool) -> None:
    env = json.loads(ENV.read_text())
    os.environ.setdefault("DATABRICKS_HOST", env["databricks_host"])
    os.environ.setdefault("DATABRICKS_AUTH_TYPE", "azure-cli")

    from databricks.sdk import WorkspaceClient
    from databricks.sdk.service.sql import StatementState

    @check("az login on the demo subscription")
    def _():
        sub = sh("az", "account", "show", "--query", "id", "-o", "tsv")
        return sub == env["subscription_id"], sub

    @check("Fabric capacity is Active")
    def _():
        rid = (f"/subscriptions/{env['subscription_id']}/resourceGroups/{env['resource_group']}"
               f"/providers/Microsoft.Fabric/capacities/{env['fabric_capacity_name']}")
        state = sh("az", "resource", "show", "--ids", rid, "--query", "properties.state", "-o", "tsv")
        if state != "Active" and fix:
            sh("az", "resource", "invoke-action", "--action", "resume", "--ids", rid)
            state += " -> resume requested"
        return state == "Active", state

    w = WorkspaceClient()

    @check("Databricks workspace reachable")
    def _():
        return True, w.current_user.me().user_name

    @check("SQL warehouse running")
    def _():
        wh = w.warehouses.get(env["warehouse_id"])
        state = wh.state.value if wh.state else "?"
        if state != "RUNNING" and fix:
            w.warehouses.start(env["warehouse_id"])
            state += " -> start requested"
        return state == "RUNNING", state

    for target in ("prod", "staging"):
        @check(f"app agent-gov-{target} running")
        def _(target=target):
            app = w.apps.get(f"agent-gov-{target}")
            compute = app.compute_status.state.value if app.compute_status and app.compute_status.state else "?"
            deploy = (app.active_deployment.status.state.value
                      if app.active_deployment and app.active_deployment.status else "none")
            if compute != "ACTIVE" and fix:
                w.apps.start(f"agent-gov-{target}")
            return compute == "ACTIVE" and deploy == "SUCCEEDED", f"compute {compute}, deployment {deploy}, {app.url}"

    def query(statement: str) -> list[list[str]]:
        r = w.statement_execution.execute_statement(warehouse_id=env["warehouse_id"], statement=statement,
                                                    wait_timeout="50s")
        if r.status.state != StatementState.SUCCEEDED:
            raise RuntimeError(r.status.error.message if r.status.error else r.status.state)
        return r.result.data_array or []

    c = env["catalog"]

    @check("seed data in its known state")
    def _():
        # Counts bypass the row filter only for principals mapped to all regions,
        # so count via the policy table (no filter) and the mapping table.
        policy = query(f"SELECT count(*) FROM {c}.sales.discount_policy")[0][0]
        gold = query(f"SELECT max_discount_pct FROM {c}.sales.discount_policy WHERE tier='Gold'")[0][0]
        apac = query(f"SELECT count(*) FROM {c}.ops.region_access WHERE region='APAC'")[0][0]
        ok = policy == "4" and float(gold) == 5.0 and apac == "0"
        return ok, f"{policy} policy tiers, Gold max {gold}%, APAC grants {apac} (want 4, 5.0, 0)"

    @check("agent tools callable")
    def _():
        rows = query(f"SELECT * FROM {c}.agent.get_discount_policy('Gold')")
        return len(rows) == 1, f"{len(rows)} row(s) for Gold"

    @check("Unity Gateway model service answers")
    def _():
        from openai import OpenAI
        bearer = w.config.authenticate()["Authorization"].split(" ", 1)[1]
        client = OpenAI(api_key=bearer, base_url=f"{w.config.host.rstrip('/')}/ai-gateway/mlflow/v1")
        r = client.chat.completions.create(model=env["model_service"], max_tokens=5,
                                           messages=[{"role": "user", "content": "Say OK"}])
        return True, (r.choices[0].message.content or "").strip()[:40]

    @check("Fabric workspace has the OneLake storage item and the mirror", required=False)
    def _():
        tok = sh("az", "account", "get-access-token", "--resource", "https://api.fabric.microsoft.com",
                 "--query", "accessToken", "-o", "tsv")
        import urllib.request
        req = urllib.request.Request(f"https://api.fabric.microsoft.com/v1/workspaces/{env['fabric_workspace_id']}/items",
                                     headers={"Authorization": f"Bearer {tok}"})
        types = {i["type"] for i in json.loads(urllib.request.urlopen(req).read())["value"]}
        need = {"AzureDatabricksStorage", "MirroredAzureDatabricksCatalog"}
        return need <= types, "missing: " + ", ".join(sorted(need - types)) if need - types else "both present"


def repo() -> None:
    @check("prompt on main is v1 (no 15% offer)")
    def _():
        sh("git", "-C", str(ROOT), "fetch", "-q", "origin", "main")
        text = sh("git", "-C", str(ROOT), "show", "origin/main:agent/app/prompts/system_prompt.md")
        return "15%" not in text and "get_discount_policy" in text, "v1" if "15%" not in text else "v2 is on main!"

    @check(f"no leftover {DEMO_BRANCH} pull request")
    def _():
        out = sh("gh", "pr", "list", "--head", DEMO_BRANCH, "--state", "open", "--json", "number")
        return out in ("[]", ""), out

    @check("main requires the quality-gate check")
    def _():
        out = sh("gh", "api", "repos/{owner}/{repo}/branches/main/protection/required_status_checks",
                 "--jq", "[.checks[].context] | join(\",\")")
        return "quality-gate" in out, out or "none"


def main() -> None:
    p = argparse.ArgumentParser()
    p.add_argument("--fix", action="store_true")
    p.add_argument("--tools-only", action="store_true")
    a = p.parse_args()

    tools()
    if not a.tools_only:
        if not ENV.exists():
            results.append(("deployment state (.demo/env.json)", False, "run scripts/deploy.sh first", True))
        else:
            environment(a.fix)
        repo()

    width = max(len(r[0]) for r in results)
    for name, ok, detail, required in results:
        mark = "PASS" if ok else ("FAIL" if required else "WARN")
        print(f"  {mark}  {name:<{width}}  {detail}")

    manual = [
        "Fabric tenant setting 'Users can create Azure Databricks Storage items' is on",
        "Fabric workspace setting 'Authenticate with OneLake user-delegated SAS tokens' is on",
        "Agent 365: the agent shows in the inventory with its owner and Conditional Access policy",
        "Power BI report opens and shows today's data",
        "Backup recordings of all three demos are on the laptop",
    ]
    if not a.tools_only:
        print("\n  Check by hand:")
        for m in manual:
            print(f"    [ ] {m}")

    failed = [r for r in results if not r[1] and r[3]]
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()
