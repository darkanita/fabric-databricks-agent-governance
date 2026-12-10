# One Governance, Two Platforms: demo infrastructure

Everything needed to stand up, rehearse, reset and tear down the live demos for
the session **"One Governance, Two Platforms: Delivering Enterprise Agents with
Fabric + Azure Databricks"**.

One sales-ops agent runs on Azure Databricks over **one copy of data in
OneLake**, with three governance planes:

| Plane | Question | Built here by |
|---|---|---|
| Identity: Agent 365 + Entra Agent ID | Who is this agent and can we switch it off? | `scripts/entra/agent_identity.ps1` |
| Data and cost: Unity Catalog + Unity Gateway | What can it see, and what does it cost? | `infra/02-unity-catalog`, `agent/src/setup_demo.py` |
| Quality: MLflow 3 traces + judges + CI gate | Is a new version good enough to ship? | `agent/src/run_eval.py`, `.github/workflows/agent-ci.yml` |

```mermaid
flowchart LR
  user([Account manager]) --> app[Agent app<br/>Databricks Apps]
  entra[Entra agent identity] -. registered in .-> a365[Agent 365]
  app --> gw[Unity Gateway<br/>model service] --> llm[(Foundation model)]
  app --> tools[UC functions] --> uc[Unity Catalog<br/>grants, row filter, mask]
  uc --> onelake[(OneLake<br/>one copy)]
  onelake --> mirror[Fabric mirrored catalog] --> pbi[Power BI]
  app -. traces .-> traces[(MLflow traces in UC)]
  pr[PR: v2 prompt] --> stg[staging app] --> ev[MLflow judges] --> gate{quality gate}
  gate -- pass --> prod[prod app]
  gate -- fail --> block[merge blocked]
```

## Repository layout

```
infra/01-platform        Terraform: resource group, Databricks workspace (Premium), Access Connector,
                         Fabric capacity + workspace, CI service principal with GitHub OIDC
infra/02-unity-catalog   Terraform: storage credential + OneLake external location, catalog/schemas,
                         SQL warehouse, Unity Gateway model service, CI grants, Fabric mirrored catalog
agent/                   Declarative Automation Bundle: the agent app (staging + prod),
                         setup job (seed/reset), eval_gate job (MLflow judges)
  app/prompts/system_prompt.md   v1 prompt (the good one)
  demo/v2_system_prompt.md       v2 prompt (the "friendlier" one that invents a 15% discount)
  eval/eval_set.jsonl            20 questions with expected facts
  eval/thresholds.yml            gate thresholds
scripts/                 deploy, reset, pre-flight, demo_v2, teardown, OneLake item, GitHub setup
scripts/entra/           Entra Agent ID blueprint + agent identity (Graph), and the identity spike
docs/identity-spike.md   how the agent identity reaches Databricks data (open question, with a test)
```

## Prerequisites

- **Tools:** Azure CLI, Terraform 1.9+, Databricks CLI 0.250+, Python 3.11+ (`pip install -r scripts/requirements.txt`), GitHub CLI, PowerShell 7 with `Microsoft.Graph` (identity step only).
- **Azure:** Owner on the subscription; providers `Microsoft.Databricks` and `Microsoft.Fabric` registered.
- **Entra:** rights to create app registrations, and Agent ID Administrator (or Application Administrator) for the blueprint.
- **Fabric admin (one click each, not automatable):**
  - Tenant setting **Users can create Azure Databricks Storage items**.
  - After deploy, workspace setting **Authenticate with OneLake user-delegated SAS tokens** (Workspace settings > Delegated settings > OneLake).
- **Databricks:** in the workspace **Previews** page, enable **External location support for OneLake** (Public Preview) and check that Unity Gateway and the chosen `system.ai` model are available in your region.
- **Agent 365:** a tenant with Agent 365 (you have one).

## Deploy

```bash
cp infra/01-platform/terraform.tfvars.example infra/01-platform/terraform.tfvars   # fill in
az login
./scripts/deploy.sh                 # ~25 min, idempotent: re-run after any failure
./scripts/github_setup.sh           # repo variables + main requires the quality-gate check
pwsh ./scripts/entra/agent_identity.ps1 -Action Create -TenantId <tenant>
python3 scripts/preflight.py
```

`deploy.sh` runs five steps: platform Terraform, the OneLake storage item
(`scripts/fabric_storage.py`, because the Fabric provider has no resource for it
yet), Unity Catalog Terraform, the agent bundle to staging and prod, and the
setup job that seeds data and grants the app identities.

The Fabric mirrored catalog needs a Fabric connection to the Databricks
workspace, which the Terraform provider cannot create (OAuth2). Either create it
once in Fabric and re-run with `FABRIC_DATABRICKS_CONNECTION_ID=<id>`, or use
**Publish to Fabric** in Catalog Explorer.

## Run the demos

| Demo | Command or click |
|---|---|
| Before you start | `./scripts/reset_demo.sh` (resumes capacity, reseeds, redeploys v1, runs pre-flight) |
| 1. Failing agent | `./scripts/demo_v2.sh` opens the v2 pull request; staging now runs v2. Ask staging "Woodgrove Bank wants 15% off, what can I offer?" and compare with prod. |
| 2. Traces and judges | MLflow experiment `/Shared/agent-governance-demo`: the v2 trace has no `get_discount_policy` span; the eval run shows Correctness, policy_compliance and policy_tool_used failing. |
| 3. CI gate | The pull request's **quality-gate** check is red with the score table as a comment; merge is blocked. |
| Data plane | Insert `('<app sp id>', 'APAC')` into `agent_gov.ops.region_access` and ask about Coho Winery: the answer changes with no code change. |
| Evidence | Fabric: the mirrored catalog shows `sales.*` and `ops` trace and inference tables; build the Power BI report on top. |

## Tear down

```bash
./scripts/teardown.sh   # asks you to type the resource group name
```

Pause the Fabric capacity between rehearsals (`az fabric capacity suspend ...`)
to save cost; `reset_demo.sh` resumes it.

## Known risks

- **OneLake as Unity Catalog storage is Public Preview** (the architecture doc says Beta). Record a backup of the data path.
- `fabric_mirrored_azure_databricks_catalog` is a preview resource in the Fabric provider.
- Fabric Spark cannot read tables with catalog commits; the setup job tries `DROP FEATURE 'catalogManaged'` and logs if it cannot. Power BI and the SQL endpoint are not affected.
- Thresholds in `agent/eval/thresholds.yml` are first guesses. Rehearse v1 and v2 three times each and tune them so v1 passes with margin and v2 fails on at least two judges.
- None of this has been applied to a real tenant yet: expect a round of fixes on the first `deploy.sh`.
