#Requires -Version 7.6
# Entry point for a separately reviewed native runner that owns this process's stdout.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$workflowHostObservation = $null
try {
    $arguments = @{}
    $approval = [ordered]@{
        workflowResourceId = $env:AZD_GUI_APPROVED_WORKFLOW_RESOURCE_ID
        hostname = $env:AZD_GUI_APPROVED_WORKFLOW_HOSTNAME
        objectId = $env:AZD_GUI_APPROVED_APPLICATION_OBJECT_ID
        clientId = $env:AZD_GUI_APPROVED_APPLICATION_CLIENT_ID
    }
    if (@($approval.Values | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }).Count -gt 0) {
        $arguments.NativeApplicationApproval = $approval
    }
    & (Join-Path $PSScriptRoot 'Post-Provision.ps1') -NativeWorkflowHostObservation ([ref] $workflowHostObservation) @arguments *> $null
    if ($null -ne $workflowHostObservation) {
        [Console]::Out.WriteLine(($workflowHostObservation | ConvertTo-Json -Compress))
    }
} catch {
    [Console]::Error.WriteLine('The azd-pim post-provision stage failed.')
    exit 1
}
