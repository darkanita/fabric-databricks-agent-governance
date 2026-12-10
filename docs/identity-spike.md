# Open question: how does the agent's Entra identity reach Databricks data?

## Short answer (December 2026)

Nothing in the Microsoft or Databricks docs says Azure Databricks accepts tokens
issued to an **Entra Agent ID** agent identity. So the deployed design uses two
identities on purpose, and the deck should say so plainly:

| Plane | Identity | What it proves on stage |
|---|---|---|
| Identity (Agent 365) | Entra agent identity created by `scripts/entra/agent_identity.ps1` | The agent is in the inventory, has a sponsor, and Conditional Access applies to it |
| Data (Unity Catalog) | The Databricks App's own service principal | Every tool call runs as a known principal; grants, row filter and mask apply to it |

The setup job grants the app service principals (staging and prod) exactly what
the agent needs: `SELECT` on `sales`, `EXECUTE` on the `agent` tools, `EXECUTE`
on the Unity Gateway model service, and region rows through
`ops.region_access`. Nothing else.

## The spike (15 minutes in your tenant)

`scripts/entra/agent_identity.ps1 -Action Test` checks the stretch design, where
the agent identity itself is the Databricks principal:

1. **Blueprint exchange token.** The blueprint asks Entra for a token for
   `api://AzureADTokenExchange` with `fmi_path = <agent identity>`.
2. **Agent identity token for Azure Databricks.** The agent identity presents
   that token as a client assertion and asks for scope
   `2ff814a6-3304-4ab8-85cb-cd0e6f879c1d/.default` (the Azure Databricks app).
3. **Databricks accepts it?** Calls `/api/2.0/preview/scim/v2/Me`. Add
   `-AddToDatabricks` to first register the agent identity as a workspace
   service principal (by application ID), which Databricks needs for any Entra
   service principal token.

| Result | What to do |
|---|---|
| Step 2 fails | Entra will not issue the token: keep the two-identity design. |
| Step 3 fails even with `-AddToDatabricks` | Databricks rejects agent identity tokens: keep the two-identity design. |
| Step 3 succeeds | You can make the agent identity the data principal: grant it in Unity Catalog, add its application ID to `ops.region_access`, and have the app call tools with its token instead of the app's. That is a code change in `agent/app/agent.py` (`workspace()`); ask and it can be added. |

## Where on-behalf-of-user fits

Databricks Apps also support **user authorization** (the app acts with the
signed-in user's token). That shows per-user row filtering but makes the
agent's behaviour depend on who is presenting, which is risky live. It is a good
answer for Q&A rather than a demo path.
