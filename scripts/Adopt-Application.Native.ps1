#Requires -Version 7.6
# In-process contract only. The host owns outer exclusion, verified
# readers and one-shot decision. No environment import, login or lifecycle hook.
using namespace System.Text.Json
using namespace System.Text.Json.Nodes
using namespace System.IO

param(
    [Parameter(Mandatory)] [System.Collections.IDictionary] $Decision,
    [Parameter(Mandatory)] [scriptblock] $ReadEvidence,
    [Parameter(Mandatory)] [scriptblock] $Recheck,
    [object] $LegacyMigration
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$WarningPreference = $InformationPreference = $ProgressPreference = 'SilentlyContinue'

$migration = $PSBoundParameters.ContainsKey('LegacyMigration')
$revisionFields = 'sourceRevision','inputRevision','selectionRevision','deploymentSha256','providerRevision'
$legacyFields = @('resourceGroup','reviewedRevision') + $revisionFields

function Get-ApprovalSnapshot {
    $fields = @(
        'projectRoot', 'tenantId', 'subscriptionId', 'operatorAccount', 'workflowResourceId', 'hostname',
        'workflowPrincipalId', 'objectId', 'clientId', 'environment', 'expiresAt', 'approved', 'expectedStateSha256'
    )
    if ($migration) { $fields += $legacyFields }
    $copy = [Collections.Generic.Dictionary[string,object]]::new()
    if ($Decision.psbase.Count -ne $fields.Count) { throw 'Unexpected fields.' }
    foreach ($key in $Decision.psbase.Keys) {
        if ($key -isnot [string] -or $key -cnotin $fields) { throw 'Unknown field.' }
        $value = $Decision[$key]
        if ($key -ceq 'approved') {
            if ($value -isnot [bool]) { throw 'Approval required.' }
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
    if ($migration) {
        # Only the native absent-state transaction uses atomic no-replace.
        # A matching file digest cannot establish migration provenance.
        if (-not $copy.expectedStateSha256.Equals('absent') -or
            -not $copy.resourceGroup.Equals($canonical.workflowResourceId.Split('/')[4]) -or
            $copy.reviewedRevision -cnotmatch '\A(?!0{40}\z)[0-9a-f]{40}\z') { throw 'Invalid review.' }
        foreach ($key in $revisionFields) {
            if ($copy[$key] -cnotmatch '\A(?!0{64}\z)[0-9a-f]{64}\z') { throw 'Invalid binding.' }
        }
    }
    return [Collections.ObjectModel.ReadOnlyDictionary[string,object]]::new($copy)
}

function Assert-ExactMap($Map, [string[]] $Keys) {
    if ($Map -isnot [Collections.IDictionary] -or $Map.psbase.Count -ne $Keys.Count) { throw 'Invalid projection.' }
    foreach ($key in $Map.psbase.Keys) {
        if ($key -isnot [string] -or [Array]::IndexOf($Keys, $key) -lt 0) { throw 'Unexpected projection.' }
    }
}

function Assert-LegacyEvidence {
    $bound = $legacyFields + @('environment','expectedStateSha256')
    Assert-ExactMap $evidence ($bound + @('tenantId','subscriptionId','operatorAccount','hostname','workflow','application','legacy'))
    foreach ($key in $bound) {
        if ($evidence[$key] -isnot [string] -or -not $approval[$key].Equals($evidence[$key])) { throw 'Changed evidence.' }
    }
    Assert-ExactMap $evidence.legacy @('AZD_PIM_REVOCATION_APPLICATION_OBJECT_ID','AZD_PIM_REVOCATION_APPLICATION_CLIENT_ID')
    $objectId = $evidence.legacy.AZD_PIM_REVOCATION_APPLICATION_OBJECT_ID
    $clientId = $evidence.legacy.AZD_PIM_REVOCATION_APPLICATION_CLIENT_ID
    if ($objectId -isnot [string] -or -not $approval.objectId.Equals($objectId) -or
        $clientId -isnot [string] -or -not $approval.clientId.Equals($clientId)) { throw 'Changed legacy IDs.' }
    Assert-ExactMap $evidence.workflow @('id','identity')
    Assert-ExactMap $evidence.workflow.identity @('principalId')
    Assert-ExactMap $evidence.application @('id','appId','signInAudience','identifierUris','api')
    Assert-ExactMap $evidence.application.api @('requestedAccessTokenVersion')
}

function Get-OwnershipState {
    $bytes = $transaction.Read()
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
    # JsonObject is case-sensitive. The ordinary PowerShell reader is not.
    # Input validation has already rejected ambiguous pairs of property names.
    foreach ($key in @($state.get_Keys())) {
        if ($key -ieq 'updatedAt' -and $key -cne 'updatedAt') { $null = $state.Remove($key) }
    }
    $state['updatedAt'] = [JsonValue]::Create($now)
    $parent['application'] = [JsonNode]::Parse((@{
        objectId = $approval.objectId
        clientId = $approval.clientId
        identifierUri = $identifierUri
        configurationState = 'configured'
        ownershipSource = $ownershipSource
        recordedAt = $now
    } | ConvertTo-Json -Compress))
    return ,$state
}

$transaction = $null
try {
    if ($migration -and ($LegacyMigration -isnot [string] -or -not $LegacyMigration.Equals('Commit'))) {
        throw 'Invalid migration action.'
    }
    $ownershipSource = if ($migration) { 'legacyEnvironmentValidated' } else { 'explicitAdoption' }
    Import-Module (Join-Path $PSScriptRoot 'AzdPim.Common.psm1') -Force -Scope Local
    Import-Module (Join-Path $PSScriptRoot 'AzdPim.Optional.psm1') -Force -Scope Local
    $approval = Get-ApprovalSnapshot
    if (-not $approval.approved) { return [ordered]@{ outcome = 'declined' } }
    $expiry = [DateTimeOffset]::Parse($approval.expiresAt, [cultureinfo]::InvariantCulture)
    if ($expiry -le [DateTimeOffset]::UtcNow) { throw 'Expired.' }
    $transaction = Open-AzdPimCheckpoint -Approval $approval
    $identifierUri = "api://$($approval.hostname)/$($approval.clientId)"
    $state = Get-OwnershipState
    $checkpoint = [Text.Encoding]::UTF8.GetBytes($state.ToJsonString())
    # Match the GUI's normal snapshot limit on the exact serialized UTF-8 bytes.
    # Escaping can expand a readable input. Refuse before either callback or
    # any staging. Ordinary standalone Save-AzdPimState has no GUI contract.
    $maximumAdoptionBytes = 1048576
    if ($checkpoint.Length -gt $maximumAdoptionBytes) { throw 'Adoption checkpoint exceeds the GUI read limit.' }
    $intended = [Convert]::ToHexStringLower([Security.Cryptography.SHA256]::HashData($checkpoint))

    $evidence = & $ReadEvidence $approval
    if ($migration) { Assert-LegacyEvidence }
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
    $null = $transaction.Read()
    if ($expiry -le [DateTimeOffset]::UtcNow) { throw 'Expired.' }
    $accepted = & $Recheck $approval
    if ($accepted -isnot [bool]) { throw 'Invalid decision.' }
    if (-not $accepted) { return [ordered]@{ outcome = 'declined' } }
    if ($expiry -le [DateTimeOffset]::UtcNow) { throw 'Expired.' }
    Save-AzdPimState -Transaction $transaction -AdoptionBytes $checkpoint -Intended $intended -ExpiresAt $expiry
    return [ordered]@{
        outcome = 'ownershipRecorded'
        receipt = [ordered]@{
            applicationObjectId = $approval.objectId
            applicationClientId = $approval.clientId
            ownershipSource = $ownershipSource
            stateSha256 = $intended
        }
    }
} catch {
    if ($null -ne $transaction -and $transaction.ReplacementAttempted) {
        $null = $transaction.Reconcile()
        return [ordered]@{ outcome = 'commitUncertain' }
    }
    return [ordered]@{ outcome = 'failedBeforeCommit' }
} finally {
    if ($null -ne $transaction) { $transaction.Dispose() }
}
