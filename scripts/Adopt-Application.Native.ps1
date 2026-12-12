#Requires -Version 7.6
# In-process contract only. The trusted host owns the project lock, verified
# readers and one-shot decision. No environment import, login or lifecycle hook.
using namespace System.Text.Json
using namespace System.Text.Json.Nodes
using namespace System.IO

param(
    [Parameter(Mandatory)] [System.Collections.IDictionary] $Decision,
    [Parameter(Mandatory)] [scriptblock] $ReadEvidence,
    [Parameter(Mandatory)] [scriptblock] $Recheck
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$WarningPreference = $InformationPreference = $ProgressPreference = 'SilentlyContinue'

function Get-ApprovalSnapshot {
    $fields = @(
        'tenantId', 'subscriptionId', 'operatorAccount', 'workflowResourceId', 'hostname',
        'workflowPrincipalId', 'objectId', 'clientId', 'environment', 'expiresAt', 'approved', 'expectedStateSha256'
    )
    $copy = [Collections.Generic.Dictionary[string,object]]::new()
    if ($Decision.psbase.Count -ne $fields.Count) { throw 'Unexpected fields.' }
    foreach ($key in $Decision.psbase.Keys) {
        if ($key -isnot [string] -or $key -cnotin $fields) { throw 'Unknown field.' }
        $value = $Decision[$key]
        if ($key -ceq 'approved') {
            if ($value -isnot [bool] -or -not $value) { throw 'Approval required.' }
        } elseif ($value -isnot [string]) { throw 'String required.' }
        $copy.Add($key, $value)
    }
    foreach ($key in $fields) {
        if (-not $copy.ContainsKey($key)) { throw 'Missing field.' }
    }
    foreach ($key in 'tenantId','subscriptionId','workflowPrincipalId','objectId','clientId') {
        $id = [guid]::ParseExact($copy[$key], 'D')
        if ($id -eq [guid]::Empty -or -not $id.Guid.Equals($copy[$key])) { throw 'Invalid ID.' }
    }
    if ($copy.environment -cnotmatch '\A[a-zA-Z0-9][a-zA-Z0-9_-]{0,63}\z' -or
        $copy.operatorAccount -cnotmatch '\A[^@\s\p{C}]+@[^@\s\p{C}]+\z' -or
        -not $copy.operatorAccount.Equals($copy.operatorAccount.ToLowerInvariant()) -or
        $copy.expectedStateSha256 -cnotmatch '\A(?:absent|[a-f0-9]{64})\z' -or
        $copy.expiresAt -cnotmatch '\A[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(?:\.[0-9]{1,7})?Z\z' -or
        $copy.hostname -cnotmatch '\A[a-z0-9.-]{1,253}\z' -or
        -not $copy.workflowResourceId.StartsWith("/subscriptions/$($copy.subscriptionId)/", [StringComparison]::Ordinal)) {
        throw 'Invalid decision.'
    }
    $canonical = New-AzdPimWorkflowHostObservation -WorkflowResourceId $copy.workflowResourceId -CallbackUri "https://$($copy.hostname)/"
    if ($null -eq $canonical -or -not $copy.workflowResourceId.Equals($canonical.workflowResourceId) -or
        -not $copy.hostname.Equals($canonical.hostname)) { throw 'Invalid workflow.' }
    return [Collections.ObjectModel.ReadOnlyDictionary[string,object]]::new($copy)
}

function Read-CheckedState {
    foreach ($directory in $azureRoot, $environmentRoot) {
        if (-not [Directory]::Exists($directory) -or ([File]::GetAttributes($directory) -band [FileAttributes]::ReparsePoint)) {
            throw 'Unsafe environment directory.'
        }
    }
    if (-not [Path]::Exists($path)) {
        if ($expected -cne 'absent') { throw 'Missing checkpoint.' }
        return
    }
    if (([File]::GetAttributes($path) -band [FileAttributes]::ReparsePoint) -or $expected -ceq 'absent') {
        throw 'Unexpected checkpoint.'
    }
    $bytes = [File]::ReadAllBytes($path)
    $hash = [Convert]::ToHexStringLower([Security.Cryptography.SHA256]::HashData($bytes))
    if (-not $hash.Equals($expected)) { throw 'Checkpoint changed.' }
    return ,$bytes
}

function Get-OwnershipState {
    $bytes = Read-CheckedState
    if ($null -eq $bytes) {
        $state = [JsonNode]::Parse('{"schemaVersion":"1.1","contexts":{},"conditionalAccessPolicies":{},"appliedRoleRules":{},"pendingRoleRules":{}}')
        $state['tenantId'] = [JsonValue]::Create([string]$approval.tenantId)
    } else {
        # Preserve unrelated state as JSON, including timestamps and numeric values.
        $options = [JsonDocumentOptions]::new()
        $options.AllowDuplicateProperties = $false
        $json = [Text.UTF8Encoding]::new($false, $true).GetString($bytes)
        $state = [JsonNode]::Parse($json, $null, $options)
        # The ordinary reader uses case-insensitive PSObject properties.
        # Reject a second differently cased tenant or ownership section.
        $null = ConvertFrom-Json -InputObject $json -DateKind String -Depth 100
        if ($state -isnot [JsonObject] -or -not $state['schemaVersion'].GetValue[string]().Equals('1.1') -or
            -not $state['tenantId'].GetValue[string]().Equals($approval.tenantId)) { throw 'Foreign checkpoint.' }
        foreach ($section in 'contexts','conditionalAccessPolicies','appliedRoleRules','pendingRoleRules') {
            if ($state[$section] -isnot [JsonObject]) { throw 'Invalid checkpoint.' }
        }
    }
    $parent = $state
    foreach ($section in 'optionalResources','sessionRevocation') {
        if (-not $parent.ContainsKey($section)) {
            if ($section -in $parent.get_Keys()) { throw 'Ambiguous section.' }
            $parent[$section] = [JsonObject]::new()
        }
        $parent = $parent[$section]
        if ($parent -isnot [JsonObject]) { throw 'Invalid ownership state.' }
    }
    if ('application' -in $parent.get_Keys()) { throw 'Application ownership already recorded.' }
    $now = [DateTimeOffset]::UtcNow.ToString('o')
    $state['updatedAt'] = [JsonValue]::Create($now)
    $parent['application'] = [JsonNode]::Parse((@{
        objectId = $approval.objectId
        clientId = $approval.clientId
        identifierUri = $identifierUri
        configurationState = 'configured'
        ownershipSource = 'explicitAdoption'
        recordedAt = $now
    } | ConvertTo-Json -Compress))
    return ,$state
}

try {
    Import-Module (Join-Path $PSScriptRoot 'AzdPim.Common.psm1') -Force -Scope Local
    Import-Module (Join-Path $PSScriptRoot 'AzdPim.Optional.psm1') -Force -Scope Local
    $approval = Get-ApprovalSnapshot
    $expiry = [DateTimeOffset]::Parse($approval.expiresAt, [cultureinfo]::InvariantCulture)
    if ($expiry -le [DateTimeOffset]::UtcNow -or $env:AZD_PIM_STATE_PATH) { throw 'Invalid authority.' }
    $azureRoot = [Path]::Combine([Path]::GetDirectoryName($PSScriptRoot), '.azure')
    $environmentRoot = [Path]::Combine($azureRoot, $approval.environment)
    $path = [Path]::Combine($environmentRoot, 'azd-pim-state.json')
    $expected = $approval.expectedStateSha256
    $identifierUri = "api://$($approval.hostname)/$($approval.clientId)"
    $state = Get-OwnershipState
    $checkpoint = [Text.Encoding]::UTF8.GetBytes($state.ToJsonString())
    $intended = [Convert]::ToHexStringLower([Security.Cryptography.SHA256]::HashData($checkpoint))

    $evidence = & $ReadEvidence $approval
    if ($evidence -is [array] -or -not $approval.tenantId.Equals($evidence.tenantId) -or
        -not $approval.subscriptionId.Equals($evidence.subscriptionId) -or
        -not $approval.operatorAccount.Equals($evidence.operatorAccount) -or
        -not $approval.workflowPrincipalId.Equals($evidence.workflow.identity.principalId) -or
        -not $approval.hostname.Equals($evidence.hostname)) { throw 'Evidence mismatch.' }
    if ($evidence.workflow.id -isnot [string] -or
        -not $approval.workflowResourceId.Equals($evidence.workflow.id, [StringComparison]::OrdinalIgnoreCase)) {
        throw 'Workflow mismatch.'
    }
    Assert-AzdPimExtensionApplication -AdoptionProjection -Application $evidence.application -ObjectId $approval.objectId `
        -ClientId $approval.clientId -IdentifierUri $identifierUri

    # Consume the exact authority once, before even staging the checkpoint.
    $null = Read-CheckedState
    if ($expiry -le [DateTimeOffset]::UtcNow) { throw 'Expired.' }
    $accepted = & $Recheck $approval
    if ($accepted -isnot [bool] -or -not $accepted) { throw 'Refused.' }
    $assertCurrent = {
        $null = Read-CheckedState
        if ($expiry -le [DateTimeOffset]::UtcNow) { throw 'Expired.' }
    }
    & $assertCurrent
    Save-AzdPimState -AdoptionBytes $checkpoint -AdoptionPath $path -CreateOnly:($expected -ceq 'absent') -AssertCurrent $assertCurrent
    $expected = $intended
    $null = Read-CheckedState
    [ordered]@{
        applicationObjectId = $approval.objectId
        applicationClientId = $approval.clientId
        ownershipSource = 'explicitAdoption'
        stateSha256 = $expected
    }
} catch {
    throw 'Application ownership could not be confirmed.'
}
