#Requires -Version 7.6

Describe 'PIM local release upgrades' {
    BeforeAll {
        $repositoryRoot = Split-Path -Parent $PSScriptRoot
        $source = Join-Path $TestDrive 'trusted-source'
        New-Item -ItemType Directory $source, (Join-Path $source 'scripts'), (Join-Path $source 'tests') | Out-Null
        foreach ($file in 'New-ReleaseArtifacts.ps1', 'Get-DeploymentArchivePaths.ps1', 'Update-Solution.ps1') {
            Copy-Item -LiteralPath (Join-Path $repositoryRoot "scripts/$file") -Destination (Join-Path $source 'scripts')
        }

        function Invoke-UpgradeFixtureGit {
            $output = & git -C $source -c user.name=Fixture -c user.email=fixture@example.invalid @args
            if ($LASTEXITCODE -ne 0) { throw "Fixture Git failed: $($args -join ' ')" }
            $output
        }

        function Write-FixtureVersion([string] $Version, [string] $Permission) {
            "name: azd-pim`nmetadata:`n  template: azd-pim@$Version" | Set-Content -LiteralPath (Join-Path $source 'azure.yaml')
            @{ permission = $Permission } | ConvertTo-Json -Compress | Set-Content -LiteralPath (Join-Path $source 'azd-permissions.json')
            "# $Version" | Set-Content -LiteralPath (Join-Path $source 'tests/Development.Tests.ps1')
            Invoke-UpgradeFixtureGit add -- .
            Invoke-UpgradeFixtureGit commit --quiet -m "Fixture $Version"
            Invoke-UpgradeFixtureGit tag "v$Version"
        }

        Invoke-UpgradeFixtureGit init --quiet
        Set-Content -LiteralPath (Join-Path $source 'README.md') -Value 'Unchanged shipped documentation'
        Write-FixtureVersion -Version 2.0.0 -Permission Initial
        $artifact = & (Join-Path $source 'scripts/New-ReleaseArtifacts.ps1') -Version v2.0.0 -OutputDirectory (Join-Path $TestDrive 'packages')
        Write-FixtureVersion -Version 2.0.1 -Permission Updated
        $upgrader = Join-Path $source 'scripts/Update-Solution.ps1'
        $baseArgs = @{ Source = $source; From = 'v2.0.0'; To = 'v2.0.1' }

        function Expand-FixturePackage([string] $Name, [string] $Archive = $artifact.DeploymentArchive) {
            $folder = Join-Path $TestDrive $Name
            [IO.Compression.ZipFile]::ExtractToDirectory($Archive, $folder)
            Join-Path $folder 'azd-pim-v2.0.0'
        }
    }

    It 'upgrades a <Newlines> deployment ZIP without adding repository tests' -ForEach @(
        @{ Newlines = 'LF' }
        @{ Newlines = 'CRLF' }
    ) {
        $project = Expand-FixturePackage "deployment-$Newlines"
        Push-Location -LiteralPath $project
        try {
            if ($Newlines -eq 'CRLF') {
                foreach ($file in 'azure.yaml', 'azd-permissions.json') {
                    $path = Join-Path $project $file
                    $original = [IO.File]::ReadAllText($path)
                    [IO.File]::WriteAllText($path, $original.Replace("`r`n", "`n").Replace("`n", "`r`n"))
                }
            }
            New-Item -ItemType Directory .azure | Out-Null
            'fixture ownership' | Set-Content .azure/state.json
            $stateHash = (Get-FileHash .azure/state.json).Hash
            & $upgrader @baseArgs
            (Get-Content azd-permissions.json -Raw | ConvertFrom-Json).permission | Should -BeExactly 'Initial'
            Get-Content azure.yaml -Raw | Should -Match 'azd-pim@2\.0\.0'
            & $upgrader @baseArgs -Apply
            (Get-Content azd-permissions.json -Raw | ConvertFrom-Json).permission | Should -BeExactly 'Updated'
            Get-Content azure.yaml -Raw | Should -Match 'azd-pim@2\.0\.1'
            if ($Newlines -eq 'CRLF') {
                [IO.File]::ReadAllText((Join-Path $project 'azure.yaml')) | Should -Match "`r`n"
                [IO.File]::ReadAllText((Join-Path $project 'azd-permissions.json')) | Should -Match "`r`n"
            }
            Test-Path tests | Should -BeFalse
            (Get-FileHash .azure/state.json).Hash | Should -BeExactly $stateHash
        } finally { Pop-Location }
    }

    It 'updates permissions and repository tests in a source ZIP installation' {
        $project = Expand-FixturePackage 'source' $artifact.SourceArchive
        Push-Location -LiteralPath $project
        try {
            & $upgrader @baseArgs -Apply
            (Get-Content azd-permissions.json -Raw | ConvertFrom-Json).permission | Should -BeExactly 'Updated'
            Get-Content tests/Development.Tests.ps1 -Raw | Should -Match '2\.0\.1'
        } finally { Pop-Location }
    }

    It 'rejects <Damage> in a deployment ZIP without partially updating the project' -ForEach @(
        @{ Damage = 'a manifest conflict'; File = 'azd-permissions.json'; Missing = $false }
        @{ Damage = 'a missing permission manifest'; File = 'azd-permissions.json'; Missing = $true }
        @{ Damage = 'a missing unchanged shipped file'; File = 'README.md'; Missing = $true }
    ) {
        $project = Expand-FixturePackage ([guid]::NewGuid().ToString())
        Push-Location -LiteralPath $project
        try {
            if ($Missing) {
                Remove-Item -LiteralPath $File
                { & $upgrader @baseArgs -Apply } | Should -Throw "*Deployment ZIP file is missing: '$File'*"
                Test-Path -LiteralPath $File | Should -BeFalse
            } else {
                '{"permission":"OperatorEdit"}' | Set-Content -LiteralPath $File
                { & $upgrader @baseArgs -Apply } | Should -Throw
                (Get-Content $File -Raw | ConvertFrom-Json).permission | Should -BeExactly 'OperatorEdit'
            }
            Get-Content azure.yaml -Raw | Should -Match 'azd-pim@2\.0\.0'
            Test-Path tests | Should -BeFalse
        } finally { Pop-Location }
    }
}
