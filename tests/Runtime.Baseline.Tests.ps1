BeforeAll {
    $script:repositoryRoot = Split-Path -Parent $PSScriptRoot
}

Describe 'Supported PowerShell and Pester baseline' {
    It 'requires PowerShell 7.6 at every owned script and module entry point' {
        $files = @(Get-ChildItem -LiteralPath (Join-Path $script:repositoryRoot 'scripts') -File |
            Where-Object Extension -In '.ps1', '.psm1')
        $files.Count | Should -BeGreaterThan 0
        foreach ($file in $files) {
            $tokens = $null
            $errors = $null
            $ast = [System.Management.Automation.Language.Parser]::ParseFile($file.FullName, [ref] $tokens, [ref] $errors)
            $errors.Count | Should -Be 0
            $ast.ScriptRequirements.RequiredPSVersion | Should -Be ([version] '7.6')
        }
    }

    It 'runs the shared dependency setup before validation in <workflowName>' -ForEach @(
        @{ workflowName = 'validate.yml' }
        @{ workflowName = 'release-attestation.yml' }
    ) {
        $workflow = Get-Content -LiteralPath (Join-Path $script:repositoryRoot ".github/workflows/$workflowName") -Raw
        $setup = 'run: ./.github/scripts/Install-TestDependencies.ps1'
        $validation = 'run: ./scripts/Test-Repository.ps1 -PesterVersion 6.2.0'
        $workflow | Should -Match "PSVersionTable\.PSVersion -ne \[version\]'7\.6\.6'"
        $workflow | Should -Match 'Environment\]::Is64BitProcess'
        $workflow | Should -Not -Match 'Pester[^\r\n]*5\.7|Install-Module (Pester|Microsoft\.Graph\.Authentication)'
        $workflow.IndexOf('Assert selected PowerShell runtime') | Should -BeGreaterThan -1
        $workflow.IndexOf($setup) | Should -BeGreaterThan $workflow.IndexOf('Assert selected PowerShell runtime')
        $workflow.LastIndexOf($setup) | Should -Be $workflow.IndexOf($setup)
        $workflow.IndexOf($validation) | Should -BeGreaterThan $workflow.IndexOf($setup)
        if ($workflowName -eq 'release-attestation.yml') {
            $workflow.IndexOf('Verify release source') | Should -BeGreaterThan -1
            $workflow.IndexOf($setup) | Should -BeGreaterThan $workflow.IndexOf('Verify release source')
            $workflow.IndexOf('Build deterministic archives') | Should -BeGreaterThan $workflow.IndexOf($validation)
        }
    }

    It 'qualifies the pinned modules and stops at the first setup failure (<scenario>)' -ForEach @(
        @{ scenario = 'success'; failure = 0 }
        @{ scenario = 'Pester install'; failure = 1 }
        @{ scenario = 'Pester import'; failure = 2 }
        @{ scenario = 'Graph install'; failure = 3 }
    ) {
        $expected = @('Install Pester 6.2.0', 'Import Pester 6.2.0', 'Install Microsoft.Graph.Authentication 2.38.0')
        $calls = [Collections.Generic.List[string]]::new()
        $setup = Join-Path $script:repositoryRoot '.github/scripts/Install-TestDependencies.ps1'
        $source = Get-Content -LiteralPath $setup -Raw
        $source | Should -Match '\$ErrorActionPreference = ''Stop'''
        $source | Should -Match 'Import-Module Pester -RequiredVersion 6\.2\.0 -Force -ErrorAction Stop'
        $source | Should -Match 'Get-Module Pester'
        Mock Install-Module {
            if (-not $Force -or $Scope -ne 'CurrentUser') { throw 'Unexpected install options' }
            $calls.Add("Install $Name $RequiredVersion")
            if ($calls.Count -eq $failure) { throw 'Fixture installation failed' }
        }
        Mock Import-Module {
            $calls.Add("Import $Name $RequiredVersion")
            if ($calls.Count -eq $failure) { throw 'Fixture import failed' }
        }
        $invoke = { & $setup 6>&1 }
        if ($failure) {
            $invoke | Should -Throw 'Fixture * failed'
            $calls.ToArray() | Should -Be $expected[0..($failure - 1)]
        } else {
            $output = & $invoke
            $calls.ToArray() | Should -Be $expected
            "$output" | Should -BeExactly "PowerShell $($PSVersionTable.PSVersion); Pester $((Get-Module Pester).Version)"
        }
    }

    It 'requires Pester 6.2 or later and records local selected versions' {
        $runner = Get-Content -LiteralPath (Join-Path $script:repositoryRoot 'scripts/Test-Repository.ps1') -Raw
        $runner | Should -Match 'Import-Module Pester -MinimumVersion 6\.2\.0 -Force -ErrorAction Stop'
        $runner | Should -Match 'Import-Module Pester -RequiredVersion \$PesterVersion -Force -ErrorAction Stop'
        $runner | Should -Match 'PSVersionTable\.PSVersion'
        $runner | Should -Match 'Get-Module Pester'
    }

    It 'rejects a requested Pester version below the supported floor before running validation' {
        { & (Join-Path $script:repositoryRoot 'scripts/Test-Repository.ps1') -PesterVersion 5.7.1 } | Should -Throw '*PesterVersion*'
    }

    It 'locks canonical PowerShell 7.6 modules with matching versions and file hashes' {
        $lock = Get-Content -LiteralPath (Join-Path $script:repositoryRoot 'azd-components.lock.json') -Raw | ConvertFrom-Json
        foreach ($id in 'deployment-validation', 'graph-delegated-authentication') {
            $components = @($lock.components | Where-Object id -EQ $id)
            $components.Count | Should -Be 1
            $component = $components[0]
            $component.sourceRepository | Should -Be 'https://github.com/nathanmcnulty/azd-reference'
            $component.sourceRevision | Should -Match '^[0-9a-f]{40}$'
            foreach ($file in $component.files) {
                $path = Join-Path $script:repositoryRoot $file.target
                (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash.ToLowerInvariant() | Should -Be $file.sha256
                if ($file.target -like '*.psd1') {
                    $manifest = Import-PowerShellDataFile -LiteralPath $path
                    [version] $manifest.PowerShellVersion | Should -Be ([version] '7.6')
                    $manifest.ModuleVersion | Should -Be $component.version
                }
            }
        }
    }
}

Describe 'Node.js poller toolchain' {
    It 'selects the latest 26.x patch before installing the poller in <workflowName>' -ForEach @(
        @{ workflowName = 'validate.yml' }
        @{ workflowName = 'release-attestation.yml' }
    ) {
        $workflow = Get-Content -LiteralPath (Join-Path $script:repositoryRoot ".github/workflows/$workflowName") -Raw
        $selector = [regex]::Matches($workflow, "(?m)^ +node-version: '26\.x'\r?\n +check-latest: true\r?$")
        $selector.Count | Should -Be 1
        $selector[0].Index | Should -BeLessThan $workflow.IndexOf('run: npm ci')
    }

    It 'keeps local Node selection and both first-party engine declarations on major 26' {
        (Get-Content -LiteralPath (Join-Path $script:repositoryRoot '.nvmrc') -Raw).Trim() | Should -BeExactly '26'
        $poller = Join-Path $script:repositoryRoot 'src/pim-notification-poller'
        $manifest = Get-Content -LiteralPath (Join-Path $poller 'package.json') -Raw | ConvertFrom-Json -AsHashtable
        $lock = Get-Content -LiteralPath (Join-Path $poller 'package-lock.json') -Raw | ConvertFrom-Json -AsHashtable
        $manifest.engines.node | Should -BeExactly '26.x'
        $lock.packages[''].engines.node | Should -BeExactly $manifest.engines.node
    }
}
