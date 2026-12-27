#Requires -Version 7.6
Set-StrictMode -Version Latest

$vendorModule = Join-Path $PSScriptRoot 'vendor/Azd.GraphAuthentication/Azd.GraphAuthentication.psd1'
Import-Module $vendorModule -Force -ErrorAction Stop

function Get-AzdPimGraphPermissionScope {
    [CmdletBinding()]
    param(
        [switch] $IncludeEmergencyAccessGroup,
        [ValidateSet('none', 'sentinel', 'polling')] [string] $NotificationMode = 'none',
        [switch] $EnableSessionRevocation,
        [switch] $ReadOnly
    )

    $scopes = @('Policy.Read.All', 'RoleManagement.Read.Directory')
    if ($IncludeEmergencyAccessGroup) { $scopes += 'Group.Read.All' }
    if ($ReadOnly) {
        $scopes += @('AuthenticationContext.Read.All', 'RoleManagementPolicy.Read.Directory')
        return @($scopes | Sort-Object -Unique)
    }
    $scopes += @('AuthenticationContext.ReadWrite.All', 'Policy.ReadWrite.ConditionalAccess', 'RoleManagementPolicy.ReadWrite.Directory')
    if ($NotificationMode -eq 'polling') {
        $scopes += @('Application.Read.All', 'AppRoleAssignment.ReadWrite.All')
    }
    if ($EnableSessionRevocation) {
        $scopes += @(
            'Application.ReadWrite.All'
            'AppRoleAssignment.ReadWrite.All'
            'PrivilegedAccess-CustomExt.ReadWrite.All'
        )
    }
    return @($scopes | Sort-Object -Unique)
}

function Connect-AzdPimGraph {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [guid] $TenantId,
        [Parameter(Mandatory)] [string] $ExpectedAccount,
        [string[]] $Scopes = (Get-AzdPimGraphPermissionScope),
        [switch] $AllowInteractive,
        [switch] $AllowContextReplacement,
        [ValidateRange(60, 900)] [int] $ClientTimeoutSeconds = 300
    )

    $connectParameters = @{
        TenantId = $TenantId.Guid
        ExpectedAccount = $ExpectedAccount
        Scopes = $Scopes
        ProbeUri = '/v1.0/roleManagement/directory/roleDefinitions?$select=id'
        Environment = 'Global'
        ClientTimeoutSeconds = $ClientTimeoutSeconds
    }
    if ($AllowInteractive) {
        $connectParameters.AllowInteractive = $true
    }
    if ($AllowContextReplacement) {
        $connectParameters.AllowContextReplacement = $true
    }

    return Connect-AzdGraphSession @connectParameters
}

function Get-AzdPimAzureOperatorContext {
    [CmdletBinding()]
    param()

    if (-not (Get-Command az -ErrorAction SilentlyContinue)) {
        throw 'Azure CLI (az) was not found on PATH.'
    }
    $subscription = if ($env:AZURE_SUBSCRIPTION_ID) { @('--subscription', $env:AZURE_SUBSCRIPTION_ID) } else { @() }
    $rawContext = az account show @subscription --output json
    if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace(($rawContext -join [Environment]::NewLine))) {
        throw 'Azure CLI is not signed in. Run az login for the intended tenant and administrator.'
    }
    try {
        $context = ($rawContext -join [Environment]::NewLine) | ConvertFrom-Json -ErrorAction Stop
    }
    catch {
        throw "Azure CLI returned an invalid account context: $($_.Exception.Message)"
    }

    if ([string] $context.user.type -ine 'user') {
        throw 'azd-pim requires an Azure CLI user account so Microsoft Graph can use the same administrator identity.'
    }
    $account = [string] $context.user.name
    if ($account -notmatch '^[^@\s]+@[^@\s]+$') {
        throw 'The selected Azure CLI user does not expose a valid administrator user principal name.'
    }
    $tenantId = [guid]::Empty
    if (-not [guid]::TryParse([string] $context.tenantId, [ref] $tenantId)) {
        throw 'The selected Azure CLI account does not expose a valid tenant ID.'
    }

    if ($env:AZURE_TENANT_ID -and $tenantId.Guid -ine $env:AZURE_TENANT_ID) {
        throw 'The Azure CLI subscription tenant does not match AZURE_TENANT_ID in the azd environment.'
    }
    return [pscustomobject] [ordered]@{
        tenantId = $tenantId
        account = $account
    }
}

function Connect-AzdPimConfiguredGraph {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [guid] $TenantId,
        [Parameter(Mandatory)] [string] $ExpectedAccount,
        [Parameter(Mandatory)] [object] $Configuration,
        [switch] $AllowInteractive,
        [switch] $AllowContextReplacement,
        [switch] $NonInteractive,
        [switch] $ReadOnly
    )

    $scopeParameters = @{
        IncludeEmergencyAccessGroup = -not [string]::IsNullOrWhiteSpace($Configuration.EmergencyAccessGroupId)
        NotificationMode = $Configuration.NotificationMode
        EnableSessionRevocation = $Configuration.EnableSessionRevocation
        ReadOnly = $ReadOnly
    }
    $scopes = Get-AzdPimGraphPermissionScope @scopeParameters
    if ($NonInteractive) {
        return Connect-AzdPimGraphWithAzureCli -TenantId $TenantId -ExpectedAccount $ExpectedAccount -Scopes $scopes
    }
    return Connect-AzdPimGraph `
        -TenantId $TenantId `
        -ExpectedAccount $ExpectedAccount `
        -Scopes $scopes `
        -AllowInteractive:$AllowInteractive `
        -AllowContextReplacement:$AllowContextReplacement
}

function Test-AzdPimInteractiveSetup {
    return -not ([Console]::IsInputRedirected -or $env:CI -match '^(1|true|yes)$' -or
        $env:AZD_NON_INTERACTIVE -match '^(1|true|yes)$')
}

function Connect-AzdPimGraphWithAzureCli {
    param([guid] $TenantId, [string] $ExpectedAccount, [string[]] $Scopes)

    $resourceScopes = @($Scopes | ForEach-Object { "https://graph.microsoft.com/$_" })
    $target = if ($env:AZURE_SUBSCRIPTION_ID) { @('--subscription', $env:AZURE_SUBSCRIPTION_ID) } else { @('--tenant', $TenantId.Guid) }
    $token = az account get-access-token @target --scope @resourceScopes --query accessToken --output tsv --only-show-errors 2>$null
    if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($token)) {
        throw "Azure CLI could not acquire the required delegated Microsoft Graph scopes silently ($($Scopes -join ', ')). Use an interactive azd up to grant consent through Microsoft Graph PowerShell."
    }
    $secureToken = ConvertTo-SecureString -String $token -AsPlainText -Force
    try {
        Connect-MgGraph -AccessToken $secureToken -NoWelcome -ErrorAction Stop | Out-Null
    } catch {
        throw 'Microsoft Graph PowerShell could not initialize the Azure CLI access token.'
    } finally {
        $secureToken.Dispose()
        $token = $null
    }
    $context = Get-MgContext -ErrorAction Stop
    if ($null -eq $context -or [string]$context.AuthType -ne 'UserProvidedAccessToken' -or
        [string]$context.ContextScope -ne 'Process') {
        throw 'Microsoft Graph PowerShell did not return a process-scoped access token context.'
    }
    $missing = @($Scopes | Where-Object { $_ -notin @($context.Scopes) })
    if ($context.TenantId -ine $TenantId.Guid -or $context.Account -ine $ExpectedAccount -or $missing.Count) {
        throw 'The Azure CLI Graph token does not match the selected tenant, administrator and required delegated scopes.'
    }
    Invoke-MgGraphRequest -Method GET -Uri 'https://graph.microsoft.com/v1.0/roleManagement/directory/roleDefinitions?$select=id' -OutputType PSObject -ErrorAction Stop | Out-Null
    return $context
}

Export-ModuleMember -Function @(
    'Test-AzdPimInteractiveSetup',
    'Connect-AzdPimGraphWithAzureCli',
    'Get-AzdPimGraphPermissionScope',
    'Get-AzdPimAzureOperatorContext',
    'Connect-AzdPimGraph',
    'Connect-AzdPimConfiguredGraph'
)
