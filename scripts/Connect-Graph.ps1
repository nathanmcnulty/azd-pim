#Requires -Version 7.6
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [guid] $TenantId,
    [string] $ExpectedClientId,
    [switch] $IncludeAllOptionalPermissions
)

$ErrorActionPreference = 'Stop'
Import-Module Microsoft.Graph.Authentication -MinimumVersion 2.42.0 -Force
Import-Module (Join-Path $PSScriptRoot 'AzdPim.Authentication.psm1') -Force

$scopeParameters = if ($IncludeAllOptionalPermissions) {
    @{ IncludeEmergencyAccessGroup = $true; NotificationMode = 'polling'; EnableSessionRevocation = $true }
} else {
    @{}
}
$scopes = Get-AzdPimGraphPermissionScope @scopeParameters
$operator = Get-AzdPimAzureOperatorContext
if ($operator.tenantId -ne $TenantId) {
    throw "The requested tenant '$TenantId' does not match the selected Azure CLI tenant '$($operator.tenantId)'."
}
$clientId = if ($PSBoundParameters.ContainsKey('ExpectedClientId')) {
    Get-AzdPimGraphClientId -ClientId $ExpectedClientId
} else {
    if ([string]::IsNullOrWhiteSpace($env:AZD_PIM_GRAPH_CLIENT_ID)) {
        Import-Module (Join-Path $PSScriptRoot 'AzdPim.Common.psm1') -Force
        Import-AzdEnvironment
    }
    Get-AzdPimGraphClientId
}
$session = Connect-AzdPimGraph `
    -TenantId $TenantId `
    -ExpectedAccount $operator.account `
    -ExpectedClientId $clientId `
    -Scopes $scopes `
    -AllowInteractive `
    -AllowContextReplacement
$session | ConvertTo-Json -Depth 5
