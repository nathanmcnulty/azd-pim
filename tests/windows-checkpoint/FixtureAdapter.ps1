#Requires -Version 7.6
# Appended only to the disposable Common module by the Windows tests.
# The candidate assembly must already be loaded by the offline test process.
function Open-AzdPimCheckpoint {
    param([Parameter(Mandatory)] [System.Collections.IDictionary] $Approval)
    if (-not $IsWindows -or $null -ne $env:AZD_PIM_STATE_PATH -or
        $Approval.projectRoot -isnot [string] -or
        $Approval.expectedStateSha256 -cnotmatch '\A(?:absent|[a-f0-9]{64})\z') {
        throw 'Unsupported or untrusted Windows fixture location.'
    }
    [AzdPim.WindowsCheckpoint]::new($Approval.projectRoot, $Approval.environment, $Approval.expectedStateSha256)
}

function Open-AzdPimStandaloneCheckpoint {
    param([Parameter(Mandatory)] [string] $Path, [bool] $ExplicitOwnership)
    # No fallback writer or override in this isolated profile.
    $project = [IO.Path]::GetDirectoryName($PSScriptRoot)
    $name = if ($env:AZURE_ENV_NAME) { $env:AZURE_ENV_NAME } else { 'default' }
    $canonical = [IO.Path]::Combine($project, '.azure', $name, 'azd-pim-state.json')
    if (-not $IsWindows -or $null -ne $env:AZD_PIM_STATE_PATH -or -not $canonical.Equals($Path)) {
        throw 'Unsupported standalone fixture destination.'
    }
    [AzdPim.WindowsCheckpoint]::OpenStandalone($project, $name, $ExplicitOwnership)
}
Export-ModuleMember -Function Open-AzdPimCheckpoint
