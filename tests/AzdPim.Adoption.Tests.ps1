#Requires -Version 7.6
BeforeAll {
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
    # Pester resolves mocks by module name across the entire process.
    Get-Module AzdPim.Common,AzdPim.Optional -All |
        Where-Object { $_.ModuleBase -eq $scripts } |
        Remove-Module -Force
}

if ($IsLinux) {
Describe 'Bounded explicit application adoption' {
    BeforeEach {
        $environment = 'fixture-' + [guid]::NewGuid().ToString('N')
        $project = Join-Path $TestDrive 'project'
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
    It 'applies the serialized adoption boundary at <_> bytes' -ForEach 1048576,1048577 {
        $size = $_
        # Measure the actual serializer with fixed-width timestamps and one
        # ASCII character. Each additional character contributes exactly one byte.
        Set-ExistingState
        $state = Get-Content -LiteralPath $filePath -Raw | ConvertFrom-Json -AsHashtable
        $state.contexts.padding = 'x'
        [IO.File]::WriteAllText($filePath, ($state | ConvertTo-Json -Depth 10 -Compress))
        $request.expectedStateSha256 = Get-StateHash
        (& $entry $request $reader $confirm).outcome | Should -BeExactly 'ownershipRecorded'
        $overhead = (Get-Item -LiteralPath $filePath).Length - 1
        $state.contexts.padding = 'x' * ($size - $overhead)
        [IO.File]::WriteAllText($filePath, ($state | ConvertTo-Json -Depth 10 -Compress))
        $request.expectedStateSha256 = Get-StateHash
        $calls = @{ read = 0; confirm = 0 }
        if ($size -eq 1MB) {
            $result = & $entry $request $reader $confirm
            $result.outcome | Should -BeExactly 'ownershipRecorded'
            $result.receipt.stateSha256 | Should -BeExactly (Get-StateHash)
            (Get-Item -LiteralPath $filePath).Length | Should -Be 1MB
        } else {
            Assert-Refused
            $calls.read | Should -Be 0
            $calls.confirm | Should -Be 0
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
