#Requires -Version 7.6
# Keep the required inventory independent of discovery. A missing data row,
# disabled block or renamed production refusal must fail qualification.
function Get-WindowsCheckpointCases {
    $portable = @(
        'matches the pinned transaction method signatures and x64 layouts'
        foreach ($path in 'C:\','c:\pim','C:\pim\','C:/pim','\\host\share\pim','\\?\C:\pim',
            'C:\pim:stream','C:\pim.','C:\one\..\pim','C:\NUL.txt','C:\NUL .txt','C:\pim ','C:\PROJEC~1') {
            "rejects ambiguous root or environment syntax $path"
        }
        'accepts syntactically canonical names without granting filesystem trust'
        'loads the scoped adapter and rejects state overrides on both routes'
    )
    $native = @(
        'records exact private bytes with root probe and existing state = $false'
        'records exact private bytes with root probe and existing state = $true'
        foreach ($case in 'exact','one-over','unicode') {
            "checks native serialized bytes before either callback for $case"
        }
        'rejects oversized managed reads and stages before creating a temporary file'
        'blocks a standalone process during the decision and accepts it only after readback'
        'keeps a protected stage private and cleans up on expiry at the rename boundary'
        'keeps exclusion through confirm and permits repeated protected saves in one transaction'
        'declines without staging and releases exclusion'
        'rejects an independent owner mismatch with the original private DACL'
        'rejects an unsafe ancestor above an otherwise trusted project'
        'reports failed disposition of a private read-only stage without committing'
        foreach ($phase in 'staging','readback') {
            "blocks a separate prepared writer during $phase"
            "reopens without replay after producer termination during $phase"
            "withholds the receipt after corruption during $phase"
        }
        foreach ($case in 'project-acl','azure-acl','env-acl','file-acl','inheriting','hardlink','junction') {
            "rejects $case before evidence and preserves the checkpoint"
        }
        'rejects a file symbolic link without changing its target'
        'refuses a byte-identical replacement with another identity during recheck'
        'does not replay or clean up after an attempted rename over a read-only destination'
    )
    if ($native.Count -ne 29 -or $portable.Count -ne 16) { throw 'Invalid qualification inventory.' }
    foreach ($case in $portable) { "Windows checkpoint candidate source and ABI (no native calls).$case" }
    foreach ($case in $native) { "Scoped Windows x64 NTFS transaction with synthetic evidence.$case" }
    'Unqualified Windows private ACL and locking support.refuses even an existing user-controlled environment before invoking either callback'
}

function Assert-WindowsCheckpointResults {
    param([Parameter(Mandatory)] $Run)
    $missing = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($case in Get-WindowsCheckpointCases) {
        if (-not $missing.Add($case)) { throw 'Duplicate required test.' }
    }
    if ($Run.Result -cne 'Passed' -or $Run.TotalCount -ne 46 -or $Run.PassedCount -ne 46 -or
        $Run.Tests.Count -ne 46 -or $Run.FailedCount -ne 0 -or $Run.FailedBlocksCount -ne 0 -or
        $Run.FailedContainersCount -ne 0 -or $Run.SkippedCount -ne 0 -or
        $Run.InconclusiveCount -ne 0 -or $Run.NotRunCount -ne 0) {
        throw 'Qualification requires all 46 passes and zero failed, skipped, inconclusive or unrun cases.'
    }
    foreach ($test in $Run.Tests) {
        if ($test.Result -cne 'Passed' -or $test.Executed -ne $true -or
            -not $missing.Remove($test.ExpandedPath)) {
            throw "Unexpected, duplicate or incomplete case $($test.ExpandedPath)"
        }
    }
    if ($missing.Count) { throw 'Incomplete qualification inventory.' }
}
