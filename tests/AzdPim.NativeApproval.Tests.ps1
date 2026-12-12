#Requires -Version 7.6
# Exercise the native process, azd import, CLI parser, vendored Graph session
# assessment, workflow update and assignment request with no external tools.
BeforeAll {
    $root = Join-Path $TestDrive 'approved'
    $sdk = Join-Path $root 'modules/Microsoft.Graph.Authentication/2.30.0'
    New-Item -ItemType Directory -Path $sdk -Force | Out-Null
    Copy-Item (Join-Path $PSScriptRoot '../scripts') $root -Recurse
    New-ModuleManifest -Path "$sdk/Microsoft.Graph.Authentication.psd1" -RootModule 'fake.psm1' -ModuleVersion '2.30.0'
    @'
function Get-MgEnvironment { @{ Name = 'Global' } }
function Connect-MgGraph { Trace 'interactive'; throw 'No login' }
function Get-MgContext {
    if ($case -eq 'missing-session') { return }
    $account = if ($case -in 'graph-account','both-accounts' -or $global:drift) { 'other@example.invalid' } else { $operator }
    $scopes = @(
        'AuthenticationContext.ReadWrite.All', 'Policy.Read.All', 'Policy.ReadWrite.ConditionalAccess',
        'RoleManagement.Read.Directory', 'RoleManagementPolicy.ReadWrite.Directory',
        'Application.ReadWrite.All', 'AppRoleAssignment.ReadWrite.All', 'PrivilegedAccess-CustomExt.ReadWrite.All'
    )
    if ($case -eq 'missing-scope') { $scopes = $scopes[1..($scopes.Count - 1)] }
    [pscustomobject]@{
        TenantId = if ($case -in 'graph-tenant','both-tenants') { $other } else { $tenant }
        Environment = 'Global'; AuthType = 'Delegated'; ContextScope = 'CurrentUser'
        Account = $account; Scopes = $scopes
    }
}
function Invoke-MgGraphRequest {
    param($Method,$Uri,$Body)
    if ($Method -ne 'GET') { Trace "write $Method $Uri $($Body.principalId)"; return @{} }
    if ($Uri -like '*/roleDefinitions*') { Trace 'probe'; return }
    if ($Uri -like "*/applications/${global:object}?*") {
        Trace 'application'
        return @{
            id = $global:object; appId = $global:client; signInAudience = 'AzureADMyOrg'
            displayName = if ($case -eq 'wrong-display') { 'other' } else { 'azd-pim fixture - Session Revocation' }
            identifierUris = @("api://example.logic.azure.com/$global:client")
            api = @{ requestedAccessTokenVersion = 2 }
        }
    }
    if ($Uri -like '*/appRoleAssignments') {
        Trace 'lookup'
        if ($case -eq 'late-principal') { $env:AZD_PIM_REVOCATION_LOGIC_APP_PRINCIPAL_ID = $other }
        if ($case -eq 'late-account') { $global:drift = $true }
        return @{ value = @() }
    }
    if ($Uri -like '*/servicePrincipals?*') {
        return @{ value = @(@{ id = 'graph'; appRoles = @(@{
            value = 'User.RevokeSessions.All'; id = 'role'; allowedMemberTypes = @('Application')
        }) }) }
    }
    throw 'Unexpected Graph read'
}
'@ | Set-Content "$sdk/fake.psm1"

    # Replace unrelated orchestration stages in the temporary copy only.
    @'
function New-AzdPimPlan {
    Trace 'plan'
    if ($case -eq 'checkpoint-drift') { Add-Content $global:stateFile ' ' }
    if ($case -eq 'plan-drift') { $global:drift = $true }
    $tier = @{ roles = @(); roleRules = @() }
    @{ tenantId = if ($case -eq 'wrong-plan') { $other } else { $tenant }
       tiers = @{ privileged = $tier; lessPrivileged = $tier } }
}
function Invoke-AzdPimApply {
    param($Plan, $ExistingState, $Confirm, $StateChanged)
    Trace 'apply'
    if ($case -eq 'apply-drift') {
        $global:drift = $true
        Invoke-AzdPimGraphRequest -Method PATCH -Uri 'https://graph.microsoft.com/v1.0/fixture' -Body @{}
    }
    $ExistingState
}
function Write-AzdPimPlanReport { Trace 'report' }
Export-ModuleMember -Function New-AzdPimPlan,Invoke-AzdPimApply,Write-AzdPimPlanReport
'@ | Add-Content "$root/scripts/AzdPim.Graph.psm1"
    @'
function Get-AzdPimPortalLinks { [pscustomobject]@{ fixture = 'fixture' } }
function New-AzdPimDeploymentReceipt { @{} }
Export-ModuleMember -Function Get-AzdPimPortalLinks,New-AzdPimDeploymentReceipt
'@ | Add-Content "$root/scripts/AzdPim.Common.psm1"
    @'
function Invoke-AzdPimAzRest {
    param($Method,$Uri,$Body)
    if ($Method -eq 'POST' -and $Uri -like '*/listCallbackUrl?*') {
        return @{ value = 'https://example.logic.azure.com/workflows/a?api-version=2016-10-01' }
    }
    if ($Method -eq 'PUT') { Trace 'put'; $global:updated = $true; return }
    if ($Method -ne 'GET' -or $Uri -ne "https://management.azure.com${global:workflow}?api-version=2019-05-01") {
        Trace 'unexpected'; throw 'Unexpected ARM call'
    }
    $id = if ($case -eq 'arm-principal' -or ($case -eq 'recreated' -and $global:updated)) { $other } else { $principal }
    @{ id = $global:workflow; identity = @{ principalId = $id }; location = 'fixture'; tags = @{}
       properties = @{ definition = @{ triggers = @{ manual = @{} } }; parameters = @{} } }
}
function Resolve-AzdPimExtensionApplication {
    Trace 'resolve'
    @{ objectId = $object; clientId = $client; identifierUri = "api://example.logic.azure.com/$client" }
}
function Set-AzdPimRevocationCustomExtension { Trace 'extension'; 'fixture' }
function Enable-AzdPimRevocationExtensionForRoles { Trace 'link' }
Export-ModuleMember -Function Enable-AzdPimRevocationExtensionForRoles
'@ | Add-Content "$root/scripts/AzdPim.Optional.psm1"
    @'
$case = $env:FIXTURE
$tenant = '11111111-1111-4111-8111-111111111111'
$sub = '22222222-2222-4222-8222-222222222222'
$object = '33333333-3333-4333-8333-333333333333'
$client = '44444444-4444-4444-8444-444444444444'
$principal = '55555555-5555-4555-8555-555555555555'
$other = '66666666-6666-4666-8666-666666666666'
$operator = 'operator@example.invalid'
$workflow = "/subscriptions/$sub/resourceGroups/rg/providers/Microsoft.Logic/workflows/pim-revoke-example"
$global:drift = $global:updated = $false
$env:AZD_GUI_APPROVED_PROJECT_ROOT = if ($case -eq 'wrong-root') { "$PWD/other" } else { $PWD.ProviderPath }
$env:AZD_GUI_APPROVED_ENVIRONMENT = 'fixture'
$env:AZD_GUI_APPROVED_STATE_SHA256 = $env:FIXTURE_DIGEST
$global:stateFile = "$PWD/.azure/fixture/azd-pim-state.json"
if ($case -eq 'pre-override') { $env:AZD_PIM_STATE_PATH = "$PWD/elsewhere" }
$env:AZD_GUI_APPROVED_TENANT_ID = $tenant
$env:AZD_GUI_APPROVED_SUBSCRIPTION_ID = $sub
$env:AZD_GUI_APPROVED_OPERATOR_ACCOUNT = $operator
$env:AZD_GUI_APPROVED_WORKFLOW_RESOURCE_ID = $workflow
$env:AZD_GUI_APPROVED_WORKFLOW_HOSTNAME = 'example.logic.azure.com'
$env:AZD_GUI_APPROVED_APPLICATION_OBJECT_ID = $object
$env:AZD_GUI_APPROVED_APPLICATION_CLIENT_ID = $client
$env:AZD_PIM_REVOCATION_LOGIC_APP_PRINCIPAL_ID = $principal
if ($case -ne 'partial') { $env:AZD_GUI_APPROVED_WORKFLOW_PRINCIPAL_ID = $principal }
function Trace($text) { Add-Content -LiteralPath "$case.log" -Value $text }
function azd {
    $global:LASTEXITCODE = 0
    if ($args[1] -eq 'set') { Trace 'set'; return }
    Trace 'import'
    if ($case -eq 'failed-import') { $global:LASTEXITCODE = 1 }
    'AZD_PIM_MODE=enforced'
    'AZD_PIM_ENABLE_SESSION_REVOCATION=true'
    'AZURE_RESOURCE_GROUP=rg'
    if ($case -eq 'wrong-environment') { 'AZURE_ENV_NAME=other' } else { 'AZURE_ENV_NAME=fixture' }
    if ($case -eq 'override') { "AZD_PIM_STATE_PATH=$PWD/redirected" }
    'AZD_GUI_APPROVED_PROJECT_ROOT=/untrusted'
    'AZD_GUI_APPROVED_ENVIRONMENT=other'
    'AZD_GUI_APPROVED_STATE_SHA256=absent'
    "AZD_PIM_REVOCATION_LOGIC_APP_RESOURCE_ID=$workflow"
    "AZD_PIM_REVOCATION_APPLICATION_OBJECT_ID=$object"
    "AZD_PIM_REVOCATION_APPLICATION_CLIENT_ID=$client"
    # Imported values must never replace the approval snapshot.
    "AZD_GUI_APPROVED_TENANT_ID=$other"
    "AZD_GUI_APPROVED_SUBSCRIPTION_ID=$other"
    "AZD_GUI_APPROVED_WORKFLOW_PRINCIPAL_ID=$other"
    'AZD_GUI_APPROVED_OPERATOR_ACCOUNT=other@example.invalid'
    if ($case -eq 'import-tenant') { "AZURE_TENANT_ID=$other" } else { "AZURE_TENANT_ID=$tenant" }
    if ($case -eq 'import-sub') { "AZURE_SUBSCRIPTION_ID=$other" } else { "AZURE_SUBSCRIPTION_ID=$sub" }
    if ($case -eq 'principal') { "AZD_PIM_REVOCATION_LOGIC_APP_PRINCIPAL_ID=$other" }
    elseif ($case -ne 'missing-output') { "AZD_PIM_REVOCATION_LOGIC_APP_PRINCIPAL_ID=$principal" }
}
function az {
    $global:LASTEXITCODE = 0
    if (($args -join ' ') -ne 'account show --output json') { Trace 'unexpected'; throw 'Unexpected CLI call' }
    Trace 'cli'
    @{
        id = if ($case -eq 'cli-sub') { $other } else { $sub }
        tenantId = if ($case -in 'cli-tenant','both-tenants') { $other } else { $tenant }
        user = @{ type = 'user'; name = if ($case -in 'cli-account','both-accounts') { 'other@example.invalid' } else { $operator } }
    } | ConvertTo-Json -Compress
}
& ./scripts/Post-Provision.Native.ps1
exit $LASTEXITCODE
'@ | Set-Content "$root/runner.ps1"

    function Invoke-Fixture($scenario) {
        $directory = "$root/.azure/fixture"
        New-Item -ItemType Directory $directory -Force | Out-Null
        [IO.File]::SetUnixFileMode("$root/.azure", 0x1c0)
        [IO.File]::SetUnixFileMode($directory, 0x1c0)
        $application = @{
            objectId = '33333333-3333-4333-8333-333333333333'
            clientId = '44444444-4444-4444-8444-444444444444'
            ownershipSource = if ($scenario -eq 'legacy') { 'legacyEnvironmentValidated' } else { 'explicitAdoption' }
            configurationState = 'configured'
            identifierUri = 'api://example.logic.azure.com/44444444-4444-4444-8444-444444444444'
        }
        if ($scenario -eq 'missing-record') { $application = $null }
        $stateFile = "$directory/azd-pim-state.json"
        @{
            tenantId = if ($scenario -eq 'foreign-state') { 'other' } else { '11111111-1111-4111-8111-111111111111' }
            schemaVersion = '1.1'; contexts = @{}; conditionalAccessPolicies = @{}
            appliedRoleRules = @{}; pendingRoleRules = @{}
            optionalResources = @{ sessionRevocation = @{ application = $application } }
        } | ConvertTo-Json -Depth 10 | Set-Content $stateFile
        [IO.File]::SetUnixFileMode($stateFile, 0x180)
        $digest = (Get-FileHash $stateFile).Hash.ToLowerInvariant()
        if ($scenario -eq 'stale') { $digest = '0' * 64 }
        if ($scenario -eq 'missing-state') { Remove-Item $stateFile }
        $start = [Diagnostics.ProcessStartInfo]::new([Environment]::ProcessPath)
        $start.Environment['FIXTURE_DIGEST'] = $digest
        $start.WorkingDirectory = $root
        $start.UseShellExecute = $false
        $start.RedirectStandardOutput = $start.RedirectStandardError = $true
        foreach ($key in @($start.Environment.Keys -match '^(AZURE_|AZD_)')) { $start.Environment.Remove($key) | Out-Null }
        $start.Environment['PSModulePath'] = "$root/modules"
        $start.Environment['PATH'] = $root
        $start.Environment['FIXTURE'] = $scenario
        $start.Arguments = '-NoLogo -NoProfile -NonInteractive -File runner.ps1'
        $child = [Diagnostics.Process]::Start($start)
        try {
            $out = $child.StandardOutput.ReadToEndAsync()
            $err = $child.StandardError.ReadToEndAsync()
            if (-not $child.WaitForExit(20000)) { $child.Kill($true); throw 'Fixture timed out' }
            [pscustomobject]@{
                Code = $child.ExitCode; Output = $out.Result; Error = $err.Result
                Calls = @(Get-Content "$root/$scenario.log" -ErrorAction SilentlyContinue)
            }
        } finally { $child.Dispose() }
    }
}

Describe 'Native approval boundaries' -Skip:(-not $IsLinux) {
    BeforeEach { New-Item -ItemType Directory "$root/reports" -Force | Out-Null }
    AfterEach { Remove-Item "$root/reports" -Recurse -Force }

    It 'rejects <_> with no writes or login' -ForEach @(
        'wrong-root','wrong-environment','override','pre-override','missing-state','missing-record',
        'foreign-state','legacy','stale','wrong-display','checkpoint-drift','partial','failed-import','import-tenant','import-sub','principal','missing-output',
        'cli-sub','cli-tenant','cli-account','both-tenants','both-accounts',
        'graph-tenant','graph-account','missing-session','missing-scope','arm-principal','wrong-plan','plan-drift'
    ) {
        $result = Invoke-Fixture $_
        $result.Code | Should -Be 1
        $result.Output | Should -BeNullOrEmpty
        $result.Error.TrimEnd() | Should -BeExactly 'The azd-pim post-provision stage failed.'
        @($result.Calls | Where-Object { $_ -notin 'import','cli','probe','plan','application' }) | Should -BeNullOrEmpty
        if ($_ -eq 'wrong-display') { $result.Calls | Should -Contain 'application' }
        if ($_ -in 'wrong-plan','plan-drift','checkpoint-drift') { $result.Calls | Should -Contain 'plan' }
        else { $result.Calls | Should -Not -Contain 'plan' }
        if ($_ -like 'cli-*' -or $_ -like 'both-*') {
            $result.Calls | Should -Contain 'cli'
            $result.Calls | Should -Not -Contain 'probe'
        }
        Get-ChildItem "$root/reports" | Should -BeNullOrEmpty
    }

    It 'checks the active session again inside Graph dispatch' {
        $result = Invoke-Fixture 'apply-drift'
        $result.Code | Should -Be 1
        $result.Calls | Should -Contain 'apply'
        @($result.Calls -match '^(write|interactive|state)') | Should -BeNullOrEmpty
    }

    It 'blocks assignment after <_> at the write boundary' -ForEach 'recreated','late-principal','late-account' {
        $result = Invoke-Fixture $_
        $result.Code | Should -Be 1
        $result.Calls | Should -Contain 'lookup'
        @($result.Calls -match '^(write|interactive|extension|link|set)') | Should -BeNullOrEmpty
    }

    It 'reuses the approved session and posts only to the approved principal despite import overrides' {
        $result = Invoke-Fixture 'approved'
        $result.Code | Should -Be 0 -Because ($result.Calls -join ',')
        $result.Output | Should -Match '"hostname":"example.logic.azure.com"'
        $result.Calls | Should -Contain 'probe'
        $result.Calls | Should -Contain 'application'
        [int][IO.File]::GetUnixFileMode("$root/.azure/fixture/azd-pim-state.json") | Should -Be 0x180
        $result.Calls | Should -Contain 'apply'
        $result.Calls | Should -Not -Contain 'interactive'
        $id = '55555555-5555-4555-8555-555555555555'
        @($result.Calls -match '^write') | Should -Be @("write POST https://graph.microsoft.com/v1.0/servicePrincipals/$id/appRoleAssignments $id")
    }
}
