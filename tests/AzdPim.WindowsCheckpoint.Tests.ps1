#Requires -Version 7.6
BeforeAll {
    $candidate = Join-Path $PSScriptRoot 'windows-checkpoint'
    $source = [IO.File]::ReadAllText("$candidate/AzdPim.WindowsCheckpoint.cs")
    Add-Type -TypeDefinition $source -CompilerOptions '/define:AZDPIM_WINDOWS_OFFLINE' -ErrorAction Stop
}

Describe 'Windows checkpoint candidate source and ABI (no native calls)' {
    It 'matches the pinned transaction method signatures and x64 layouts' {
        $type = [AzdPim.WindowsCheckpoint]
        $type.GetConstructor([type[]]@([string],[string],[string])) | Should -Not -BeNullOrEmpty
        $type.GetMethod('OpenStandalone', [type[]]@([string],[string],[bool])).ReturnType | Should -Be $type
        $type.GetProperty('ReplacementAttempted').PropertyType | Should -Be ([bool])
        $type.GetMethod('Read', [type[]]@()).ReturnType | Should -Be ([byte[]])
        $type.GetMethod('Stage', [type[]]@([byte[]],[string])).ReturnType | Should -Be ([void])
        $type.GetMethod('Replace', [type[]]@([DateTimeOffset])).ReturnType | Should -Be ([void])
        $type.GetMethod('Confirm', [type[]]@()).ReturnType | Should -Be ([void])
        $type.GetMethod('Reconcile', [type[]]@()).ReturnType | Should -Be ([bool])
        $type.GetMethod('Dispose', [type[]]@()).ReturnType | Should -Be ([void])
        [AzdPim.WindowsCheckpoint]::CheckLayouts()
    }

    It 'rejects ambiguous root or environment syntax <_>' -ForEach @(
        'C:\','c:\pim','C:\pim\','C:/pim','\\host\share\pim','\\?\C:\pim',
        'C:\pim:stream','C:\pim.','C:\one\..\pim','C:\NUL.txt','C:\NUL .txt','C:\pim ','C:\PROJEC~1'
    ) {
        $bad = $_
        { [AzdPim.WindowsCheckpoint]::CheckNames($bad, 'dev') } | Should -Throw '*Invalid Windows*'
    }

    It 'accepts syntactically canonical names without granting filesystem trust' {
        [AzdPim.WindowsCheckpoint]::CheckNames('C:\Users\Example User\checkout','test-env_1')
        { [AzdPim.WindowsCheckpoint]::CheckNames('C:\checkout', 'dev\..\other') } | Should -Throw
        { [AzdPim.WindowsCheckpoint]::CheckNames('C:\checkout', 'COM1') } | Should -Throw
    }

    if (-not $IsWindows) {
        It 'rejects unsupported operating systems before touching a path' {
            { [AzdPim.WindowsCheckpoint]::new('C:\checkout','dev','absent') } | Should -Throw '*Windows x64*'
            { [AzdPim.WindowsCheckpoint]::Probe('C:\checkout') } | Should -Throw
            { [AzdPim.WindowsCheckpoint]::OpenStandalone('C:\checkout','dev',$false) } | Should -Throw '*Windows x64*'
        }
    }

    It 'loads the scoped adapter and rejects state overrides on both routes' {
        $modulePath = Join-Path $TestDrive 'FixtureCheck.psm1'
        $original = [IO.File]::ReadAllText("$PSScriptRoot/../scripts/AzdPim.Common.psm1")
        [IO.File]::WriteAllText($modulePath, $original + [Environment]::NewLine +
            [IO.File]::ReadAllText("$candidate/FixtureAdapter.ps1"))
        $saved = $env:AZD_PIM_STATE_PATH
        $env:AZD_PIM_STATE_PATH = Join-Path $TestDrive 'override.json'
        $module = $null
        try {
            $module = Import-Module $modulePath -PassThru -Force -ErrorAction Stop
            { & $module { Open-AzdPimCheckpoint -Approval @{} } } | Should -Throw '*fixture location*'
            { & $module { Open-AzdPimStandaloneCheckpoint -Path $env:AZD_PIM_STATE_PATH } } | Should -Throw '*fixture destination*'
            Test-Path -LiteralPath $env:AZD_PIM_STATE_PATH | Should -BeFalse
        } finally {
            $env:AZD_PIM_STATE_PATH = $saved
            if ($module) { Remove-Module $module -Force }
        }
    }
}

if ($IsWindows) {
    Describe 'Scoped Windows x64 NTFS transaction with synthetic evidence' {
        BeforeAll {
            $savedOverride = $env:AZD_PIM_STATE_PATH
            $savedEnvironment = $env:AZURE_ENV_NAME
            $env:AZD_PIM_STATE_PATH = $null
            $env:AZURE_ENV_NAME = 'dev'
            $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
            try { $sid = $identity.User } finally { $identity.Dispose() }
            $assets = Join-Path $TestDrive 'assets'
            New-Item -ItemType Directory -Path $assets | Out-Null
            foreach ($file in 'Adopt-Application.Native.ps1','AzdPim.Common.psm1','AzdPim.Optional.psm1') {
                Copy-Item -LiteralPath "$PSScriptRoot/../scripts/$file" -Destination $assets
            }
            $entry = Join-Path $assets 'Adopt-Application.Native.ps1'
            $common = Join-Path $assets 'AzdPim.Common.psm1'
            $adapter = [IO.File]::ReadAllText("$candidate/FixtureAdapter.ps1")
            $fixtureModule = [IO.File]::ReadAllText($common) + [Environment]::NewLine + $adapter

            function Set-FixtureProtection([string]$Path, [switch]$GrantOthers) {
                $security = if ([IO.Directory]::Exists($Path)) {
                    [Security.AccessControl.DirectorySecurity]::new()
                } else {
                    [Security.AccessControl.FileSecurity]::new()
                }
                $security.SetOwner($sid)
                $security.SetAccessRuleProtection($true, $false)
                $security.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($sid,'FullControl','Allow'))
                if ($GrantOthers) {
                    $world = [Security.Principal.SecurityIdentifier]::new('S-1-1-0')
                    $security.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($world,'Read','Allow'))
                }
                Set-Acl -LiteralPath $Path -AclObject $security -ErrorAction Stop
            }
            function Assert-PrivateDestination([string]$Path = $statePath) {
                $acl = Get-Acl -LiteralPath $Path -ErrorAction Stop
                $acl.AreAccessRulesProtected | Should -BeTrue
                $acl.GetOwner([Security.Principal.SecurityIdentifier]).Value | Should -BeExactly $sid.Value
                $rules = $acl.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier])
                $rules.Count | Should -Be 1
                $rules[0].IdentityReference.Value | Should -BeExactly $sid.Value
                $rules[0].AccessControlType | Should -Be 'Allow'
                $rules[0].IsInherited | Should -BeFalse
            }
            function New-PrivatePrior {
                $json = '{"schemaVersion":"1.1","tenantId":"11111111-1111-4111-8111-111111111111","contexts":{"saved":{}},"conditionalAccessPolicies":{},"appliedRoleRules":{},"pendingRoleRules":{}}'
                [IO.File]::WriteAllText($statePath, $json)
                Set-FixtureProtection $statePath
                $decision.expectedStateSha256 = (Get-FileHash -LiteralPath $statePath).Hash.ToLowerInvariant()
            }
            function Invoke-StandaloneProcess([switch]$Prepared) {
                $start = [Diagnostics.ProcessStartInfo]::new([Environment]::ProcessPath)
                $start.UseShellExecute = $false
                $start.Environment['FIXTURE_ASSEMBLY'] = "$candidate/AzdPim.WindowsCheckpoint.cs"
                $start.Environment['FIXTURE_PREPARED'] = [string]$Prepared.IsPresent
                $start.Environment['FIXTURE_MODULE'] = "$project/scripts/AzdPim.Common.psm1"
                $command = @'
    $ErrorActionPreference = 'Stop'
    Add-Type -TypeDefinition ([IO.File]::ReadAllText($env:FIXTURE_ASSEMBLY)) -CompilerOptions '/define:AZDPIM_WINDOWS_OFFLINE'
    Import-Module $env:FIXTURE_MODULE -Force
    # During readback the staged writer still owns write/delete access.
    # Exercise a writer with its own state already loaded, before any file read.
    $state = if ($env:FIXTURE_PREPARED -eq 'True') {
        [pscustomobject]@{ contexts = @{} }
    } else { Get-AzdPimState }
    $state.contexts = @{ competing = $true }
    try { Save-AzdPimState -State $state } catch {
        if ($_.Exception.GetBaseException().Message -eq 'Project is busy.') { exit 23 }
        exit 24
    }
    exit 0
'@
                $start.Arguments = '-NoProfile -NonInteractive -EncodedCommand ' +
                    [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($command))
                $process = [Diagnostics.Process]::Start($start)
                try {
                    if (-not $process.WaitForExit(30000)) { $process.Kill($true); throw 'Fixture timed out.' }
                    return $process.ExitCode
                } finally { $process.Dispose() }
            }
        }
        BeforeEach {
            [IO.File]::WriteAllText($common, $fixtureModule)
            $ancestor = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
            $project = Join-Path $ancestor 'project'
            $azure = Join-Path $project '.azure'
            $folder = Join-Path $azure 'dev'
            $statePath = Join-Path $folder 'azd-pim-state.json'
            foreach ($dir in $ancestor,$project,$azure,$folder) {
                [IO.Directory]::CreateDirectory($dir) | Out-Null
                Set-FixtureProtection $dir
            }
            $decision = @{
                projectRoot = $project; environment = 'dev'
                tenantId = '11111111-1111-4111-8111-111111111111'
                subscriptionId = '22222222-2222-4222-8222-222222222222'
                operatorAccount = 'operator@example.invalid'
                workflowResourceId = '/subscriptions/22222222-2222-4222-8222-222222222222/resourcegroups/rg/providers/microsoft.logic/workflows/pim-example'
                hostname = 'example.logic.azure.com'
                workflowPrincipalId = '33333333-3333-4333-8333-333333333333'
                objectId = '44444444-4444-4444-8444-444444444444'
                clientId = '55555555-5555-4555-8555-555555555555'
                expiresAt = [DateTime]::UtcNow.AddMinutes(2).ToString('o')
                approved = $true; expectedStateSha256 = 'absent'
            }
            $calls = @{ reads = 0; decisions = 0 }
            $reader = {
                param($d)
                $calls.reads++
                @{
                    tenantId = $d.tenantId; subscriptionId = $d.subscriptionId
                    operatorAccount = $d.operatorAccount; hostname = $d.hostname
                    workflow = @{ id = $d.workflowResourceId; identity = @{ principalId = $d.workflowPrincipalId } }
                    application = @{
                        id = $d.objectId; appId = $d.clientId; signInAudience = 'AzureADMyOrg'
                        identifierUris = @("api://$($d.hostname)/$($d.clientId)")
                        api = @{ requestedAccessTokenVersion = 2 }
                    }
                }
            }
            $rootIdentity = [AzdPim.WindowsCheckpoint]::Probe($project)
            $azureIdentity = [AzdPim.WindowsCheckpoint]::Probe($azure)
            $folderIdentity = [AzdPim.WindowsCheckpoint]::Probe($folder)
            $confirm = {
                param($d)
                $calls.decisions++
                $calls.probe = [AzdPim.WindowsCheckpoint]::Probe($d.projectRoot)
                $calls.azure = [AzdPim.WindowsCheckpoint]::Probe($azure)
                $calls.folder = [AzdPim.WindowsCheckpoint]::Probe($folder)
                if ($d.expectedStateSha256 -ne 'absent') {
                    $calls.prior = (Get-FileHash -LiteralPath $statePath).Hash.ToLowerInvariant()
                }
                return $calls.probe -eq $rootIdentity -and $calls.decisions -eq 1 -and
                    $calls.azure -eq $azureIdentity -and $calls.folder -eq $folderIdentity -and
                    ($d.expectedStateSha256 -eq 'absent' -or $calls.prior -eq $d.expectedStateSha256)
            }
        }
        AfterAll {
            $env:AZD_PIM_STATE_PATH = $savedOverride
            $env:AZURE_ENV_NAME = $savedEnvironment
            Get-Module AzdPim.Common,AzdPim.Optional -All |
                Where-Object { $_.ModuleBase -eq $assets } | Remove-Module -Force
        }

        It 'records exact private bytes with root probe and existing state = <_>' -ForEach $false,$true {
            $existing = $_
            if ($existing) { New-PrivatePrior }
            $result = & $entry $decision $reader $confirm
            $result.outcome | Should -BeExactly 'ownershipRecorded'
            $calls.probe | Should -BeExactly $rootIdentity
            if ($existing) { $calls.prior | Should -BeExactly $decision.expectedStateSha256 }
            $result.receipt.stateSha256 | Should -BeExactly (Get-FileHash $statePath).Hash.ToLowerInvariant()
            Assert-PrivateDestination
            $state = Get-Content $statePath -Raw | ConvertFrom-Json
            $state.optionalResources.sessionRevocation.application.ownershipSource | Should -BeExactly 'explicitAdoption'
            if ($existing) { $state.contexts.PSObject.Properties.Name | Should -Contain 'saved' }
            @(Get-ChildItem $folder -Force).Count | Should -Be 1
        }

        It 'checks native serialized bytes before either callback for <_>' -ForEach 'exact','one-over','unicode' {
            $case = $_
            New-PrivatePrior
            $prior = Get-Content -LiteralPath $statePath -Raw | ConvertFrom-Json -AsHashtable
            $prior.contexts.padding = 'x'
            [IO.File]::WriteAllText($statePath, ($prior | ConvertTo-Json -Depth 10 -Compress))
            $decision.expectedStateSha256 = (Get-FileHash $statePath).Hash.ToLowerInvariant()
            (& $entry $decision $reader $confirm).outcome | Should -BeExactly 'ownershipRecorded'
            $overhead = (Get-Item -LiteralPath $statePath).Length - 1
            $prior.contexts.padding = switch ($case) {
                'exact' { 'x' * (1MB - $overhead) }
                'one-over' { 'x' * (1MB + 1 - $overhead) }
                'unicode' { 'é' * 180000 }
            }
            [IO.File]::WriteAllText($statePath, ($prior | ConvertTo-Json -Depth 10 -Compress))
            (Get-Item -LiteralPath $statePath).Length | Should -BeLessThan 1MB
            $decision.expectedStateSha256 = (Get-FileHash $statePath).Hash.ToLowerInvariant()
            $calls = @{ reads = 0; decisions = 0 }
            $result = & $entry $decision $reader $confirm
            if ($case -eq 'exact') {
                $result.outcome | Should -BeExactly 'ownershipRecorded'
                $result.receipt.stateSha256 | Should -BeExactly (Get-FileHash $statePath).Hash.ToLowerInvariant()
                (Get-Item -LiteralPath $statePath).Length | Should -Be 1MB
                $calls.decisions | Should -Be 1
            } else {
                $result.outcome | Should -BeExactly 'failedBeforeCommit'
                $result.Keys | Should -Be @('outcome')
                $calls.reads | Should -Be 0
                $calls.decisions | Should -Be 0
                (Get-FileHash $statePath).Hash.ToLowerInvariant() | Should -BeExactly $decision.expectedStateSha256
            }
            Assert-PrivateDestination
            @(Get-ChildItem -LiteralPath $folder -Force).Count | Should -Be 1
        }

        It 'rejects oversized managed reads and stages before creating a temporary file' {
            $oversized = [byte[]]::new(1MB + 1)
            $digest = [Convert]::ToHexStringLower([Security.Cryptography.SHA256]::HashData($oversized))
            $tx = [AzdPim.WindowsCheckpoint]::new($project,'dev','absent')
            try {
                { $tx.Stage($oversized, $digest) } | Should -Throw '*size limit*'
                Get-ChildItem $folder -Force | Should -BeNullOrEmpty
            } finally { $tx.Dispose() }
            [IO.File]::WriteAllBytes($statePath, $oversized)
            Set-FixtureProtection $statePath
            { [AzdPim.WindowsCheckpoint]::new($project,'dev',$digest).Dispose() } | Should -Throw '*size limit*'
            { [AzdPim.WindowsCheckpoint]::OpenStandalone($project,'dev',$true).Dispose() } | Should -Throw '*size limit*'
            (Get-FileHash $statePath).Hash.ToLowerInvariant() | Should -BeExactly $digest
        }

        It 'blocks a standalone process during the decision and accepts it only after readback' {
            New-PrivatePrior
            New-Item -ItemType Directory "$project/scripts" | Out-Null
            Copy-Item $common "$project/scripts"
            $confirm = { $calls.exitCode = Invoke-StandaloneProcess; $true }
            $result = & $entry $decision $reader $confirm
            $result.outcome | Should -BeExactly 'ownershipRecorded'
            $calls.exitCode | Should -Be 23
            Invoke-StandaloneProcess | Should -Be 0
            Assert-PrivateDestination
            (Get-Content $statePath -Raw | ConvertFrom-Json).contexts.competing | Should -BeTrue
        }

        It 'keeps a protected stage private and cleans up on expiry at the rename boundary' {
            $tx = [AzdPim.WindowsCheckpoint]::new($project,'dev','absent')
            try {
                $data = [Text.Encoding]::UTF8.GetBytes('{}')
                $tx.Stage($data, [Convert]::ToHexStringLower([Security.Cryptography.SHA256]::HashData($data)))
                $temporary = @(Get-ChildItem -LiteralPath $folder -Force)
                $temporary.Count | Should -Be 1
                $temporary[0].Name | Should -Match '^\.[a-f0-9]{32}\.tmp$'
                Assert-PrivateDestination $temporary[0].FullName
                { $tx.Replace([DateTimeOffset]::MinValue) } | Should -Throw
                $tx.ReplacementAttempted | Should -BeFalse
            } finally { $tx.Dispose() }
            $tx.CleanupFailed | Should -BeFalse
            Get-ChildItem $folder -Force | Should -BeNullOrEmpty
        }

        It 'keeps exclusion through confirm and permits repeated protected saves in one transaction' {
            $tx = [AzdPim.WindowsCheckpoint]::new($project,'dev','absent')
            try {
                foreach ($text in '{}','{"another":true}') {
                    $data = [Text.Encoding]::UTF8.GetBytes($text)
                    $tx.Stage($data, [Convert]::ToHexStringLower([Security.Cryptography.SHA256]::HashData($data)))
                    $tx.Replace([DateTimeOffset]::MaxValue)
                    { [AzdPim.WindowsCheckpoint]::OpenStandalone($project,'dev',$false).Dispose() } |
                        Should -Throw '*Project is busy*'
                    $tx.Confirm()
                    { [AzdPim.WindowsCheckpoint]::OpenStandalone($project,'dev',$false).Dispose() } |
                        Should -Throw '*Project is busy*'
                    [Text.Encoding]::UTF8.GetString($tx.Read()) | Should -BeExactly $text
                }
            } finally { $tx.Dispose() }
            Assert-PrivateDestination
        }

        It 'declines without staging and releases exclusion' {
            $result = & $entry $decision $reader { $false }
            $result.outcome | Should -BeExactly 'declined'
            $result.Keys | Should -Be @('outcome')
            Get-ChildItem $folder -Force | Should -BeNullOrEmpty
            (& $entry $decision $reader $confirm).outcome | Should -BeExactly 'ownershipRecorded'
        }

        It 'rejects an independent owner mismatch with the original private DACL' {
            New-PrivatePrior
            [AzdPim.WindowsCheckpoint]::new($project,'dev',$decision.expectedStateSha256).Dispose()
            $acl = Get-Acl -LiteralPath $statePath
            $original = $acl.GetSecurityDescriptorSddlForm('Access')
            $admin = [Security.Principal.SecurityIdentifier]::new('S-1-5-32-544')
            $acl.SetOwner($admin)
            Set-Acl -LiteralPath $statePath -AclObject $acl -ErrorAction Stop
            $changed = Get-Acl -LiteralPath $statePath
            $changed.GetOwner([Security.Principal.SecurityIdentifier]).Value | Should -BeExactly $admin.Value
            $changed.GetSecurityDescriptorSddlForm('Access') | Should -BeExactly $original
            (& $entry $decision $reader $confirm).outcome | Should -BeExactly 'failedBeforeCommit'
            $calls.reads | Should -Be 0
            (Get-FileHash $statePath).Hash.ToLowerInvariant() | Should -BeExactly $decision.expectedStateSha256
        }

        It 'rejects an unsafe ancestor above an otherwise trusted project' {
            New-PrivatePrior
            [AzdPim.WindowsCheckpoint]::new($project,'dev',$decision.expectedStateSha256).Dispose()
            $acl = Get-Acl -LiteralPath $ancestor
            $world = [Security.Principal.SecurityIdentifier]::new('S-1-1-0')
            $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new(
                $world,'DeleteSubdirectoriesAndFiles','Allow'))
            Set-Acl -LiteralPath $ancestor -AclObject $acl -ErrorAction Stop
            Assert-PrivateDestination $project
            Assert-PrivateDestination
            (& $entry $decision $reader $confirm).outcome | Should -BeExactly 'failedBeforeCommit'
            $calls.reads | Should -Be 0
            (Get-FileHash $statePath).Hash.ToLowerInvariant() | Should -BeExactly $decision.expectedStateSha256
        }

        It 'reports failed disposition of a private read-only stage without committing' {
            $tx = [AzdPim.WindowsCheckpoint]::new($project,'dev','absent')
            try {
                $data = [Text.Encoding]::UTF8.GetBytes('{}')
                $tx.Stage($data, [Convert]::ToHexStringLower([Security.Cryptography.SHA256]::HashData($data)))
                $temp = (Get-ChildItem -LiteralPath $folder -Force -Filter '*.tmp').FullName
                [IO.File]::SetAttributes($temp, [IO.FileAttributes]::ReadOnly)
                { $tx.Replace([DateTimeOffset]::MinValue) } | Should -Throw
            } finally { $tx.Dispose() }
            try {
                $tx.ReplacementAttempted | Should -BeFalse
                $tx.CleanupFailed | Should -BeTrue
                Test-Path -LiteralPath $statePath | Should -BeFalse
                Assert-PrivateDestination $temp
                [AzdPim.WindowsCheckpoint]::new($project,'dev','absent').Dispose()
            } finally {
                if ([IO.File]::Exists($temp)) { [IO.File]::SetAttributes($temp, [IO.FileAttributes]::Normal) }
            }
        }

        It 'blocks a separate prepared writer during <_>' -ForEach 'staging','readback' {
            New-PrivatePrior
            New-Item -ItemType Directory "$project/scripts" | Out-Null
            Copy-Item $common "$project/scripts"
            $tx = [AzdPim.WindowsCheckpoint]::new($project,'dev',$decision.expectedStateSha256)
            try {
                $data = [Text.Encoding]::UTF8.GetBytes('{"staged":true}')
                $tx.Stage($data, [Convert]::ToHexStringLower([Security.Cryptography.SHA256]::HashData($data)))
                if ($_ -eq 'readback') { $tx.Replace([DateTimeOffset]::MaxValue) }
                Invoke-StandaloneProcess -Prepared | Should -Be 23
                if ($_ -eq 'staging') { $tx.Replace([DateTimeOffset]::MaxValue) }
                $tx.Confirm()
                [Text.Encoding]::UTF8.GetString($tx.Read()) | Should -BeExactly '{"staged":true}'
            } finally { $tx.Dispose() }
        }

        It 'reopens without replay after producer termination during <_>' -ForEach 'staging','readback' {
            $start = [Diagnostics.ProcessStartInfo]::new([Environment]::ProcessPath)
            $start.UseShellExecute = $false
            $start.RedirectStandardOutput = $true
            $start.Environment['FIXTURE_ASSEMBLY'] = "$candidate/AzdPim.WindowsCheckpoint.cs"
            $start.Environment['FIXTURE_ROOT'] = $project
            $start.Environment['FIXTURE_STEP'] = $_
            $command = @'
$ErrorActionPreference = 'Stop'
Add-Type -TypeDefinition ([IO.File]::ReadAllText($env:FIXTURE_ASSEMBLY)) -CompilerOptions '/define:AZDPIM_WINDOWS_OFFLINE'
$tx = [AzdPim.WindowsCheckpoint]::new($env:FIXTURE_ROOT,'dev','absent')
$data = [Text.Encoding]::UTF8.GetBytes('{}')
$tx.Stage($data, [Convert]::ToHexStringLower([Security.Cryptography.SHA256]::HashData($data)))
if ($env:FIXTURE_STEP -eq 'readback') { $tx.Replace([DateTimeOffset]::MaxValue) }
[Console]::WriteLine('ready')
Start-Sleep -Seconds 60
'@
            $start.Arguments = '-NoProfile -NonInteractive -EncodedCommand ' +
                [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($command))
            $child = [Diagnostics.Process]::Start($start)
            try {
                $ready = $child.StandardOutput.ReadLineAsync()
                $ready.Wait(30000) | Should -BeTrue
                $ready.Result | Should -BeExactly 'ready'
                { [AzdPim.WindowsCheckpoint]::OpenStandalone($project,'dev',$false).Dispose() } |
                    Should -Throw '*Project is busy*'
            } finally {
                if (-not $child.HasExited) { $child.Kill($true) }
                $exited = $child.WaitForExit(10000)
                $child.Dispose()
            }
            $exited | Should -BeTrue
            $readerTx = [AzdPim.WindowsCheckpoint]::OpenStandalone($project,'dev',$false)
            try {
                $temps = @(Get-ChildItem -LiteralPath $folder -Force -Filter '*.tmp')
                if ($_ -eq 'staging') {
                    $readerTx.Expected | Should -BeExactly 'absent'
                    $temps.Count | Should -Be 1
                    Assert-PrivateDestination $temps[0].FullName
                } else {
                    [Text.Encoding]::UTF8.GetString($readerTx.Read()) | Should -BeExactly '{}'
                    $temps.Count | Should -Be 0
                    Assert-PrivateDestination
                }
            } finally { $readerTx.Dispose() }
        }

        It 'rejects <_> before evidence and preserves the checkpoint' -ForEach 'project-acl','azure-acl','env-acl','file-acl','inheriting','hardlink','junction' {
            New-PrivatePrior
            $redirect = $null
            try {
                switch ($_) {
                    'project-acl' { Set-FixtureProtection $project -GrantOthers }
                    'azure-acl' { Set-FixtureProtection $azure -GrantOthers }
                    'env-acl' { Set-FixtureProtection $folder -GrantOthers }
                    'file-acl' { Set-FixtureProtection $statePath -GrantOthers }
                    'inheriting' {
                        $acl = Get-Acl -LiteralPath $statePath
                        $acl.SetAccessRuleProtection($false, $true)
                        Set-Acl -LiteralPath $statePath -AclObject $acl -ErrorAction Stop
                        (Get-Acl -LiteralPath $statePath).AreAccessRulesProtected | Should -BeFalse
                    }
                    'hardlink' { New-Item -ItemType HardLink -Path "$folder/other" -Target $statePath -ErrorAction Stop | Out-Null }
                    'junction' {
                        $target = Join-Path $azure 'original'
                        [IO.Directory]::Move($folder, $target)
                        New-Item -ItemType Junction -Path $folder -Target $target -ErrorAction Stop | Out-Null
                        $redirect = $folder
                    }
                }
                $result = & $entry $decision $reader $confirm
                $result.outcome | Should -BeExactly 'failedBeforeCommit'
                $result.Keys | Should -Be @('outcome')
                $calls.reads | Should -Be 0
                (Get-FileHash $statePath).Hash.ToLowerInvariant() | Should -BeExactly $decision.expectedStateSha256
            } finally {
                if ($redirect) { [IO.Directory]::Delete($redirect) }
            }
        }

        It 'rejects a file symbolic link without changing its target' {
            New-PrivatePrior
            $target = "$statePath.original"
            [IO.File]::Move($statePath, $target)
            $null = [IO.File]::CreateSymbolicLink($statePath, $target)
            try {
                (& $entry $decision $reader $confirm).outcome | Should -BeExactly 'failedBeforeCommit'
                $calls.reads | Should -Be 0
                (Get-FileHash $target).Hash.ToLowerInvariant() | Should -BeExactly $decision.expectedStateSha256
            } finally { [IO.File]::Delete($statePath) }
        }

        It 'refuses a byte-identical replacement with another identity during recheck' {
            New-PrivatePrior
            $confirm = {
                $calls.decisions++
                [IO.File]::Move($statePath, "$statePath.old")
                New-PrivatePrior
                $calls.swapped = $true
                $true
            }
            $result = & $entry $decision $reader $confirm
            $calls.swapped | Should -BeTrue
            $result.outcome | Should -BeExactly 'failedBeforeCommit'
            (Get-FileHash $statePath).Hash | Should -Be (Get-FileHash "$statePath.old").Hash
        }

        It 'does not replay or clean up after an attempted rename over a read-only destination' {
            New-PrivatePrior
            $priorFlags = [IO.File]::GetAttributes($statePath)
            [IO.File]::SetAttributes($statePath, ($priorFlags -bor [IO.FileAttributes]::ReadOnly))
            try {
                $result = & $entry $decision $reader $confirm
                $result.Keys | Should -Be @('outcome')
                $result.outcome | Should -BeExactly 'commitUncertain'
                $calls.decisions | Should -Be 1
                (Get-FileHash $statePath).Hash.ToLowerInvariant() | Should -BeExactly $decision.expectedStateSha256
                $remaining = @(Get-ChildItem -LiteralPath $folder -Force -Filter '*.tmp')
                $remaining.Count | Should -Be 1
                Assert-PrivateDestination $remaining[0].FullName
            } finally {
                [IO.File]::SetAttributes($statePath, $priorFlags)
            }
        }

        It 'withholds the receipt after corruption during <_>' -ForEach 'staging','readback' {
            $step = $_
            $boundary = if ($step -eq 'staging') { '$Transaction.Replace($ExpiresAt)' } else { '$Transaction.Confirm()' }
            $fault = @'
            $handle = $Transaction.GetType().GetField('stage','NonPublic,Instance').GetValue($Transaction)
            [IO.RandomAccess]::SetLength($handle, 1)
'@
            [IO.File]::WriteAllText($common, $fixtureModule.Replace($boundary, $fault + [Environment]::NewLine + $boundary))
            $result = & $entry $decision $reader $confirm
            $result.Keys | Should -Be @('outcome')
            $calls.decisions | Should -Be 1
            if ($step -eq 'staging') {
                $result.outcome | Should -BeExactly 'failedBeforeCommit'
                Get-ChildItem $folder -Force | Should -BeNullOrEmpty
            } else {
                $result.outcome | Should -BeExactly 'commitUncertain'
                [IO.File]::ReadAllBytes($statePath).Length | Should -Be 1
            }
        }
    }
}
