#!/usr/bin/env python3
"""Create (or delete) the Fabric "Azure Databricks Storage" item that backs Unity Catalog.

The Fabric Terraform provider has no resource for this item type yet, so this
script calls the Fabric REST API with your `az login` token. It is idempotent.

    python scripts/fabric_storage.py create --workspace-id <id> --principal-object-id <access connector MI>
    python scripts/fabric_storage.py delete --workspace-id <id>

`create` prints the GUID-based abfss:// URL for the Unity Catalog external location.
"""
from __future__ import annotations

import argparse
import json
import subprocess
import sys
import time
import urllib.error
import urllib.request

FABRIC = "https://api.fabric.microsoft.com/v1"
ITEM_NAME = "uc_managed_storage"
ROLE_NAME = "DatabricksUnityCatalog"


def token() -> str:
    out = subprocess.run(
        ["az", "account", "get-access-token", "--resource", "https://api.fabric.microsoft.com",
         "--query", "accessToken", "-o", "tsv"],
        check=True, capture_output=True, text=True,
    )
    return out.stdout.strip()


def call(method: str, path: str, body: dict | None = None) -> tuple[int, dict]:
    req = urllib.request.Request(
        f"{FABRIC}{path}",
        method=method,
        data=json.dumps(body).encode() if body is not None else None,
        headers={"Authorization": f"Bearer {token()}", "Content-Type": "application/json"},
    )
    try:
        with urllib.request.urlopen(req) as resp:
            raw = resp.read()
            payload = json.loads(raw) if raw else {}
            # Long-running create: poll the operation, then re-read the item list.
            if resp.status == 202 and resp.headers.get("Location"):
                _wait(resp.headers["Location"])
            return resp.status, payload
    except urllib.error.HTTPError as err:
        detail = err.read().decode(errors="replace")
        return err.code, {"error": detail}


def _wait(location: str) -> None:
    for _ in range(60):
        req = urllib.request.Request(location, headers={"Authorization": f"Bearer {token()}"})
        with urllib.request.urlopen(req) as resp:
            status = json.loads(resp.read() or b"{}").get("status", "")
        if status in ("Succeeded", "Failed"):
            return
        time.sleep(3)


def find_item(ws: str) -> dict | None:
    code, data = call("GET", f"/workspaces/{ws}/items?type=AzureDatabricksStorage")
    if code != 200:
        sys.exit(f"Could not list items in workspace {ws}: {code} {data}")
    return next((i for i in data.get("value", []) if i["displayName"] == ITEM_NAME), None)


def create(ws: str, principal_object_id: str, tenant_id: str) -> None:
    item = find_item(ws)
    if item is None:
        code, data = call("POST", f"/workspaces/{ws}/items",
                          {"displayName": ITEM_NAME, "type": "AzureDatabricksStorage",
                           "description": "Unity Catalog managed storage for the demo catalog"})
        if code not in (200, 201, 202):
            sys.exit(
                f"Create failed ({code}): {data}\n"
                "Check that a Fabric admin enabled 'Users can create Azure Databricks Storage items' "
                "in Admin portal > Tenant settings."
            )
        item = find_item(ws)
        if item is None:
            sys.exit("Item creation was accepted but the item is not listed yet; re-run in a minute.")
    item_id = item["id"]

    # OneLake security: a ReadWrite role whose only member is the Access Connector identity.
    role = {
        "name": ROLE_NAME,
        "decisionRules": [{
            "effect": "Permit",
            "permission": [
                {"attributeName": "Path", "attributeValueIncludedIn": ["*"]},
                {"attributeName": "Action", "attributeValueIncludedIn": ["Read", "Write"]},
            ],
        }],
        "members": {"microsoftEntraMembers": [{"tenantId": tenant_id, "objectId": principal_object_id}]},
    }
    code, data = call("PUT", f"/workspaces/{ws}/items/{item_id}/dataAccessRoles", {"value": [role]})
    if code not in (200, 201):
        print(
            f"WARNING: could not set the OneLake security role ({code}): {data}\n"
            f"Do it by hand: open '{ITEM_NAME}' > Manage OneLake security > new role with ReadWrite, "
            f"only member = Access Connector managed identity ({principal_object_id}).",
            file=sys.stderr,
        )

    print(f"abfss://{ws}@onelake.dfs.fabric.microsoft.com/{item_id}/Files/")


def delete(ws: str) -> None:
    item = find_item(ws)
    if item is None:
        print("Nothing to delete.")
        return
    code, data = call("DELETE", f"/workspaces/{ws}/items/{item['id']}")
    print("Deleted." if code in (200, 204) else f"Delete failed ({code}): {data}")


def main() -> None:
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("action", choices=["create", "delete"])
    p.add_argument("--workspace-id", required=True)
    p.add_argument("--principal-object-id", help="Access Connector managed identity object ID (create only)")
    p.add_argument("--tenant-id", help="Entra tenant ID (create only)")
    a = p.parse_args()
    if a.action == "create":
        if not (a.principal_object_id and a.tenant_id):
            p.error("create needs --principal-object-id and --tenant-id")
        create(a.workspace_id, a.principal_object_id, a.tenant_id)
    else:
        delete(a.workspace_id)


if __name__ == "__main__":
    main()
