#Requires -Version 7.6
BeforeAll {
    . "$PSScriptRoot/windows-checkpoint/QualificationCases.ps1"
}

Describe 'Windows fixture result accounting with synthetic Pester records' {
    BeforeEach {
        $summary = @{
            Result = 'Passed'
            TotalCount = 46
            PassedCount = 46
            FailedCount = 0
            FailedBlocksCount = 0
            FailedContainersCount = 0
            SkippedCount = 0
            InconclusiveCount = 0
            NotRunCount = 0
            Tests = @(foreach ($name in Get-WindowsCheckpointCases) {
                @{ ExpandedPath = $name; Result = 'Passed'; Executed = $true }
            })
        }
    }

    It 'accepts the exact 29 native names, 16 portable names and production refusal' {
        @($summary.Tests.ExpandedPath -like 'Scoped Windows x64 NTFS*').Count | Should -Be 29
        @($summary.Tests.ExpandedPath -like 'Windows checkpoint candidate*').Count | Should -Be 16
        @($summary.Tests.ExpandedPath -like 'Unqualified Windows*').Count | Should -Be 1
        Assert-WindowsCheckpointResults $summary
    }

    It 'rejects a nonzero <_> even with an overall pass' -ForEach @(
        'SkippedCount','InconclusiveCount','NotRunCount','FailedBlocksCount','FailedContainersCount','FailedCount'
    ) {
        $summary[$_] = 1
        { Assert-WindowsCheckpointResults $summary } | Should -Throw
    }

    It 'rejects <_> despite an unchanged total' -ForEach 'duplicate','renamed','unexecuted','missing','inconclusive' {
        switch ($_) {
            'duplicate' { $summary.Tests[-1].ExpandedPath = $summary.Tests[0].ExpandedPath }
            'renamed' { $summary.Tests[-1].ExpandedPath = 'unrelated passing test' }
            'unexecuted' { $summary.Tests[16].Executed = $false }
            'missing' { $summary.Tests = $summary.Tests[0..44] }
            'inconclusive' { $summary.Tests[16].Result = 'Inconclusive' }
        }
        { Assert-WindowsCheckpointResults $summary } | Should -Throw
    }

    if (-not $IsWindows) {
        It 'refuses the native qualification command on this host before any fixture runs' {
            { & "$PSScriptRoot/windows-checkpoint/Test-WindowsCheckpoint.ps1" -ExpectedCommit ('a' * 40) } |
                Should -Throw '*Requires Windows x64*'
        }
    }
}
