#Requires -Version 7.6
# Entry point for a separately reviewed native runner that owns this process's stdout.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$workflowHostObservation = $null
try {
    # Snapshot the runner's authority before azd can replace process variables.
    $approval = [System.Collections.Generic.Dictionary[string,string]]::new()
    $approval['projectRoot'] = $env:AZD_GUI_APPROVED_PROJECT_ROOT
    $approval['environment'] = $env:AZD_GUI_APPROVED_ENVIRONMENT
    $approval['expectedStateSha256'] = $env:AZD_GUI_APPROVED_STATE_SHA256
    $approval['tenantId'] = $env:AZD_GUI_APPROVED_TENANT_ID
    $approval['subscriptionId'] = $env:AZD_GUI_APPROVED_SUBSCRIPTION_ID
    $approval['operatorAccount'] = $env:AZD_GUI_APPROVED_OPERATOR_ACCOUNT
    $approval['workflowPrincipalId'] = $env:AZD_GUI_APPROVED_WORKFLOW_PRINCIPAL_ID
    $approval['workflowResourceId'] = $env:AZD_GUI_APPROVED_WORKFLOW_RESOURCE_ID
    $approval['hostname'] = $env:AZD_GUI_APPROVED_WORKFLOW_HOSTNAME
    $approval['objectId'] = $env:AZD_GUI_APPROVED_APPLICATION_OBJECT_ID
    $approval['clientId'] = $env:AZD_GUI_APPROVED_APPLICATION_CLIENT_ID
    foreach ($value in $approval.Values) {
        if ([string]::IsNullOrWhiteSpace($value)) { throw 'Incomplete native approval.' }
    }
    $snapshot = [System.Collections.ObjectModel.ReadOnlyDictionary[string,string]]::new($approval)
    # Require the actual deployment outputs, even if inherited values match.
    Remove-Item Env:AZURE_ENV_NAME,Env:AZD_PIM_REVOCATION_LOGIC_APP_PRINCIPAL_ID -ErrorAction SilentlyContinue
    & (Join-Path $PSScriptRoot 'Post-Provision.ps1') -NativeWorkflowHostObservation ([ref] $workflowHostObservation) `
        -NativeApplicationApproval $snapshot *> $null
    if ($null -ne $workflowHostObservation) {
        [Console]::Out.WriteLine(($workflowHostObservation | ConvertTo-Json -Compress))
    }
} catch {
    [Console]::Error.WriteLine('The azd-pim post-provision stage failed.')
    exit 1
}
