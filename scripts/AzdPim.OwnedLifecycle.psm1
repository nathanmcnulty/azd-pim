#Requires -Version 7.6
Set-StrictMode -Version Latest
$script:Active = $null

function ConvertTo-AzdPimBoundGuid {
    param([object] $Value)
    $id = [guid]::Empty
    if ($Value -isnot [string] -or -not [guid]::TryParseExact($Value, 'D', [ref] $id) -or $id -eq [guid]::Empty) {
        throw 'The owned PIM hook requires canonical nonempty identifiers.'
    }
    $id.ToString('D')
}

function Get-AzdPimOperatorBinding {
    param([object] $Transport, [string] $Tenant)
    $pair = $Transport.GetDelegatedOperators()
    $identity = foreach ($entry in @(@{ value = $pair.Graph; audience = 'https://graph.microsoft.com' },
            @{ value = $pair.Arm; audience = 'https://management.azure.com' })) {
        $operator = $entry.value
        if ($operator.Audience -cne $entry.audience -or $operator.AuthType -cne 'Delegated' -or
            (ConvertTo-AzdPimBoundGuid $operator.TenantId) -cne $Tenant -or
            $operator.HomeAccountId -isnot [string] -or $operator.HomeAccountId -cnotmatch '\A[a-zA-Z0-9_.-]{1,256}\z') {
            throw 'The owned PIM hook requires delegated Graph and ARM operators in the bound tenant.'
        }
        [ordered]@{
            tenantId = $Tenant
            subjectId = ConvertTo-AzdPimBoundGuid $operator.SubjectId
            clientId = ConvertTo-AzdPimBoundGuid $operator.ClientId
            homeAccountId = $operator.HomeAccountId
        }
    }
    if ($identity[0].subjectId -cne $identity[1].subjectId -or
        $identity[0].homeAccountId -cne $identity[1].homeAccountId) {
        throw 'Graph and ARM do not represent the same bound PIM operator.'
    }
    # The Graph SDK and Azure CLI use different clients. Pin both observations
    # for this hook so the authority check still rejects subsequent changes.
    $binding = $identity[0]
    $binding.armClientId = $identity[1].clientId
    $binding
}

function Assert-AzdPimLifecycleAuthority {
    param([string] $Action)
    $active = $script:Active
    $observed = Get-AzdPimOperatorBinding $active.Transport $active.Binding.tenantId
    if (($observed | ConvertTo-Json -Compress) -cne ($active.Binding.operator | ConvertTo-Json -Compress)) {
        throw 'The owned PIM operator changed during the hook.'
    }
    $authorized = $active.Transport.CheckAuthority($active.BindingJson, $active.Phase, $Action)
    if ($authorized -isnot [bool] -or -not $authorized) { throw 'The owned PIM hook authority is unavailable.' }
}

function Approve-AzdPimLifecyclePlan {
    param([Parameter(Mandatory)] [object] $Plan)
    Assert-AzdPimLifecycleAuthority 'approvePlan'
    if ($Plan.tenantId -cne $script:Active.Binding.tenantId) { throw 'The PIM plan tenant changed.' }
    # The host matches the reviewed plan and stage/operation generation and
    # atomically consumes its apply approval at postprovision. The independent
    # ARM target/managed-identity readback belongs to the host's approval record.
    $reviewedPlan = [ordered]@{}
    foreach ($property in $Plan.PSObject.Properties) {
        if ($property.Name -cne 'generatedAt') { $reviewedPlan[$property.Name] = $property.Value }
    }
    $accepted = $script:Active.Transport.ApprovePlan(
        $script:Active.BindingJson, $script:Active.Phase, ($reviewedPlan | ConvertTo-Json -Depth 100 -Compress))
    if ($accepted -isnot [bool] -or -not $accepted) { throw 'The owned PIM plan was not approved.' }
    $script:Active.PlanApproved = $true
}

function Assert-AzdPimLifecycleWrite {
    if ($script:Active.Phase -cne 'postprovision' -or -not $script:Active.PlanApproved) {
        throw 'The owned PIM hook has no approved application phase.'
    }
}

function Invoke-AzdPimLifecycleGraph {
    param([string] $Method, [string] $Uri, [object] $Body, [bool] $AllowNotFound)
    if ($Method -cnotin @('GET', 'POST', 'PATCH', 'DELETE') -or
        $Uri -cnotmatch '\Ahttps://graph\.microsoft\.com/(?:v1\.0|beta)/[^#\x00-\x1f\\]+\z' -or
        ($Method -ceq 'GET' -and $null -ne $Body)) { throw 'Invalid owned PIM Graph request.' }
    if ($Method -cne 'GET') { Assert-AzdPimLifecycleWrite }
    Assert-AzdPimLifecycleAuthority $(if ($Method -ceq 'GET') { 'readGraph' } else { 'writeGraph' })
    $json = if ($null -ne $Body) { $Body | ConvertTo-Json -Depth 100 -Compress }
    # The host owns route, body and pagination allowlists and implements the
    # optional 404 result. Failures propagate without an SDK retry or fallback.
    $response = $script:Active.Transport.RequestGraph($Method, $Uri, $json, $AllowNotFound)
    if ($null -eq $response -and $AllowNotFound) { return $null }
    if ($response -isnot [string] -or $response.Length -gt 4MB) { throw 'Invalid owned PIM Graph response.' }
    $response | ConvertFrom-Json -Depth 100
}

function Invoke-AzdPimLifecycleArm {
    param([string] $Method, [string] $Uri, [object] $Body)
    $active = $script:Active
    if ($active.Phase -cne 'postprovision') { throw 'The ARM workflow is available only after provisioning.' }
    $resource = $active.Binding.workflowResourceId
    $workflowUri = "https://management.azure.com${resource}?api-version=2019-05-01"
    $callbackUri = "https://management.azure.com${resource}/triggers/manual/listCallbackUrl?api-version=2019-05-01"
    if ($Method -ceq 'GET' -and $Uri -ieq $workflowUri -and $null -eq $Body) {
        Assert-AzdPimLifecycleAuthority 'readWorkflow'
        $response = $active.Transport.ReadWorkflow($active.BindingJson)
        if ($response.id -ine $resource -or
            (ConvertTo-AzdPimBoundGuid $response.identity.principalId) -cne $active.Binding.workflowPrincipalId) {
            throw 'The owned ARM workflow identity changed.'
        }
        return $response
    }
    if ($Method -ceq 'POST' -and $Uri -ieq $callbackUri -and $null -eq $Body) {
        Assert-AzdPimLifecycleAuthority 'readManualCallback'
        if ($null -ne $active.Callback) { return [pscustomobject]@{ value = $active.Callback } }
        $callback = $active.Transport.ReadManualCallback($active.BindingJson)
        $parsed = $null
        if ($callback -isnot [string] -or $callback.Length -gt 2048 -or
            -not [uri]::TryCreate($callback, [UriKind]::Absolute, [ref] $parsed) -or
            $parsed.Scheme -cne 'https' -or -not $parsed.IsDefaultPort -or $parsed.UserInfo -or $parsed.Fragment -or
            $parsed.HostNameType -ne [UriHostNameType]::Dns -or
            $parsed.Query -cnotmatch '\A\?api-version=[0-9]{4}-[0-9]{2}-[0-9]{2}\z') {
            throw 'The owned ARM callback must be a projected HTTPS URL without a signature.'
        }
        $active.Callback = $callback
        return [pscustomobject]@{ value = $callback }
    }
    if ($Method -ceq 'PUT' -and $Uri -ieq $workflowUri -and $null -ne $Body) {
        Assert-AzdPimLifecycleWrite
        Assert-AzdPimLifecycleAuthority 'updateWorkflowOAuth'
        $active.Transport.UpdateWorkflowOAuth($active.BindingJson, ($Body | ConvertTo-Json -Depth 100 -Compress))
        return
    }
    throw 'The owned PIM ARM request is outside the bound workflow contract.'
}

function Set-AzdPimLifecycleOutput {
    param([string] $Name, [string] $Value)
    Assert-AzdPimLifecycleWrite
    if ($Name -cnotin @('AZD_PIM_REVOCATION_APPLICATION_OBJECT_ID', 'AZD_PIM_REVOCATION_APPLICATION_CLIENT_ID',
            'AZD_PIM_REVOCATION_CUSTOM_EXTENSION_ID', 'AZD_PIM_REVOCATION_PRE_APPROVAL_CUSTOM_EXTENSION_ID',
            'AZD_PIM_REVOCATION_POST_APPROVAL_CUSTOM_EXTENSION_ID')) { throw 'The owned hook output is not registered.' }
    $id = ConvertTo-AzdPimBoundGuid $Value
    Assert-AzdPimLifecycleAuthority 'persistOutput'
    $written = $script:Active.Transport.PersistOutput($script:Active.BindingJson, $Name, $id)
    if ($written -isnot [bool] -or -not $written) { throw 'The owned PIM output was not persisted.' }
}

function Invoke-AzdPimOwnedLifecycle {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [object] $Transport,
        [Parameter(Mandatory)] [ValidateSet('preprovision', 'postprovision')] [string] $Phase,
        [Parameter(Mandatory)] [scriptblock] $Action
    )
    if ($null -ne $script:Active) { throw 'An owned PIM lifecycle hook is already running.' }
    $binding = $Transport.GetTarget()
    $tenant = ConvertTo-AzdPimBoundGuid $binding.TenantId
    $subscription = ConvertTo-AzdPimBoundGuid $binding.SubscriptionId
    $group = $binding.ResourceGroup
    $environment = $binding.EnvironmentName
    $name = $binding.WorkflowName
    $generation = $binding.Generation
    if (($generation -isnot [int] -and $generation -isnot [long]) -or $generation -lt 1 -or
        $group -isnot [string] -or $group -cnotmatch '\A[a-zA-Z0-9_().-]{0,89}[a-zA-Z0-9_()-]\z' -or
        $environment -isnot [string] -or $environment -cnotmatch '\A[a-zA-Z0-9][a-zA-Z0-9_-]{0,62}\z' -or
        $name -isnot [string] -or $name -cnotmatch '\A[a-zA-Z0-9][a-zA-Z0-9_-]{0,79}\z') {
        throw 'The owned PIM deployment target is invalid.'
    }
    $resource = "/subscriptions/$subscription/resourceGroups/$group/providers/Microsoft.Logic/workflows/$name"
    $deployment = if ($Phase -ceq 'postprovision') {
        if ($binding.DeploymentName -isnot [string] -or $binding.DeploymentName -cnotmatch '\A[a-zA-Z0-9_.()-]{1,64}\z' -or
            $binding.DeploymentName -in @('.', '..')) { throw 'The owned PIM deployment name is invalid.' }
        "/subscriptions/$subscription/resourceGroups/$group/providers/Microsoft.Resources/deployments/$($binding.DeploymentName)"
    }
    $context = [ordered]@{
        version = 1
        operationId = ConvertTo-AzdPimBoundGuid $binding.OperationId
        approvalId = ConvertTo-AzdPimBoundGuid $binding.ApprovalId
        tenantId = $tenant
        subscriptionId = $subscription
        resourceGroup = $group
        environmentName = $environment
        generation = $generation
        deploymentResourceId = $deployment
        workflowResourceId = $resource
        workflowPrincipalId = if ($Phase -ceq 'postprovision') { ConvertTo-AzdPimBoundGuid $binding.WorkflowPrincipalId }
        operator = Get-AzdPimOperatorBinding $Transport $tenant
    }

    # The owned branch accepts the host's deliberately narrow configuration
    # rather than reading a CLI environment, default account, or process state.
    $values = [ordered]@{
        AZURE_ENV_NAME = $environment
        AZURE_TENANT_ID = $tenant
        AZURE_SUBSCRIPTION_ID = $subscription
        AZURE_RESOURCE_GROUP = $group
        AZD_PIM_MODE = 'enforced'
        AZD_PIM_ENABLE_SESSION_REVOCATION = 'true'
        AZD_PIM_NOTIFICATION_MODE = 'none'
    }
    $allowed = @('AZD_PIM_PRIVILEGED_ROLE_IDS', 'AZD_PIM_LESS_PRIVILEGED_ROLE_IDS',
        'AZD_PIM_PRIVILEGED_AUTH_PROFILE', 'AZD_PIM_LESS_PRIVILEGED_AUTH_PROFILE',
        'AZD_PIM_PRIVILEGED_DEVICE_REQUIREMENT', 'AZD_PIM_LESS_PRIVILEGED_DEVICE_REQUIREMENT',
        'AZD_PIM_REVOCATION_APPLICATION_OBJECT_ID', 'AZD_PIM_REVOCATION_APPLICATION_CLIENT_ID')
    if ($binding.Inputs -isnot [Collections.IDictionary]) { throw 'Owned PIM inputs are required.' }
    foreach ($key in $binding.Inputs.Keys) {
        $value = $binding.Inputs[$key]
        if ($key -cnotin $allowed -or $value -isnot [string] -or $value.Length -gt 4096 -or $value -match '[\x00-\x1f]') {
            throw 'Invalid owned PIM input.'
        }
        $values[$key] = $value
    }
    foreach ($key in @('AZD_PIM_REVOCATION_APPLICATION_OBJECT_ID', 'AZD_PIM_REVOCATION_APPLICATION_CLIENT_ID')) {
        $values[$key] = ConvertTo-AzdPimBoundGuid $values[$key]
    }
    if ($Phase -ceq 'postprovision') {
        $values.AZD_PIM_REVOCATION_LOGIC_APP_RESOURCE_ID = $resource
        $values.AZD_PIM_REVOCATION_LOGIC_APP_PRINCIPAL_ID = $context.workflowPrincipalId
    }
    $context.inputs = [ordered]@{}
    foreach ($key in @($allowed | Sort-Object)) {
        if ($values.Contains($key)) { $context.inputs[$key] = $values[$key] }
    }
    $before = [ordered]@{}
    foreach ($key in [Environment]::GetEnvironmentVariables().Keys) {
        if ($key -like 'AZD_PIM_*' -or $values.Contains($key)) {
            $before[$key] = [Environment]::GetEnvironmentVariable($key)
        }
    }
    try {
        $script:Active = @{
            Transport = $Transport; Binding = $context; BindingJson = ($context | ConvertTo-Json -Depth 8 -Compress)
            Phase = $Phase; PlanApproved = $false; Callback = $null
        }
        Assert-AzdPimLifecycleAuthority 'begin'
        if ($Phase -ceq 'postprovision') {
            Assert-AzdPimLifecycleAuthority 'verifyDeployment'
            Invoke-AzdPimLifecycleArm GET "https://management.azure.com${resource}?api-version=2019-05-01" $null | Out-Null
            Invoke-AzdPimLifecycleArm POST "https://management.azure.com${resource}/triggers/manual/listCallbackUrl?api-version=2019-05-01" $null | Out-Null
        }
        foreach ($key in $before.Keys) { [Environment]::SetEnvironmentVariable($key, $null) }
        foreach ($key in $values.Keys) { [Environment]::SetEnvironmentVariable($key, $values[$key]) }
        & $Action @{
            TenantId = $tenant
            Graph = ${function:Invoke-AzdPimLifecycleGraph}
            Arm = ${function:Invoke-AzdPimLifecycleArm}
            Persist = ${function:Set-AzdPimLifecycleOutput}
            Approve = ${function:Approve-AzdPimLifecyclePlan}
        }
    } finally {
        foreach ($key in @(($values.Keys + $before.Keys) | Sort-Object -Unique)) {
            [Environment]::SetEnvironmentVariable($key, $before[$key])
        }
        $script:Active = $null
    }
}

Export-ModuleMember -Function Invoke-AzdPimOwnedLifecycle
