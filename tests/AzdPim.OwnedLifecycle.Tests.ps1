#Requires -Version 7.6
BeforeAll {
    $fixtureRoot = Join-Path $TestDrive 'pim-hook'
    New-Item -ItemType Directory -Path $fixtureRoot | Out-Null
    Copy-Item (Join-Path $PSScriptRoot '../scripts') -Destination $fixtureRoot -Recurse
    $scripts = Join-Path $fixtureRoot 'scripts'
    $pre = Join-Path $scripts 'Pre-Provision.ps1'
    $post = Join-Path $scripts 'Post-Provision.ps1'
    $native = Join-Path $scripts 'Post-Provision.Native.ps1'
    $responses = Get-Content -Raw (Join-Path $PSScriptRoot 'fixtures/owned-lifecycle-graph.json') | ConvertFrom-Json -AsHashtable

    function global:az { throw 'ambient Azure CLI was reached' }
    function global:azd { throw 'ambient azd was reached' }
    function global:Get-MgContext { throw 'ambient Graph SDK was reached' }

    function New-FakeLifecycleTransport {
        $transport = [pscustomobject]@{
            Tenant = '11111111-1111-4111-8111-111111111111'
            Subscription = '22222222-2222-4222-8222-222222222222'
            Subject = '33333333-3333-4333-8333-333333333333'
            Client = '44444444-4444-4444-8444-444444444444'
            Principal = '55555555-5555-4555-8555-555555555555'
            AppObject = '66666666-6666-4666-8666-666666666666'
            AppClient = '77777777-7777-4777-8777-777777777777'
            Calls = [Collections.Generic.List[string]]::new()
            Extensions = @{}
            ApprovedPlan = $null
            Applied = $false
            Responses = $responses
            Scenario = 'exact'
        }
        $transport | Add-Member ScriptMethod GetTarget {
            @{
                TenantId = $this.Tenant; SubscriptionId = $this.Subscription; ResourceGroup = 'rg-fixture'
                EnvironmentName = 'dev'; WorkflowName = 'pim-revoke-fixture'; WorkflowPrincipalId = $this.Principal
                DeploymentName = 'fixture-ci'; Generation = 8
                OperationId = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa'
                ApprovalId = 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb'
                Inputs = @{
                    AZD_PIM_PRIVILEGED_ROLE_IDS = $this.Subject
                    AZD_PIM_REVOCATION_APPLICATION_OBJECT_ID = $this.AppObject
                    AZD_PIM_REVOCATION_APPLICATION_CLIENT_ID = $this.AppClient
                }
            }
        }
        $transport | Add-Member ScriptMethod GetDelegatedOperators {
            $graph = @{ TenantId = $this.Tenant; ClientId = $this.Client; SubjectId = $this.Subject
                HomeAccountId = 'fixture.home'; AuthType = 'Delegated'; Audience = 'https://graph.microsoft.com' }
            $arm = $graph.Clone()
            $arm.Audience = 'https://management.azure.com'
            if ($this.Scenario -eq 'wrong-user') { $arm.SubjectId = $this.AppObject }
            $arm.ClientId = '04b07795-8ddb-461a-bbee-02f9e1bf7b46'
            if ($this.Scenario -eq 'client-changed' -and $this.Calls.Contains('preprovision:begin')) { $arm.ClientId = $this.AppObject }
            if ($this.Scenario -eq 'wrong-home') { $arm.HomeAccountId = 'other.home' }
            if ($this.Scenario -eq 'wrong-tenant') { $arm.TenantId = $this.AppObject }
            if ($this.Scenario -eq 'wrong-audience') { $arm.Audience = $graph.Audience }
            if ($this.Scenario -eq 'app-only') { $arm.AuthType = 'AppOnly' }
            if ($this.Scenario -eq 'user-changed' -and $this.Calls.Contains('preprovision:begin')) {
                $graph.SubjectId = $arm.SubjectId = $this.AppObject
            }
            @{ Graph = $graph; Arm = $arm }
        }
        $transport | Add-Member ScriptMethod CheckAuthority {
            param($json, $phase, $action)
            $binding = $json | ConvertFrom-Json
            $resource = "/subscriptions/$($this.Subscription)/resourceGroups/rg-fixture/providers/Microsoft.Logic/workflows/pim-revoke-fixture"
            if ($binding.workflowResourceId -cne $resource -or $binding.generation -ne 8 -or
                $binding.operator.subjectId -cne $this.Subject -or $binding.operator.clientId -cne $this.Client -or
                $binding.operator.armClientId -cne '04b07795-8ddb-461a-bbee-02f9e1bf7b46' -or
                $binding.environmentName -cne 'dev' -or
                $binding.inputs.AZD_PIM_REVOCATION_APPLICATION_OBJECT_ID -cne $this.AppObject) { throw 'wrong binding DTO' }
            if ($phase -ceq 'postprovision' -and ($binding.workflowPrincipalId -cne $this.Principal -or
                $binding.deploymentResourceId -cne "/subscriptions/$($this.Subscription)/resourceGroups/rg-fixture/providers/Microsoft.Resources/deployments/fixture-ci")) {
                throw 'wrong postprovision binding DTO'
            }
            $this.Calls.Add("${phase}:$action")
            if ($action -eq 'verifyDeployment' -and $this.Scenario -eq 'wrong-deployment') { return $false }
            if ($action -eq 'writeGraph' -and $this.Scenario -eq 'revoked') { return $false }
            return $true
        }
        $transport | Add-Member ScriptMethod ApprovePlan {
            param($json, $phase, $planJson)
            $plan = $planJson | ConvertFrom-Json
            if ($plan.PSObject.Properties['generatedAt'] -or $plan.tenantId -cne $this.Tenant -or
                $plan.mode -cne 'enforced' -or @($plan.tiers.privileged.roles.id) -cne $this.Subject) {
                throw 'wrong reviewed plan'
            }
            if ($phase -ceq 'preprovision') {
                $this.ApprovedPlan = $planJson
                return $true
            }
            if (-not $this.ApprovedPlan -or $this.Applied -or $this.Scenario -eq 'changed-plan') { return $false }
            # Some legacy PIM hashtables serialize in process-specific order.
            # Compare the selected roles and exact policy plan via the host's
            # application-specific semantic comparison in production.
            $prior = $this.ApprovedPlan | ConvertFrom-Json
            if ($prior.tiers.privileged.roleRules[0].policyId -cne $plan.tiers.privileged.roleRules[0].policyId) { return $false }
            $this.Applied = $true
            return $true
        }
        $transport | Add-Member ScriptMethod RequestGraph {
            param($method, $uri, $json, $allowNotFound)
            $this.Calls.Add("Graph:${method}:$uri")
            if ($this.Scenario -eq 'graph-failure') { throw 'fixture owned Graph failure' }
            if ($method -eq 'GET' -and $this.Responses.Contains($uri)) {
                return ($this.Responses[$uri] | ConvertTo-Json -Depth 20 -Compress)
            }
            if ($method -ne 'GET' -and -not $this.Applied) { throw 'unapproved Graph write was invoked' }
            if ($uri -like '*/applications/*') {
                if ($method -cne 'GET' -or $uri -notlike "*/$($this.AppObject)?*") { throw 'unexpected app modification' }
                return (@{ id=$this.AppObject; appId=$this.AppClient; displayName='azd-pim dev - Session Revocation'
                    signInAudience='AzureADMyOrg'; identifierUris=@("api://example.logic.azure.com/$($this.AppClient)")
                    api=@{ requestedAccessTokenVersion=2 } } | ConvertTo-Json -Depth 5 -Compress)
            }
            if ($method -eq 'GET' -and $uri -like "*/servicePrincipals?*'$($this.AppClient)'") {
                return '{"value":[{"id":"88888888-8888-4888-8888-888888888888"}]}'
            }
            if ($method -eq 'GET' -and $uri -like "*/servicePrincipals?*'00000003-0000-0000-c000-000000000000'") {
                return '{"value":[{"id":"88888888-8888-4888-8888-888888888888","appRoles":[{"id":"99999999-9999-4999-8999-999999999999","value":"User.RevokeSessions.All","allowedMemberTypes":["Application"]}]}]}'
            }
            if ($uri -like "*/servicePrincipals/$($this.Principal)/appRoleAssignments") {
                if ($method -eq 'GET') { return '{"value":[]}' }
                if ($method -eq 'POST') { return '{}' }
            }
            if ($uri -like '*/privilegedAccess/customExtensions*') {
                if ($method -eq 'POST') {
                    $extension = $json | ConvertFrom-Json
                    $this.Extensions[$extension.id] = $json
                    return '{}'
                }
                if ($method -eq 'GET') {
                    $id = $uri.Split('/')[-1]
                    if ($id -eq 'customExtensions') { return '{"value":[]}' }
                    return $this.Extensions[$id]
                }
            }
            if ($method -eq 'POST' -and $uri -like '*/conditionalAccess/policies') { return '{"id":"aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"}' }
            if ($method -eq 'PATCH' -and $uri -like '*/authenticationContextClassReferences/c*') { return '{}' }
            if ($method -eq 'GET' -and $uri -like '*/roleManagementPolicies/fixture-policy?*') { return '{"id":"fixture-policy","displayName":"Fixture policy","description":"Synthetic","isOrganizationDefault":false,"scopeId":"/","scopeType":"DirectoryRole","rules":[{"id":"Approval_EndUser_Assignment","setting":{"isApprovalRequired":false}}]}' }
            if ($method -eq 'PATCH' -and $uri -like '*/roleManagementPolicies/fixture-policy*') { return '{}' }
            throw "Unexpected Graph fixture route: $method $uri"
        }
        $transport | Add-Member ScriptMethod ReadWorkflow {
            param($json)
            $this.Calls.Add('ARM:workflow')
            $binding = $json | ConvertFrom-Json
            $principal = if ($this.Scenario -eq 'wrong-principal') { $this.AppObject } else { $this.Principal }
            [pscustomobject]@{ id = $binding.workflowResourceId; identity = @{ principalId = $principal }
                location = 'fixture'; tags = @{}; properties = @{ definition = @{ triggers = @{ manual = @{} } }; parameters = @{} } }
        }
        $transport | Add-Member ScriptMethod ReadManualCallback {
            param($json)
            $this.Calls.Add('ARM:callback')
            if ($this.Scenario -eq 'signed-callback') { return 'https://example.logic.azure.com/workflows/fixture?api-version=2016-10-01&sig=fixture' }
            return 'https://example.logic.azure.com/workflows/fixture?api-version=2016-10-01'
        }
        $transport | Add-Member ScriptMethod UpdateWorkflowOAuth {
            param($json, $body)
            $this.Calls.Add('ARM:update')
            $projected = $body | ConvertFrom-Json
            if ($projected.properties.accessControl.triggers.sasAuthenticationPolicy.state -cne 'Disabled') {
                throw 'SAS must be disabled'
            }
        }
        $transport | Add-Member ScriptMethod PersistOutput {
            param($json, $name, $value)
            $this.Calls.Add("Output:$name")
            return $true
        }
        $transport
    }
}
AfterAll {
    Get-Module AzdPim.* -All | Where-Object { $_.Path.StartsWith($scripts + [IO.Path]::DirectorySeparatorChar) } |
        Remove-Module -Force
    Remove-Item Function:az, Function:azd, Function:Get-MgContext -ErrorAction SilentlyContinue
}

Describe 'Owned PIM hook lifecycle' {
    BeforeEach {
        Remove-Item (Join-Path $fixtureRoot 'reports'), (Join-Path $fixtureRoot '.azure') -Recurse -Force -ErrorAction SilentlyContinue
        $transport = New-FakeLifecycleTransport
    }

    It 'runs exact preprovision and native postprovision with one approved owned transport' {
        & $pre -OwnedLifecycleTransport $transport
        $transport.Calls | Should -Contain 'preprovision:approvePlan'
        $transport.Calls | Should -Not -Contain 'preprovision:writeGraph'
        $previous = [Console]::Out
        $capture = [IO.StringWriter]::new()
        try {
            [Console]::SetOut($capture)
            & $native -OwnedLifecycleTransport $transport
        } finally { [Console]::SetOut($previous) }
        $capture.ToString().Trim() | Should -Be '{"workflowResourceId":"/subscriptions/22222222-2222-4222-8222-222222222222/resourcegroups/rg-fixture/providers/microsoft.logic/workflows/pim-revoke-fixture","hostname":"example.logic.azure.com"}'
        $transport.Calls | Should -Contain 'postprovision:verifyDeployment'
        $transport.Calls | Should -Contain 'postprovision:writeGraph'
        @($transport.Calls | Where-Object { $_ -ceq 'ARM:callback' }).Count | Should -Be 1
        @($transport.Calls | Where-Object { $_ -ceq 'ARM:update' }).Count | Should -Be 1
        @($transport.Calls | Where-Object { $_ -like 'Output:*' }).Count | Should -Be 5
        (Test-Path (Join-Path $fixtureRoot '.azure/dev/azd-pim-state.json')) | Should -BeTrue
    }

    It 'accepts Graph PowerShell and Azure CLI clients for the same approved operator' {
        $transport.Client = '14d82eec-204b-4c2f-b7e8-296a70dab67e'
        { & $pre -OwnedLifecycleTransport $transport } | Should -Not -Throw
        $transport.Calls | Should -Contain 'preprovision:begin'
    }

    It 'rejects a mismatched operator before requests (<Scenario>)' -ForEach @(
        @{ Scenario='wrong-user' }, @{ Scenario='wrong-home' },
        @{ Scenario='wrong-tenant' }, @{ Scenario='wrong-audience' }, @{ Scenario='app-only' }
    ) {
        $transport.Scenario = $Scenario
        { & $pre -OwnedLifecycleTransport $transport } | Should -Throw
        $transport.Calls.Count | Should -Be 0
    }

    It 'rejects a changed or unapproved binding before any transport write (<Scenario>)' -ForEach @(
        @{ Scenario='wrong-deployment' }, @{ Scenario='wrong-principal' }, @{ Scenario='changed-plan' }, @{ Scenario='revoked' }
    ) {
        & $pre -OwnedLifecycleTransport $transport
        $transport.Scenario = $Scenario
        { & $post -OwnedLifecycleTransport $transport } | Should -Throw
        @($transport.Calls | Where-Object { $_ -match '^Graph:(PATCH|POST|DELETE):|^ARM:update$|^Output:' }).Count | Should -Be 0
    }

    It 'rejects an identity change between hook entry and the first Graph request (<_>)' -ForEach @('user-changed', 'client-changed') {
        $transport.Scenario = $_
        { & $pre -OwnedLifecycleTransport $transport } | Should -Throw
        $transport.Calls.Count | Should -Be 1
        $transport.Calls[0] | Should -Be 'preprovision:begin'
    }

    It 'never falls back or retries the failed owned Graph call' {
        $transport.Scenario = 'graph-failure'
        { & $pre -OwnedLifecycleTransport $transport } | Should -Throw
        @($transport.Calls | Where-Object { $_ -like 'Graph:*' }).Count | Should -Be 1
    }

    It 'refuses a signed callback projection before workflow mutation' {
        & $pre -OwnedLifecycleTransport $transport
        $transport.Scenario = 'signed-callback'
        { & $post -OwnedLifecycleTransport $transport } | Should -Throw
        $transport.Calls | Should -Contain 'ARM:callback'
        $transport.Calls | Should -Not -Contain 'ARM:update'
        @($transport.Calls | Where-Object { $_ -match '^Graph:(PATCH|POST|DELETE):|^Output:' }).Count | Should -Be 0
    }
}
