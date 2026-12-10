#Requires -Version 7.0
<#
.SYNOPSIS
  Creates, tests or deletes the Entra Agent ID objects for the demo agent.

.DESCRIPTION
  Terraform's azuread provider has no resources for agent identity blueprints
  yet, so this script calls Microsoft Graph as documented in
  https://learn.microsoft.com/entra/agent-id/create-blueprint and
  https://learn.microsoft.com/entra/agent-id/create-delete-agent-identities

  Create : blueprint (+ demo client secret) -> blueprint principal -> agent identity
  Test   : the open question. Can the agent identity get an Entra token for
           Azure Databricks, and does Databricks accept it? (see docs/identity-spike.md)
  Delete : removes the agent identity and the blueprint

  IDs are written to .demo/agent_identity.json (git-ignored). The blueprint
  secret is for the demo only; production should use a managed identity as a
  federated credential instead.

.EXAMPLE
  ./scripts/entra/agent_identity.ps1 -Action Create -TenantId <tenant>
  ./scripts/entra/agent_identity.ps1 -Action Test -TenantId <tenant> -DatabricksHost https://adb-123.azuredatabricks.net
  ./scripts/entra/agent_identity.ps1 -Action Delete -TenantId <tenant>
#>
param(
  [Parameter(Mandatory)] [ValidateSet('Create', 'Test', 'Delete')] [string] $Action,
  [Parameter(Mandatory)] [string] $TenantId,
  [string] $DisplayName = 'Sales-ops agent (demo)',
  [string] $DatabricksHost,
  # Optional: client ID of your own management app registration (the docs
  # recommend one). Without it, the Microsoft Graph PowerShell app is used.
  [string] $ManagementClientId,
  [switch] $AddToDatabricks
)

$ErrorActionPreference = 'Stop'
$StateDir = Join-Path $PSScriptRoot '../../.demo'
$StateFile = Join-Path $StateDir 'agent_identity.json'
$DatabricksResource = '2ff814a6-3304-4ab8-85cb-cd0e6f879c1d'   # Azure Databricks first-party app ID
$Headers = @{ 'OData-Version' = '4.0' }

function Connect-Graph {
  $scopes = 'AgentIdentityBlueprint.Create', 'AgentIdentityBlueprint.AddRemoveCreds.All',
            'AgentIdentityBlueprint.UpdateAuthProperties.All', 'AgentIdentityBlueprintPrincipal.Create', 'User.Read'
  $params = @{ Scopes = $scopes; TenantId = $TenantId; ContextScope = 'Process'; NoWelcome = $true }
  if ($ManagementClientId) { $params.ClientId = $ManagementClientId }
  Connect-MgGraph @params | Out-Null
  Write-Host "Signed in to Graph as $((Get-MgContext).Account)"
}

function Get-Token([hashtable] $form) {
  $resp = Invoke-RestMethod -Method Post -Uri "https://login.microsoftonline.com/$TenantId/oauth2/v2.0/token" `
    -ContentType 'application/x-www-form-urlencoded' -Body $form
  return $resp.access_token
}

function Get-BlueprintGraphToken($s) {
  Get-Token @{ client_id = $s.blueprintAppId; client_secret = $s.blueprintSecret
               scope = 'https://graph.microsoft.com/.default'; grant_type = 'client_credentials' }
}

switch ($Action) {
  'Create' {
    if (Test-Path $StateFile) { throw "$StateFile exists. Run -Action Delete first or remove the file." }
    Connect-Graph
    $me = Invoke-MgGraphRequest -Method GET -Uri 'https://graph.microsoft.com/v1.0/me?$select=id'

    # 1. Blueprint (an application object of type AgentIdentityBlueprint)
    $bp = Invoke-MgGraphRequest -Method POST -Uri 'https://graph.microsoft.com/v1.0/applications/' -Headers $Headers -Body (@{
        '@odata.type'         = 'Microsoft.Graph.AgentIdentityBlueprint'
        displayName           = "$DisplayName blueprint"
        'sponsors@odata.bind' = @("https://graph.microsoft.com/v1.0/users/$($me.id)")
        'owners@odata.bind'   = @("https://graph.microsoft.com/v1.0/users/$($me.id)")
      } | ConvertTo-Json -Depth 5)
    Write-Host "Blueprint: $($bp.appId)"

    # 2. Demo credential (production: federated credential from a managed identity)
    $secret = Invoke-MgGraphRequest -Method POST -Uri "https://graph.microsoft.com/v1.0/applications/$($bp.id)/addPassword" -Body (@{
        passwordCredential = @{ displayName = 'demo'; endDateTime = (Get-Date).ToUniversalTime().AddDays(30).ToString('o') }
      } | ConvertTo-Json)

    # 3. Blueprint principal
    $bpp = Invoke-MgGraphRequest -Method POST -Uri 'https://graph.microsoft.com/v1.0/serviceprincipals/microsoft.graph.agentIdentityBlueprintPrincipal' `
      -Headers $Headers -Body (@{ appId = $bp.appId } | ConvertTo-Json)

    $state = [ordered]@{
      tenantId = $TenantId; blueprintObjectId = $bp.id; blueprintAppId = $bp.appId
      blueprintPrincipalId = $bpp.id; blueprintSecret = $secret.secretText
    }

    # 4. Agent identity, created by the blueprint itself (new secrets can take a minute to work)
    Start-Sleep -Seconds 30
    $bpToken = Get-BlueprintGraphToken $state
    $ai = Invoke-RestMethod -Method Post -Uri 'https://graph.microsoft.com/beta/servicePrincipals/microsoft.graph.agentIdentity' `
      -Headers @{ Authorization = "Bearer $bpToken"; 'OData-Version' = '4.0' } -ContentType 'application/json' -Body (@{
        displayName              = $DisplayName
        agentIdentityBlueprintId = $bp.appId
        'sponsors@odata.bind'    = @("https://graph.microsoft.com/v1.0/users/$($me.id)")
      } | ConvertTo-Json)
    $state.agentIdentityId = $ai.id
    $state.agentIdentityAppId = if ($ai.appId) { $ai.appId } else { $ai.id }

    New-Item -ItemType Directory -Force -Path $StateDir | Out-Null
    $state | ConvertTo-Json | Set-Content -Path $StateFile
    Write-Host "Agent identity: $($state.agentIdentityAppId) (saved to $StateFile)"
    Write-Host 'Next: it should appear in Entra > Agent ID and in the Agent 365 inventory. Assign a Conditional Access policy to it there.'
  }

  'Test' {
    if (-not $DatabricksHost) { throw '-DatabricksHost is required for Test.' }
    $s = Get-Content $StateFile | ConvertFrom-Json

    # Step 1: blueprint gets an exchange token scoped to the agent identity (fmi_path)
    $t1 = Get-Token @{ client_id = $s.blueprintAppId; client_secret = $s.blueprintSecret
                       scope = 'api://AzureADTokenExchange/.default'; grant_type = 'client_credentials'
                       fmi_path = $s.agentIdentityAppId }
    Write-Host '[1/3] Blueprint exchange token: OK'

    # Step 2: agent identity uses it as a client assertion for an Azure Databricks token
    try {
      $t2 = Get-Token @{ client_id = $s.agentIdentityAppId; grant_type = 'client_credentials'
                         client_assertion_type = 'urn:ietf:params:oauth:client-assertion-type:jwt-bearer'
                         client_assertion = $t1; scope = "$DatabricksResource/.default" }
      Write-Host '[2/3] Agent identity token for Azure Databricks: OK'
    } catch {
      Write-Host "[2/3] Entra refused a Databricks token for the agent identity: $($_.ErrorDetails.Message)"
      Write-Host 'Result: use the Databricks App service principal for data access (fallback design).'
      return
    }

    if ($AddToDatabricks) {
      Write-Host "Adding $($s.agentIdentityAppId) to the workspace as a service principal (databricks CLI)..."
      databricks service-principals create --application-id $s.agentIdentityAppId --display-name 'sales-ops-agent-identity' | Out-Null
    }

    # Step 3: does Databricks accept it?
    try {
      $who = Invoke-RestMethod -Uri "$DatabricksHost/api/2.0/preview/scim/v2/Me" -Headers @{ Authorization = "Bearer $t2" }
      Write-Host "[3/3] Databricks accepted the token. current user: $($who.userName)"
      Write-Host 'Result: the agent identity can be a Databricks principal. Grant it in Unity Catalog and add it to ops.region_access.'
    } catch {
      $code = $_.Exception.Response.StatusCode.value__
      Write-Host "[3/3] Databricks rejected the token (HTTP $code): $($_.ErrorDetails.Message)"
      if (-not $AddToDatabricks) { Write-Host 'Try again with -AddToDatabricks: the principal may simply be missing from the workspace.' }
      Write-Host 'Otherwise: keep the fallback design (tools run as the app service principal).'
    }
  }

  'Delete' {
    if (-not (Test-Path $StateFile)) { Write-Host 'Nothing to delete.'; return }
    $s = Get-Content $StateFile | ConvertFrom-Json
    Connect-Graph
    if ($s.agentIdentityId) {
      try {
        $bpToken = Get-BlueprintGraphToken $s
        Invoke-RestMethod -Method Delete -Uri "https://graph.microsoft.com/beta/servicePrincipals/$($s.agentIdentityId)/microsoft.graph.agentIdentity" `
          -Headers @{ Authorization = "Bearer $bpToken"; 'OData-Version' = '4.0' } | Out-Null
        Write-Host 'Agent identity deleted.'
      } catch { Write-Warning "Agent identity delete failed: $($_.ErrorDetails.Message)" }
    }
    Invoke-MgGraphRequest -Method DELETE -Uri "https://graph.microsoft.com/v1.0/applications/$($s.blueprintObjectId)" | Out-Null
    Write-Host 'Blueprint deleted (its principal goes with it).'
    Remove-Item $StateFile
  }
}
