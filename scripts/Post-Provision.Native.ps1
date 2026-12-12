#Requires -Version 7.6
# Entry point for a separately reviewed native runner that owns this process's stdout.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$workflowHostObservation = $null
try {
    $arguments = @{}
    # Snapshot the runner's authority before azd can replace process variables.
    $approval = [System.Collections.Generic.Dictionary[string,string]]::new()
    $approval['tenantId'] = $env:AZD_GUI_APPROVED_TENANT_ID
    $approval['subscriptionId'] = $env:AZD_GUI_APPROVED_SUBSCRIPTION_ID
    $approval['operatorAccount'] = $env:AZD_GUI_APPROVED_OPERATOR_ACCOUNT
    $approval['workflowPrincipalId'] = $env:AZD_GUI_APPROVED_WORKFLOW_PRINCIPAL_ID
    $approval['workflowResourceId'] = $env:AZD_GUI_APPROVED_WORKFLOW_RESOURCE_ID
    $approval['hostname'] = $env:AZD_GUI_APPROVED_WORKFLOW_HOSTNAME
    $approval['objectId'] = $env:AZD_GUI_APPROVED_APPLICATION_OBJECT_ID
    $approval['clientId'] = $env:AZD_GUI_APPROVED_APPLICATION_CLIENT_ID
    if (Test-Path Env:AZD_GUI_APPROVED_*) {
        foreach ($value in $approval.Values) {
            if ([string]::IsNullOrWhiteSpace($value)) { throw 'Incomplete native approval.' }
        }
        $arguments.NativeApplicationApproval = [System.Collections.ObjectModel.ReadOnlyDictionary[string,string]]::new($approval)
        # Require the actual deployment output, even if an inherited value matches.
        Remove-Item Env:AZD_PIM_REVOCATION_LOGIC_APP_PRINCIPAL_ID -ErrorAction SilentlyContinue
    }
    & (Join-Path $PSScriptRoot 'Post-Provision.ps1') -NativeWorkflowHostObservation ([ref] $workflowHostObservation) @arguments *> $null
    if ($null -ne $workflowHostObservation) {
        [Console]::Out.WriteLine(($workflowHostObservation | ConvertTo-Json -Compress))
    }
} catch {
    [Console]::Error.WriteLine('The azd-pim post-provision stage failed.')
    exit 1
}
