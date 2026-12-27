BeforeAll {
    $script:repositoryRoot = Split-Path -Parent $PSScriptRoot
    $script:pwsh = (Get-Process -Id $PID).Path
    $script:pesterVersion = (Get-Module Pester).Version.ToString()
}

Describe 'Shared repository validator outcome boundary' {
    It 'requires a real passing suite before later commands: <Case>, online restore <Online>' -ForEach @(
        @{ Case = 'pass'; Online = $false; Accepted = $true; Calls = 5 },
        @{ Case = 'pass'; Online = $true; Accepted = $true; Calls = 5 },
        @{ Case = 'inconclusive'; Online = $false; Accepted = $false; Calls = 0 }
    ) {
        $fixtureRoot = Join-Path $TestDrive "$Case-$Online"
        & $script:pwsh -NoProfile -File (Join-Path $PSScriptRoot 'helpers/Invoke-RepositoryOutcomeFixture.ps1') `
            -RepositoryRoot $script:repositoryRoot -FixtureRoot $fixtureRoot -Case $Case `
            -PesterVersion $script:pesterVersion -RestoreOnline:$Online | Out-Null
        $LASTEXITCODE | Should -Be 0
        $receipt = Get-Content -LiteralPath (Join-Path $fixtureRoot 'receipt.json') -Raw | ConvertFrom-Json
        $receipt.fixtureRan | Should -BeTrue
        $receipt.pester | Should -Be $script:pesterVersion
        $receipt.succeeded | Should -Be $Accepted
        @($receipt.nativeCalls).Count | Should -Be $Calls
        if (-not $Accepted) {
            $receipt.failure | Should -Be 'Every registered Pester test must pass without skipped, inconclusive or unexecuted cases.'
        }
    }
}
