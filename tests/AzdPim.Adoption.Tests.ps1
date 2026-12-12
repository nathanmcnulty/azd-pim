#Requires -Version 7.6
BeforeAll {
    $scripts = Join-Path $TestDrive 'scripts'
    New-Item -ItemType Directory $scripts | Out-Null
    foreach ($file in 'Adopt-Application.Native.ps1','AzdPim.Common.psm1','AzdPim.Optional.psm1') {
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
        $request.expectedStateSha256 = Get-StateHash
    }
    function Assert-Refused {
        $before = Get-StateHash
        { & $entry -Decision $request -ReadEvidence $reader -Recheck $confirm } |
            Should -Throw 'Application ownership could not be confirmed.'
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

Describe 'Bounded explicit application adoption' {
    BeforeEach {
        $environment = 'fixture-' + [guid]::NewGuid().ToString('N')
        $folder = Join-Path $TestDrive ".azure/$environment"
        New-Item -ItemType Directory $folder -Force | Out-Null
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
    It 'persists just explicit application ownership and verifies the exact receipt (existing = <_>)' -ForEach $false,$true {
        if ($_) { Set-ExistingState }
        $result = & $entry -Decision $request -ReadEvidence $reader -Recheck $confirm
        $calls.read | Should -Be 1
        $calls.confirm | Should -Be 1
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
        try { Assert-Refused } finally { $env:AZD_PIM_STATE_PATH = $null }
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
        Assert-Refused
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
        Test-Path "$TestDrive/.azure/missing" | Should -BeFalse
    }

    It 'rejects changes to the expected bytes during the read before requesting a decision' {
        Set-ExistingState
        $reader = { Set-Content $filePath 'other writer'; $fixture }
        { & $entry $request $reader $confirm } | Should -Throw
        $calls.confirm | Should -Be 0
        Get-Content $filePath | Should -BeExactly 'other writer'
    }

    It 'withholds a receipt when the committed bytes differ from the intended record' {
        $common = Join-Path $scripts 'AzdPim.Common.psm1'
        $source = [IO.File]::ReadAllText($common)
        try {
            # Simulate a corrupted checkpoint reaching the destination.
            $fault = $source.Replace('$stream.Write($AdoptionBytes)', '$stream.WriteByte(1)')
            [IO.File]::WriteAllText($common, $fault)
            $output = [Collections.Generic.List[object]]::new()
            { & $entry $request $reader $confirm | ForEach-Object { $output.Add($_) } } | Should -Throw
            $output.Count | Should -Be 0
            [IO.File]::ReadAllBytes($filePath).Length | Should -Be 1
        } finally { [IO.File]::WriteAllText($common, $source) }
    }

    It 'does not overwrite a checkpoint that appeared during recheck' {
        $confirm = { Set-Content $filePath 'other writer'; $true }
        { & $entry $request $reader $confirm } | Should -Throw
        Get-Content $filePath | Should -BeExactly 'other writer'
    }
}
