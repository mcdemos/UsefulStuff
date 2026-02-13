<#
.SYNOPSIS
  From inside an Azure VM, discover the VM's resource group via IMDS,
  retrieve the clientId of the first UAMI found in that RG,
  and list all resources in the RG via ARM REST.

.OUTPUTS
  Writes resource table and returns resource objects.
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

function ConvertFrom-Base64Url {
  param([Parameter(Mandatory)] [string] $Base64Url)

  $s = $Base64Url.Replace('-', '+').Replace('_', '/')
  switch ($s.Length % 4) {
    2 { $s += '==' }
    3 { $s += '=' }
    0 { }
    default { throw "Invalid Base64Url length." }
  }
  [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($s))
}

function Decode-Jwt {
  param([Parameter(Mandatory)][string] $Jwt)

  $Jwt = $Jwt.Trim()
  if ($Jwt -like "Bearer *") {
    $Jwt = $Jwt.Substring(7).Trim()
  }

  $parts = $Jwt.Split('.')
  if ($parts.Count -lt 2) {
    throw "Not a JWT: expected header.payload[.signature]"
  }

  [pscustomobject]@{ Header = (ConvertFrom-Base64Url $parts[0]) | ConvertFrom-Json; Payload = (ConvertFrom-Base64Url $parts[1]) | ConvertFrom-Json }
}

# ---------- IMDS: Instance metadata ----------
function Get-InstanceMetadata {
  Invoke-RestMethod -Method get -Uri "http://169.254.169.254/metadata/instance?api-version=2025-04-07" -Headers @{ "Metadata" = "true" } -NoProxy -TimeoutSec 30
}

# ---------- IMDS: Managed Identity token for ARM ----------
function Get-ArmAccessToken {
  param([Parameter(Mandatory=$false)][string] $ClientId)

  $uri = "http://169.254.169.254/metadata/identity/oauth2/token?api-version=2018-02-01&resource=$([System.Uri]::EscapeDataString("https://management.azure.com/"))"
  if ($ClientId) {
    $uri += "&client_id=$([System.Uri]::EscapeDataString($ClientId))"
  }

  $resp = Invoke-RestMethod -Method get -Uri $uri -Headers @{ "Metadata" = "true" } -NoProxy -TimeoutSec 30

  try {
    $resp.access_token
  } catch {
    throw "Token response did not include access_token. Raw: $($resp | ConvertTo-Json -Depth 10)"
  }
}

# ---------- ARM REST: Paged GET ----------
function Invoke-ArmPagedGet {
  param(
    [Parameter(Mandatory=$true)][string] $FirstUri,
    [Parameter(Mandatory=$true)][string] $AccessToken
  )

  $all = @()
  $next = $FirstUri

  try {
    while ($next) {
      $resp = Invoke-RestMethod -Method get -Uri $next -Headers @{ "Authorization" = "Bearer $AccessToken" } -NoProxy -TimeoutSec 30
      if ($resp.value) {
        $all += $resp.value
      }
      $next = $resp.nextLink
    }
  } catch {
  }

  $all
}

# ===================== Main =====================
$md = Get-InstanceMetadata
try {
  $subId = $md.compute.subscriptionId
  $rgName = $md.compute.resourceGroupName
} catch {
  throw "Could not determine subscriptionId/resourceGroupName from IMDS. Metadata: $($md | ConvertTo-Json -Depth 10)"
}

if (-not $subId -or -not $rgName) {
  throw "Could not determine subscriptionId/resourceGroupName from IMDS. Compute block: $($md.compute | ConvertTo-Json -Depth 10)"
}

Write-Host "Discovered from IMDS:" -ForegroundColor Cyan
Write-Host "  SubscriptionId : $subId"
Write-Host "  ResourceGroup  : $rgName"
Write-Host ""

# Token for ARM (system-assigned by default)
$armToken = Get-ArmAccessToken

$decoded = Decode-Jwt $armToken
if ($decoded.Payload.PSObject.Properties.Match("iat")) {
  $decoded.Payload.iat = $decoded.Payload.iat.ToString() + " (" + [DateTimeOffset]::FromUnixTimeSeconds([int64]$Decoded.Payload.iat).ToString("u") + ")"
}
if ($decoded.Payload.PSObject.Properties.Match("nbf")) {
  $decoded.Payload.nbf = $decoded.Payload.nbf.ToString() + " (" + [DateTimeOffset]::FromUnixTimeSeconds([int64]$Decoded.Payload.nbf).ToString("u") + ")"
}
if ($decoded.Payload.PSObject.Properties.Match("exp")) {
  $decoded.Payload.exp = $decoded.Payload.exp.ToString() + " (" + [DateTimeOffset]::FromUnixTimeSeconds([int64]$Decoded.Payload.exp).ToString("u") + ")"
}
if ($decoded.Payload.PSObject.Properties.Match("xms_tcdt")) {
  $decoded.Payload.xms_tcdt = $decoded.Payload.xms_tcdt.ToString() + " (" + [DateTimeOffset]::FromUnixTimeSeconds([int64]$Decoded.Payload.xms_tcdt).ToString("u") + ")"
}
#$decoded.Payload | Format-List

# ---- Retrieve first UAMI in the RG and its clientId ----
$uamis = Invoke-ArmPagedGet -FirstUri "https://management.azure.com/subscriptions/$subId/resourceGroups/$rgName/providers/Microsoft.ManagedIdentity/userAssignedIdentities?api-version=2024-11-30" -AccessToken $armToken
#ConvertTo-Json $uamis -Depth 100

$firstUamiClientId = $null
if ($uamis.Count -gt 0) {
  $firstUamiClientId = $uamis[0].properties.clientId
  Write-Host "First UAMI found in RG:" -ForegroundColor Cyan
  Write-Host "  Name     : $($uamis[0].name)"
  Write-Host "  Resource : $($uamis[0].id)"
  Write-Host "  clientId : $firstUamiClientId"
  Write-Host ""
} else {
  Write-Host "No user-assigned managed identities found in resource group '$rgName'." -ForegroundColor Yellow
  Write-Host ""
}

# List all resources in the RG via ARM Resources - List By Resource Group.
$resources = Invoke-ArmPagedGet -FirstUri "https://management.azure.com/subscriptions/$subId/resourceGroups/$rgName/resources?api-version=2021-04-01" -AccessToken $armToken

#ConvertTo-Json $resources -Depth 100
#$resources | Select-Object name, type, location, id | Sort-Object type, name | Format-Table -AutoSize

Connect-AzAccount -Identity -AccountId $firstUamiClientId
Set-AzContext -SubscriptionId $subId
