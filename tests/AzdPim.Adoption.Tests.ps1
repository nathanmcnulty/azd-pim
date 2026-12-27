#Requires -Version 7.6
BeforeAll {
    if ($IsLinux) {
        # The production ancestor checks reject shared writable paths such as /tmp.
        $privateFixtureRoot = Join-Path $PSScriptRoot ".checkpoint-fixture-$([guid]::NewGuid().ToString('N'))"
        [void][IO.Directory]::CreateDirectory($privateFixtureRoot, [IO.UnixFileMode] 0x1c0)
    }
    $scripts = Join-Path $TestDrive 'scripts'
    New-Item -ItemType Directory $scripts | Out-Null
    foreach ($file in 'Adopt-Application.Native.ps1','AzdPim.Common.psm1','AzdPim.Optional.psm1','AzdPim.Checkpoint.cs') {
        Copy-Item "$PSScriptRoot/../scripts/$file" $scripts
    }
    $entry = Join-Path $scripts 'Adopt-Application.Native.ps1'
    $originalPath = $env:AZD_PIM_STATE_PATH
    $env:AZD_PIM_STATE_PATH = $null
    $other = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa'
    function Get-StateHash {
        if (Test-Path -LiteralPath $filePath) { return (Get-FileHash -LiteralPath $filePath).Hash.ToLowerInvariant() }
        return 'absent'
    }
    function Set-ExistingState {
        $existing = @{
            schemaVersion = '1.1'; tenantId = $request.tenantId
            contexts = @{ privileged = @{ id = 'c1' } }; conditionalAccessPolicies = @{}
            appliedRoleRules = @{}; pendingRoleRules = @{}
            optionalResources = @{ sessionRevocation = @{ customExtensions = @{ preApproval = @{ id = 'kept' } } } }
        }
        $existing | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $filePath
        [IO.File]::SetUnixFileMode($filePath, 0x180)
        $request.expectedStateSha256 = Get-StateHash
    }
    function Assert-Refused([string] $Outcome = 'failedBeforeCommit') {
        $before = Get-StateHash
        $response = & $entry -Decision $request -ReadEvidence $reader -Recheck $confirm
        $response.Keys | Should -Be @('outcome')
        $response.outcome | Should -BeExactly $Outcome
        Get-StateHash | Should -BeExactly $before
        Get-ChildItem -LiteralPath $folder -Force -Filter '*.tmp' | Should -BeNullOrEmpty
    }
}
AfterAll {
    $env:AZD_PIM_STATE_PATH = $originalPath
    if ($IsLinux -and $privateFixtureRoot) {
        Remove-Item -LiteralPath $privateFixtureRoot -Recurse -Force -ErrorAction Stop
    }
    # Pester resolves mocks by module name across the entire process.
    Get-Module AzdPim.Common,AzdPim.Optional -All |
        Where-Object { $_.ModuleBase -eq $scripts } |
        Remove-Module -Force
}

if ($IsLinux) {
Describe 'Bounded explicit application adoption' {
    BeforeEach {
        $environment = 'fixture-' + [guid]::NewGuid().ToString('N')
        $project = Join-Path $privateFixtureRoot $environment
        $folder = Join-Path $project ".azure/$environment"
        New-Item -ItemType Directory $folder -Force | Out-Null
        [IO.File]::SetUnixFileMode("$project/.azure", 0x1c0)
        [IO.File]::SetUnixFileMode($folder, 0x1c0)
        $filePath = Join-Path $folder 'azd-pim-state.json'
        $request = [ordered]@{
            tenantId = '11111111-1111-4111-8111-111111111111'
            subscriptionId = '22222222-2222-4222-8222-222222222222'
            operatorAccount = 'operator@example.invalid'
            workflowResourceId = '/subscriptions/22222222-2222-4222-8222-222222222222/resourcegroups/rg/providers/microsoft.logic/workflows/pim-example'
            hostname = 'example.logic.azure.com'
            workflowPrincipalId = '33333333-3333-4333-8333-333333333333'
            objectId = '44444444-4444-4444-8444-444444444444'
            clientId = '55555555-5555-4555-8555-555555555555'
            environment = $environment
            projectRoot = $project
            expiresAt = [DateTime]::UtcNow.AddMinutes(2).ToString('o')
            approved = $true
            expectedStateSha256 = 'absent'
        }
        $fixture = @{
            tenantId = $request.tenantId; subscriptionId = $request.subscriptionId
            operatorAccount = $request.operatorAccount; hostname = $request.hostname
            workflow = @{ id = $request.workflowResourceId; identity = @{ principalId = $request.workflowPrincipalId } }
            application = @{
                id = $request.objectId; appId = $request.clientId; signInAudience = 'AzureADMyOrg'
                identifierUris = @("api://$($request.hostname)/$($request.clientId)")
                api = @{ requestedAccessTokenVersion = 2 }
            }
        }
        $calls = @{ read = 0; confirm = 0 }
        $reader = { param($snapshot) $calls.read++; $calls.snapshot = $snapshot; $fixture }
        $confirm = {
            param($snapshot)
            $calls.confirm++
            if (-not [object]::ReferenceEquals($calls.snapshot, $snapshot) -or -not $snapshot.IsReadOnly) { return $false }
            foreach ($key in $request.Keys) {
                if ($snapshot[$key] -cne $request[$key]) { return $false }
            }
            return $calls.confirm -eq 1
        }
    }

    Context 'Verified legacy application checkpoint' -Tag LegacyMigration {
        BeforeAll {
            # Tripwire deployment helpers even if a future resolver catches
            # the provider exception. Instrument only the disposable copy.
            $optional = Join-Path $scripts 'AzdPim.Optional.psm1'
            $originalOptional = [IO.File]::ReadAllText($optional)
            Add-Content -LiteralPath $optional -Value @'
function Invoke-AzdPimGraphRequest { $global:legacyProviderCalls++; throw 'Unexpected Graph request.' }
function Get-AzdPimGraphCollection { $global:legacyProviderCalls++; throw 'Unexpected lookup.' }
function Invoke-AzdPimAzRest { $global:legacyProviderCalls++; throw 'Unexpected ARM request.' }
function Set-AzdEnvironmentValue { $global:legacyProviderCalls++; throw 'Unexpected environment write.' }
'@
            function Invoke-LegacyCommit {
                & $entry -LegacyMigration Commit -Decision $request -ReadEvidence $reader -Recheck $confirm
            }

            function Assert-LegacyRefusal($Outcome = 'failedBeforeCommit') {
                $before = Get-StateHash
                $response = Invoke-LegacyCommit
                $response.Keys | Should -Be @('outcome')
                $response.outcome | Should -BeExactly $Outcome
                Get-StateHash | Should -BeExactly $before
            }
        }
        AfterAll {
            [IO.File]::WriteAllText($optional, $originalOptional)
            Remove-Variable -Scope Global -Name legacyProviderCalls -ErrorAction SilentlyContinue
        }
        BeforeEach {
            $global:legacyProviderCalls = 0
            $request.resourceGroup = 'rg'
            $request.reviewedRevision = '1' * 40
            $request.sourceRevision = '2' * 64
            $request.inputRevision = '3' * 64
            $request.selectionRevision = '4' * 64
            $request.deploymentSha256 = '5' * 64
            $request.providerRevision = '6' * 64
            foreach ($key in 'environment','resourceGroup','reviewedRevision','sourceRevision','inputRevision',
                'selectionRevision','deploymentSha256','providerRevision','expectedStateSha256') {
                $fixture[$key] = $request[$key]
            }
            $fixture.legacy = @{
                AZD_PIM_REVOCATION_APPLICATION_OBJECT_ID = $request.objectId
                AZD_PIM_REVOCATION_APPLICATION_CLIENT_ID = $request.clientId
            }
            $calls.approvals = 0
            $calls.gets = 0
            $calls.writes = 0
            $calls.fenced = $false
            $provider = {
                param($Method, $Path)
                if ($Method -cne 'GET') { $calls.writes++; throw 'No provider writes.' }
                $calls.gets++
                if ($Path -ceq $fixture.workflow.id) { return $fixture.workflow }
                if ($Path -ceq "/applications/$($request.objectId)") { return $fixture.application }
                throw 'Unexpected route.'
            }
            $reader = {
                param($snapshot)
                $calls.read++
                $calls.snapshot = $snapshot
                $projection = $fixture.Clone()
                $projection.workflow = & $provider GET $snapshot.workflowResourceId
                $projection.application = & $provider GET "/applications/$($snapshot.objectId)"
                $projection
            }
            $confirm = {
                param($snapshot)
                $calls.confirm++
                if ($calls.fenced -or -not $snapshot.IsReadOnly -or
                    -not [object]::ReferenceEquals($snapshot, $calls.snapshot)) { return $false }
                foreach ($key in $request.Keys) {
                    if (-not $snapshot[$key].Equals($request[$key])) { return $false }
                }
                if ($snapshot.approved) {
                    $calls.approvals++
                    $calls.fenced = $true
                }
                return $true
            }
        }
        AfterEach {
            $global:legacyProviderCalls | Should -Be 0
            $calls.writes | Should -Be 0
            Get-ChildItem -LiteralPath $folder -Force -Filter '*.tmp' | Should -BeNullOrEmpty
        }

        It 'migrates an eligible project after one host confirmation and one locked PIM save' {
            # Synthetic private loader for this known fixture only. No GUI review
            # inputs, environment import, sign-in or lifecycle resolver.
            $dotenv = Join-Path $folder '.env'
            @(
                "AZURE_ENV_NAME=$environment"
                "AZURE_TENANT_ID=$($request.tenantId)"
                "AZURE_SUBSCRIPTION_ID=$($request.subscriptionId)"
                "AZURE_RESOURCE_GROUP=$($request.resourceGroup)"
                "AZD_PIM_REVOCATION_LOGIC_APP_RESOURCE_ID=$($fixture.workflow.id)"
                "AZD_PIM_REVOCATION_LOGIC_APP_PRINCIPAL_ID=$($fixture.workflow.identity.principalId)"
                "AZD_PIM_REVOCATION_APPLICATION_OBJECT_ID=$($request.objectId)"
                "AZD_PIM_REVOCATION_APPLICATION_CLIENT_ID=$($request.clientId)"
            ) | Set-Content -LiteralPath $dotenv
            $envHash = (Get-FileHash $dotenv).Hash
            $request.inputRevision = $fixture.inputRevision = $envHash.ToLowerInvariant()
            $pair = Get-Content $dotenv | Where-Object { $_ -match '^AZD_PIM_REVOCATION_APPLICATION_(OBJECT|CLIENT)_ID=' }
            $fixture.legacy = ConvertFrom-StringData ($pair -join [Environment]::NewLine)
            $request.objectId = $fixture.legacy.AZD_PIM_REVOCATION_APPLICATION_OBJECT_ID
            $request.clientId = $fixture.legacy.AZD_PIM_REVOCATION_APPLICATION_CLIENT_ID
            # Exercise the worker's JSON-decoded map shape at the host boundary.
            $request = $request | ConvertTo-Json | ConvertFrom-Json -AsHashtable -DateKind String
            $readMap = $reader
            $reader = {
                param($snapshot)
                & $readMap $snapshot | ConvertTo-Json -Depth 8 | ConvertFrom-Json -AsHashtable -DateKind String
            }
            $common = Join-Path $scripts 'AzdPim.Common.psm1'
            $source = [IO.File]::ReadAllText($common)
            $global:legacySaves = 0
            $instrument = 'if (-not $global:legacyArmed) { throw "Unconfirmed save" }; $global:legacySaves++; '
            $guard = $confirm
            $confirm = {
                param($snapshot)
                & /usr/bin/flock -n $project /bin/true
                $calls.locked = $LASTEXITCODE
                $global:legacyArmed = & $guard $snapshot
                $global:legacyArmed
            }
            try {
                $stage = '$Transaction.Stage($AdoptionBytes, $Intended)'
                [IO.File]::WriteAllText($common, $source.Replace($stage, $instrument + $stage))
                $response = Invoke-LegacyCommit
                $response.outcome | Should -BeExactly 'ownershipRecorded'
                $global:legacySaves | Should -Be 1
            } finally {
                [IO.File]::WriteAllText($common, $source)
                Remove-Variable -Scope Global -Name legacySaves,legacyArmed -ErrorAction SilentlyContinue
            }
            $calls.read | Should -Be 1
            $calls.gets | Should -Be 2
            $calls.locked | Should -Be 1
            $calls.confirm | Should -Be 1
            $calls.approvals | Should -Be 1
            (Get-FileHash $dotenv).Hash | Should -BeExactly $envHash
            $response.Keys | Should -Be @('outcome','receipt')
            $response.receipt.Keys | Should -Be @('applicationObjectId','applicationClientId','ownershipSource','stateSha256')
            $response.receipt.applicationObjectId | Should -BeExactly $request.objectId
            $response.receipt.applicationClientId | Should -BeExactly $request.clientId
            $response.receipt.ownershipSource | Should -BeExactly 'legacyEnvironmentValidated'
            $response.receipt.stateSha256 | Should -BeExactly (Get-StateHash)
            $state = Get-Content $filePath -Raw | ConvertFrom-Json
            $state.tenantId | Should -BeExactly $request.tenantId
            $record = $state.optionalResources.sessionRevocation.application
            $record.objectId | Should -BeExactly $request.objectId
            $record.clientId | Should -BeExactly $request.clientId
            $record.identifierUri | Should -BeExactly $fixture.application.identifierUris[0]
            $record.ownershipSource | Should -BeExactly 'legacyEnvironmentValidated'
            $record.configurationState | Should -BeExactly 'configured'
            $record.recordedAt | Should -Be $state.updatedAt
            [int][IO.File]::GetUnixFileMode($filePath) | Should -Be 0x180
            Assert-LegacyRefusal
            $calls.read | Should -Be 1
        }

        It 'refuses changed or ambiguous evidence at commit (<_>)' -ForEach @(
            'object','client','sameName','wrongType','token','uri','audience','legacyObject','legacyClient',
            'missingObject','missingClient','newInstall','reviewOnly','noLegacyMap','extraSelector','principal','workflow','hostname','operatorAccount',
            'tenantId','subscriptionId','environment','resourceGroup','reviewedRevision','sourceRevision',
            'inputRevision','selectionRevision','deploymentSha256','providerRevision','missingProof','expectedStateSha256',
            'wrongCase','array','extra','wrongApi','psobject','duplicate','scalarUri','missingOutput'
        ) {
            switch ($_) {
                object { $fixture.application.id = $other }
                client { $fixture.application.appId = $other }
                sameName { $fixture.application = @{ id = $other; displayName = 'pim-example' } }
                wrongType { $fixture.application['@odata.type'] = '#microsoft.graph.servicePrincipal' }
                token { $fixture.application.api.requestedAccessTokenVersion = '2' }
                uri { $fixture.application.identifierUris += 'api://elsewhere' }
                audience { $fixture.application.signInAudience = 'AzureADMultipleOrgs' }
                legacyObject { $fixture.legacy.AZD_PIM_REVOCATION_APPLICATION_OBJECT_ID = $other }
                legacyClient { $fixture.legacy.AZD_PIM_REVOCATION_APPLICATION_CLIENT_ID = $other }
                missingObject { $fixture.legacy.Remove('AZD_PIM_REVOCATION_APPLICATION_OBJECT_ID') }
                missingClient { $fixture.legacy.Remove('AZD_PIM_REVOCATION_APPLICATION_CLIENT_ID') }
                newInstall { $fixture.legacy.Clear() }
                reviewOnly { $fixture.legacy = @{ reviewObjectId = $request.objectId; reviewClientId = $request.clientId } }
                noLegacyMap { $fixture.Remove('legacy') }
                extraSelector { $fixture.legacy.reviewOnly = $request.clientId }
                principal { $fixture.workflow.identity.principalId = $other }
                workflow { $fixture.workflow.id += '-other' }
                wrongCase { $fixture.legacy.Remove('AZD_PIM_REVOCATION_APPLICATION_OBJECT_ID'); $fixture.legacy.azd_pim_revocation_application_object_id = $request.objectId }
                array { $fixture.legacy.AZD_PIM_REVOCATION_APPLICATION_OBJECT_ID = @($request.objectId) }
                extra { $fixture.error = 'private data' }
                wrongApi { $fixture.application.api.extra = 1 }
                psobject { $fixture.workflow.identity = [pscustomobject]$fixture.workflow.identity }
                duplicate { $reader = { $calls.read++; $fixture; $fixture } }
                scalarUri { $fixture.application.identifierUris = $fixture.application.identifierUris[0] }
                missingOutput { $fixture.workflow.identity.Remove('principalId') }
                missingProof { $fixture.Remove('deploymentSha256') }
                default { $fixture[$_] = 'a' * 64 }
            }
            Assert-LegacyRefusal
            $calls.read | Should -Be 1
            $calls.confirm | Should -Be 0
            $calls.approvals | Should -Be 0
        }

        It 'blocks invalid decisions or existing state before provider reads (<_>)' -ForEach @(
            'decline','stringApproval','expired','missingProof','blankProof','group','override','extraField',
            'foreign','copied','owned','marker','coreOnly','empty','digest','stateLink','malformed'
        ) {
            $expected = 'failedBeforeCommit'
            try {
                switch ($_) {
                    decline { $request.approved = $false; $expected = 'declined' }
                    stringApproval { $request.approved = 'true' }
                    expired { $request.expiresAt = '2000-01-01T00:00:00Z' }
                    missingProof { $request.Remove('deploymentSha256') }
                    blankProof { $fixture.deploymentSha256 = $request.deploymentSha256 = '0' * 64 }
                    group { $request.resourceGroup = $fixture.resourceGroup = 'other' }
                    override { $env:AZD_PIM_STATE_PATH = $filePath }
                    extraField { $request.receipt = @{ ownershipSource = 'verifiedLegacyMigration' } }
                    digest { $request.expectedStateSha256 = $fixture.expectedStateSha256 = 'a' * 64 }
                    empty { [IO.File]::WriteAllBytes($filePath, @()) }
                    malformed { Set-Content $filePath 'invalid' }
                    stateLink {
                        Set-Content "$filePath.copy" 'copy'
                        New-Item -ItemType SymbolicLink -Path $filePath -Target "$filePath.copy" | Out-Null
                    }
                    default {
                        $case = $_
                        Set-ExistingState
                        $saved = Get-Content $filePath -Raw | ConvertFrom-Json -AsHashtable
                        switch ($case) {
                            foreign { $saved.tenantId = $other }
                            owned { $saved.optionalResources.sessionRevocation.application = @{ ownershipSource = 'explicitAdoption' } }
                            marker { $saved.optionalResources.sessionRevocation.application = @{ ownershipSource = 'legacyEnvironmentValidated' } }
                            coreOnly { $saved.Remove('optionalResources') }
                        }
                        $saved | ConvertTo-Json -Depth 10 | Set-Content $filePath
                        $request.expectedStateSha256 = 'absent'
                        if ($case -eq 'copied') { $request.expectedStateSha256 = $fixture.expectedStateSha256 = Get-StateHash }
                    }
                }
                Assert-LegacyRefusal $expected
                $calls.read | Should -Be 0
                $calls.confirm | Should -Be 0
            } finally { $env:AZD_PIM_STATE_PATH = $null }
        }

        It 'never routes a migration through implicit adoption or worker preview' {
            (& $entry $request $reader $confirm).outcome | Should -BeExactly 'failedBeforeCommit'
            foreach ($mode in 'Preview','commit','',$null,$true) {
                (& $entry $request $reader $confirm -LegacyMigration $mode).outcome | Should -BeExactly 'failedBeforeCommit'
            }
            $calls.read | Should -Be 0
            Get-StateHash | Should -BeExactly 'absent'
        }

        It 'requires one affirmative fresh host decision (<_>)' -ForEach 'cancel','restart','malformed','multiple','stale','error' {
            $expected = 'failedBeforeCommit'
            switch ($_) {
                cancel { $confirm = { $false }; $expected = 'declined' }
                restart { $calls.fenced = $true; $expected = 'declined' }
                malformed { $confirm = { 'true' } }
                multiple { $confirm = { $true; $true } }
                stale { $confirm = { param($snapshot) $snapshot.inputRevision.Equals('other') }; $expected = 'declined' }
                error { $confirm = { throw 'private detail' } }
            }
            Assert-LegacyRefusal $expected
            $calls.approvals | Should -Be 0
        }

        It 'never overwrites a checkpoint appearing during final approval' {
            $confirm = { Set-Content $filePath 'concurrent'; $true }
            (Invoke-LegacyCommit).outcome | Should -BeExactly 'failedBeforeCommit'
            Get-Content $filePath | Should -BeExactly 'concurrent'
        }

        It 'blocks stale standalone replacement and permits unrelated saves after migration' {
            $response = Invoke-LegacyCommit
            $response.outcome | Should -BeExactly 'ownershipRecorded'
            try {
                $env:AZD_PIM_STATE_PATH = $filePath
                $module = Import-Module "$scripts/AzdPim.Common.psm1" -PassThru -Force
                $stale = @{ schemaVersion = '1.1'; tenantId = $request.tenantId; contexts = @{} }
                { Save-AzdPimState -State $stale } | Should -Throw
                $changed = Get-AzdPimState
                $changed.optionalResources.sessionRevocation.application.clientId = $other
                { Save-AzdPimState -State $changed } | Should -Throw
                Get-StateHash | Should -BeExactly $response.receipt.stateSha256
                $current = Get-AzdPimState
                $current.contexts | Add-Member -NotePropertyName privileged -NotePropertyValue 'saved'
                Save-AzdPimState -State $current
                (Get-AzdPimState).contexts.privileged | Should -BeExactly 'saved'
            } finally {
                $env:AZD_PIM_STATE_PATH = $null
                Remove-Module -ModuleInfo $module -Force -ErrorAction SilentlyContinue
            }
        }

        It 'withholds the receipt and leaves recovery armed after corrupted readback' {
            $common = Join-Path $scripts 'AzdPim.Common.psm1'
            $source = [IO.File]::ReadAllText($common)
            $global:legacyCheckpoint = $filePath
            try {
                $fault = '[IO.File]::WriteAllText($global:legacyCheckpoint, "changed"); $Transaction.Confirm()'
                [IO.File]::WriteAllText($common, $source.Replace('$Transaction.Confirm()', $fault))
                $result = Invoke-LegacyCommit
                $result.Keys | Should -Be @('outcome')
                $result.outcome | Should -BeExactly 'commitUncertain'
                $calls.fenced | Should -BeTrue
                Get-Content $filePath | Should -BeExactly 'changed'
                $calls.approvals | Should -Be 1
            } finally {
                [IO.File]::WriteAllText($common, $source)
                Remove-Variable -Scope Global -Name legacyCheckpoint
            }
        }
    }

    It 'rejects UTF-8 expansion before evidence, approval or staging' {
        Set-ExistingState
        $state = Get-Content -LiteralPath $filePath -Raw | ConvertFrom-Json -AsHashtable
        $state.contexts.large = 'é' * 180000
        [IO.File]::WriteAllText($filePath, ($state | ConvertTo-Json -Depth 10 -Compress))
        (Get-Item -LiteralPath $filePath).Length | Should -BeLessThan 1MB
        $request.expectedStateSha256 = Get-StateHash
        Assert-Refused
        $calls.read | Should -Be 0
        $calls.confirm | Should -Be 0
    }

    Context 'Standalone writer compatibility' {
        BeforeEach {
            $previousName = $env:AZURE_ENV_NAME
            $env:AZURE_ENV_NAME = $environment
            $localScripts = Join-Path $project 'scripts'
            New-Item -ItemType Directory $localScripts -Force | Out-Null
            Copy-Item "$scripts/*" $localScripts -Force
            $commonModule = Import-Module "$localScripts/AzdPim.Common.psm1" -PassThru -Force
            Get-AzdPimStatePath | Should -BeExactly $filePath
        }
        AfterEach {
            $env:AZURE_ENV_NAME = $previousName
            $env:AZD_PIM_STATE_PATH = $null
            Remove-Module -ModuleInfo $commonModule -Force
        }

        It 'keeps the native adoption ceiling out of ordinary standalone state' {
            Set-ExistingState
            $state = Get-AzdPimState
            $state.contexts = @{ large = 'a' * 1MB }
            Save-AzdPimState -State $state
            (Get-Item -LiteralPath $filePath).Length | Should -BeGreaterThan 1MB
            (Get-AzdPimState).contexts.large.Length | Should -Be 1MB
        }

        It 'blocks ordinary Save while the native root lock is held' {
            $result = & $entry $request $reader $confirm
            $result.outcome | Should -BeExactly 'ownershipRecorded'
            $request.expectedStateSha256 = $result.receipt.stateSha256
            $state = Get-AzdPimState
            $state.contexts = @{ changed = $true }
            $lock = [AzdPim.Checkpoint]::new($project, $environment, $request.expectedStateSha256)
            try {
                $null = $lock.Read()
                { Save-AzdPimState -State $state } | Should -Throw
                Get-StateHash | Should -BeExactly $request.expectedStateSha256
                [int][IO.File]::GetUnixFileMode($filePath) | Should -Be 0x180
                $null = $lock.Read()
            } finally { $lock.Dispose() }
        }

        It 'keeps an adopted checkpoint private and readable after ordinary Save' {
            $result = & $entry $request $reader $confirm
            $result.outcome | Should -BeExactly 'ownershipRecorded'
            $state = Get-AzdPimState
            $state.contexts = @{ changed = $true }
            Save-AzdPimState -State $state
            [Convert]::ToString([int][IO.File]::GetUnixFileMode($filePath), 8) | Should -BeExactly '600'
            (Get-AzdPimState).contexts.changed | Should -BeTrue
            $request.expectedStateSha256 = Get-StateHash
            $lock = [AzdPim.Checkpoint]::new($project, $environment, $request.expectedStateSha256)
            try { $null = $lock.Read() } finally { $lock.Dispose() }
        }

        It 'excludes standalone <_> writers before adoption, even without an ownership marker' -ForEach 'absent','existing','override','alias' {
            $scenario = $_
            if ($scenario -ne 'absent') { Set-ExistingState }
            $lock = Open-AzdPimCheckpoint $request
            try {
                if ($scenario -eq 'override') { $env:AZD_PIM_STATE_PATH = $filePath }
                if ($scenario -eq 'alias') {
                    $aliasPath = Join-Path $project "alias-$environment"
                    $null = [IO.Directory]::CreateSymbolicLink($aliasPath, $folder)
                    $env:AZD_PIM_STATE_PATH = Join-Path $aliasPath 'azd-pim-state.json'
                }
                { Save-AzdPimState -State @{ tenantId = $request.tenantId } } | Should -Throw
                Get-StateHash | Should -BeExactly $request.expectedStateSha256
            } finally { $lock.Dispose() }
        }

        It 'rejects a competing ordinary process and permits it after the native lock is released' {
            $result = & $entry $request $reader $confirm
            $result.outcome | Should -BeExactly 'ownershipRecorded'
            $command = @'
$ErrorActionPreference = 'Stop'
Import-Module ./scripts/AzdPim.Common.psm1 -Force
$state = Get-AzdPimState
$state.contexts = @{ competing = $true }
try { Save-AzdPimState -State $state } catch { exit 23 }
exit 0
'@
            $start = [Diagnostics.ProcessStartInfo]::new([Environment]::ProcessPath)
            $start.WorkingDirectory = $project
            $start.Arguments = '-NoProfile -NonInteractive -EncodedCommand ' +
                [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($command))
            $lock = [AzdPim.Checkpoint]::new($project, $environment, $result.receipt.stateSha256)
            try {
                $child = [Diagnostics.Process]::Start($start)
                $child.WaitForExit(20000) | Should -BeTrue
                $child.ExitCode | Should -Be 23
                Get-StateHash | Should -BeExactly $result.receipt.stateSha256
            } finally {
                $lock.Dispose()
                $child.Dispose()
            }
            $child = [Diagnostics.Process]::Start($start)
            try {
                $child.WaitForExit(20000) | Should -BeTrue
                $child.ExitCode | Should -Be 0
            } finally { $child.Dispose() }
            (Get-AzdPimState).contexts.competing | Should -BeTrue
            [int][IO.File]::GetUnixFileMode($filePath) | Should -Be 0x180
        }

        It 'creates private first-save directories for an ordinary environment' {
            $env:AZURE_ENV_NAME = "first-$environment"
            Save-AzdPimState -State @{ tenantId = $request.tenantId; contexts = @{} }
            (Get-AzdPimState).tenantId | Should -BeExactly $request.tenantId
            [int][IO.File]::GetUnixFileMode((Get-AzdPimStatePath)) | Should -Be 0x180
            [int][IO.File]::GetUnixFileMode((Split-Path -Parent (Get-AzdPimStatePath))) | Should -Be 0x1c0
        }

        It 'upgrades a legacy readable checkpoint to a private replacement before native adoption' {
            Set-ExistingState
            [IO.File]::SetUnixFileMode($filePath, 0x1a0)
            Save-AzdPimState -State (Get-AzdPimState)
            [int][IO.File]::GetUnixFileMode($filePath) | Should -Be 0x180
            $request.expectedStateSha256 = Get-StateHash
            (& $entry $request $reader $confirm).outcome | Should -BeExactly 'ownershipRecorded'
        }

        It 'refuses an unsafe or stale standalone save (<_>) without fallback' -ForEach 'directory','file','stale','owner','redirect' {
            $scenario = $_
            $result = & $entry $request $reader $confirm
            $result.outcome | Should -BeExactly 'ownershipRecorded'
            $state = Get-AzdPimState
            switch ($scenario) {
                directory { [IO.File]::SetUnixFileMode($folder, 0x1e8) }
                file { [IO.File]::SetUnixFileMode($filePath, 0x1a0) }
                stale { $state = @{ tenantId = $request.tenantId } }
                owner { $state.optionalResources.sessionRevocation.application.clientId = $other }
                redirect { $env:AZD_PIM_STATE_PATH = "$project/.azure/unapproved/azd-pim-state.json" }
            }
            { Save-AzdPimState -State $state } | Should -Throw
            Get-StateHash | Should -BeExactly $result.receipt.stateSha256
            Test-Path "$project/.azure/unapproved" | Should -BeFalse
            Get-ChildItem -LiteralPath $folder -Force -Filter '*.tmp' | Should -BeNullOrEmpty
        }

        It 'rejects already ambiguous timestamps before reading evidence' {
            Set-ExistingState
            $original = Get-Content $filePath -Raw
            $ambiguous = '{"UpdatedAt":"one","updatedAt":"two",' + $original.Substring(1)
            Set-Content -LiteralPath $filePath -Value $ambiguous
            $request.expectedStateSha256 = Get-StateHash
            Assert-Refused
            $calls.read | Should -Be 0
        }

        It 'rejects an unreadable final serialization before writing any stage' {
            $lock = Open-AzdPimCheckpoint $request
            try {
                $invalid = [Text.Encoding]::UTF8.GetBytes('{"Name":1,"name":2}')
                $digest = [Convert]::ToHexStringLower([Security.Cryptography.SHA256]::HashData($invalid))
                {
                    Save-AzdPimState -Transaction $lock -AdoptionBytes $invalid -Intended $digest -ExpiresAt ([DateTimeOffset]::MaxValue)
                } | Should -Throw
                Get-ChildItem $folder -Force | Should -BeNullOrEmpty
                $lock.ReplacementAttempted | Should -BeFalse
            } finally { $lock.Dispose() }
        }

        It 'can read the confirmed checkpoint after adopting a state with UpdatedAt' {
            Set-ExistingState
            $source = Get-AzdPimState
            $source | Add-Member NoteProperty UpdatedAt '2022-03-01T00:00:00Z'
            $source | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $filePath
            $request.expectedStateSha256 = Get-StateHash
            (Get-AzdPimState).UpdatedAt | Should -Not -BeNullOrEmpty
            $result = & $entry $request $reader $confirm
            $result.outcome | Should -BeExactly 'ownershipRecorded'
            $result.receipt.stateSha256 | Should -BeExactly (Get-StateHash)
            $saved = Get-AzdPimState
            $saved.optionalResources.sessionRevocation.application.ownershipSource | Should -BeExactly 'explicitAdoption'
            @($saved.PSObject.Properties.Name -eq 'updatedAt') | Should -BeExactly @('updatedAt')
            $saved.updatedAt | Should -Be $saved.optionalResources.sessionRevocation.application.recordedAt
        }
    }

    It 'persists just explicit application ownership and verifies the exact receipt (existing = <_>)' -ForEach $false,$true {
        if ($_) { Set-ExistingState }
        $result = & $entry -Decision $request -ReadEvidence $reader -Recheck $confirm
        $calls.read | Should -Be 1
        $calls.confirm | Should -Be 1
        $result.outcome | Should -BeExactly 'ownershipRecorded'
        $result = $result.receipt
        [int][IO.File]::GetUnixFileMode($filePath) | Should -Be 0x180
        $result.Keys | Should -Be @('applicationObjectId','applicationClientId','ownershipSource','stateSha256')
        $result.stateSha256 | Should -BeExactly (Get-StateHash)
        $result.applicationObjectId | Should -BeExactly $request.objectId
        $result.applicationClientId | Should -BeExactly $request.clientId
        $result.ownershipSource | Should -BeExactly 'explicitAdoption'
        $saved = Get-Content -LiteralPath $filePath -Raw | ConvertFrom-Json
        $record = $saved.optionalResources.sessionRevocation.application
        $record.ownershipSource | Should -BeExactly 'explicitAdoption'
        $record.identifierUri | Should -BeExactly $fixture.application.identifierUris[0]
        $record.configurationState | Should -BeExactly 'configured'
        $record.objectId | Should -BeExactly $request.objectId
        $record.clientId | Should -BeExactly $request.clientId
        if ($_) {
            $saved.contexts.privileged.id | Should -Be 'c1'
            $saved.optionalResources.sessionRevocation.customExtensions.preApproval.id | Should -Be 'kept'
        }
        @(Get-ChildItem $folder -Force).Count | Should -Be 1
        $request.expectedStateSha256 = Get-StateHash
        Assert-Refused
        $calls.confirm | Should -Be 1
    }

    It 'rejects malformed or stale authority <_> before reading' -ForEach @(
        'expired','refused','string','missing','unknown','account','path','host','subscription','override','digest','uuid'
    ) {
        switch ($_) {
            expired { $request.expiresAt = '2000-01-01T00:00:00Z' }
            refused { $request.approved = $false }
            string { $request.approved = 'false' }
            missing { $request.Remove('operatorAccount') }
            unknown { $request.extra = 'unexpected' }
            account { $request.operatorAccount = 'Operator@example.invalid' }
            path { $request.environment = '../escape' }
            host { $request.hostname = 'example.invalid:443' }
            subscription { $request.subscriptionId = $other }
            override { $env:AZD_PIM_STATE_PATH = "$folder/elsewhere" }
            digest { $request.expectedStateSha256 = 'A' * 64 }
            uuid { $request.clientId = $other.ToUpperInvariant() }
        }
        try {
            if ($request.approved -is [bool] -and -not $request.approved) { Assert-Refused 'declined' } else { Assert-Refused }
        } finally { $env:AZD_PIM_STATE_PATH = $null }
        $calls.read | Should -Be 0
        $calls.confirm | Should -Be 0
    }

    It 'rejects foreign <_> evidence without a checkpoint' -ForEach @(
        'tenantId','subscriptionId','operatorAccount','hostname','workflow','principal','object','client','audience','uri','extra-uri','version','string-version'
    ) {
        switch ($_) {
            workflow { $fixture.workflow.id += '-other' }
            principal { $fixture.workflow.identity.principalId = $other }
            object { $fixture.application.id = $other }
            client { $fixture.application.appId = $other }
            audience { $fixture.application.signInAudience = 'AzureADMultipleOrgs' }
            uri { $fixture.application.identifierUris = @('api://other.invalid/example') }
            extra-uri { $fixture.application.identifierUris += '' }
            version { $fixture.application.api.requestedAccessTokenVersion = 1 }
            string-version { $fixture.application.api.requestedAccessTokenVersion = '2' }
            default { $fixture[$_] = $other }
        }
        Assert-Refused
        $calls.read | Should -Be 1
        $calls.confirm | Should -Be 0
    }

    It 'refuses a <_> state without replacing any bytes' -ForEach 'foreign','legacy','stale','unexpected','malformed' {
        $scenario = $_
        Set-ExistingState
        $saved = Get-Content $filePath -Raw | ConvertFrom-Json -AsHashtable
        switch ($_) {
            foreign { $saved.tenantId = $other }
            legacy { $saved.optionalResources.sessionRevocation.application = @{ ownershipSource = 'legacyEnvironmentValidated' } }
            malformed { $saved.optionalResources = 'wrong' }
        }
        $saved | ConvertTo-Json -Depth 10 | Set-Content $filePath
        $request.expectedStateSha256 = Get-StateHash
        if ($scenario -eq 'stale') { Add-Content $filePath ' ' }
        if ($scenario -eq 'unexpected') { $request.expectedStateSha256 = 'absent' }
        Assert-Refused
        $calls.read | Should -Be 0
    }

    It 'requires a single explicit boolean at recheck (<_>)' -ForEach 'refused','thrown','text','multiple','empty' {
        $response = $_
        $confirm = {
            $calls.confirm++
            switch ($response) {
                refused { $false }
                thrown { throw 'private error' }
                text { 'true' }
                multiple { $true; $true }
            }
        }
        if ($response -eq 'refused') { Assert-Refused 'declined' } else { Assert-Refused }
        $calls.confirm | Should -Be 1
    }

    It 'rejects approval that expires inside the one-shot recheck' {
        $request.expiresAt = [DateTime]::UtcNow.AddSeconds(1).ToString('o')
        $confirm = { $calls.confirm++; Start-Sleep -Milliseconds 1100; $true }
        Assert-Refused
        $calls.confirm | Should -Be 1
    }

    It 'never creates an environment directory' {
        $request.environment = 'missing'
        Assert-Refused
        Test-Path "$project/.azure/missing" | Should -BeFalse
    }

    It 'rejects changes to the expected bytes during the read before requesting a decision' {
        Set-ExistingState
        $reader = { Set-Content $filePath 'other writer'; $fixture }
        (& $entry $request $reader $confirm).outcome | Should -BeExactly 'failedBeforeCommit'
        $calls.confirm | Should -Be 0
        Get-Content $filePath | Should -BeExactly 'other writer'
    }

    It 'rejects <_> before consulting evidence' -ForEach 'alias','unsafe-parent','unsafe-folder','public-file','linked-state' {
        switch ($_) {
            alias { $request.projectRoot += '/.' }
            unsafe-parent { [IO.File]::SetUnixFileMode("$project/.azure", 0x1ff) }
            unsafe-folder { [IO.File]::SetUnixFileMode($folder, 0x1ff) }
            public-file { Set-ExistingState; [IO.File]::SetUnixFileMode($filePath, 0x1a4) }
            linked-state {
                Set-ExistingState
                Move-Item $filePath "$folder/foreign"
                [IO.File]::CreateSymbolicLink($filePath, "$folder/foreign") | Out-Null
            }
        }
        Assert-Refused
        $calls.read | Should -Be 0
    }

    It 'rejects another process holding the project lock without consuming confirmation' {
        $ready = "$TestDrive/locked"
        $start = [Diagnostics.ProcessStartInfo]::new('/usr/bin/flock')
        foreach ($arg in @('-n', $project, '/bin/sh', '-c', 'touch "$1"; read line', 'lock', $ready)) {
            $start.ArgumentList.Add($arg)
        }
        $start.RedirectStandardInput = $true
        $child = [Diagnostics.Process]::Start($start)
        try {
            for ($i = 0; $i -lt 100 -and -not (Test-Path $ready); $i++) { Start-Sleep -Milliseconds 20 }
            Test-Path $ready | Should -BeTrue
            Assert-Refused
            $calls.confirm | Should -Be 0
        } finally {
            $child.StandardInput.Close()
            $null = $child.WaitForExit(3000)
            $child.Dispose()
        }
    }

    It 'holds the root lock through <_> and detects corruption without replay' -ForEach 'staging','replacement' {
        $common = Join-Path $scripts 'AzdPim.Common.psm1'
        $source = [IO.File]::ReadAllText($common)
        $confirm = {
            $calls.confirm++
            & /usr/bin/flock -n $project /bin/true
            $calls.atConfirmation = $LASTEXITCODE
            $true
        }
        $fault = @'
        & /usr/bin/flock -n $global:fixtureProject /bin/true
        $global:lockResult = $LASTEXITCODE
        $target = (Get-ChildItem -Force -LiteralPath $global:fixtureFolder -File | Select-Object -First 1).FullName
        $global:observedMode = [int][IO.File]::GetUnixFileMode($target)
        [IO.File]::WriteAllBytes($target, [byte[]]@(1))
'@
        $global:fixtureProject = $project
        $global:fixtureFolder = $folder
        $step = if ($_ -eq 'staging') { '$Transaction.Replace($ExpiresAt)' } else { '$Transaction.Confirm()' }
        try {
            [IO.File]::WriteAllText($common, $source.Replace($step, $fault + [Environment]::NewLine + $step))
            $response = & $entry $request $reader $confirm
            $response.Keys | Should -Be @('outcome')
            if ($_ -eq 'staging') {
                $response.outcome | Should -BeExactly 'failedBeforeCommit'
                Get-ChildItem -Force $folder | Should -BeNullOrEmpty
            } else {
                $response.outcome | Should -BeExactly 'commitUncertain'
                [IO.File]::ReadAllBytes($filePath).Length | Should -Be 1
            }
            $calls.confirm | Should -Be 1
            $calls.atConfirmation | Should -Be 1
            $global:lockResult | Should -Be 1
            $global:observedMode | Should -Be 0x180
            & /usr/bin/flock -n $project /bin/true
            $LASTEXITCODE | Should -Be 0
        } finally {
            [IO.File]::WriteAllText($common, $source)
            Remove-Variable -Scope Global -Name fixtureProject,fixtureFolder,lockResult,observedMode -ErrorAction SilentlyContinue
        }
    }

    It 'does not overwrite a checkpoint that appeared during recheck' {
        $confirm = { Set-Content $filePath 'other writer'; $true }
        (& $entry $request $reader $confirm).outcome | Should -BeExactly 'failedBeforeCommit'
        Get-Content $filePath | Should -BeExactly 'other writer'
    }
}

}

if ($IsWindows) {
    Describe 'Unqualified Windows private ACL and locking support' {
        It 'refuses even an existing user-controlled environment before invoking either callback' {
            $project = Join-Path $TestDrive 'windows-project'
            $folder = Join-Path $project '.azure/fixture'
            New-Item -ItemType Directory $folder -Force | Out-Null
            $before = (Get-Acl -LiteralPath $folder).Sddl
            $decision = @{
                projectRoot = $project
                environment = 'fixture'
                tenantId = '11111111-1111-4111-8111-111111111111'
                subscriptionId = '22222222-2222-4222-8222-222222222222'
                operatorAccount = 'operator@example.invalid'
                workflowResourceId = '/subscriptions/22222222-2222-4222-8222-222222222222/resourcegroups/rg/providers/microsoft.logic/workflows/pim-example'
                hostname = 'example.logic.azure.com'
                workflowPrincipalId = '33333333-3333-4333-8333-333333333333'
                objectId = '44444444-4444-4444-8444-444444444444'
                clientId = '55555555-5555-4555-8555-555555555555'
                expiresAt = [DateTime]::UtcNow.AddMinutes(2).ToString('o')
                approved = $true
                expectedStateSha256 = 'absent'
            }
            $calls = @{ count = 0 }
            $callback = { $calls.count++; throw 'Unexpected callback.' }
            $response = & $entry -Decision $decision -ReadEvidence $callback -Recheck $callback
            $response.Keys | Should -Be @('outcome')
            $response.outcome | Should -BeExactly 'failedBeforeCommit'
            $calls.count | Should -Be 0
            Get-ChildItem -LiteralPath $folder -Force | Should -BeNullOrEmpty
            (Get-Acl -LiteralPath $folder).Sddl | Should -BeExactly $before
            Import-Module "$scripts/AzdPim.Common.psm1" -Force
            { Open-AzdPimCheckpoint -Approval $decision } | Should -Throw '*Unsupported or untrusted*'
        }
    }
}
