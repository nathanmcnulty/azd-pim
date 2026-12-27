#Requires -Version 7.6
Describe 'Standalone PIM interactive enforcement review' {
    BeforeAll {
        $root = Join-Path $TestDrive 'project'
        New-Item -ItemType Directory $root | Out-Null
        Copy-Item -LiteralPath (Join-Path $PSScriptRoot '../scripts') -Destination $root -Recurse
        $scripts = Join-Path $root 'scripts'
        foreach ($module in 'AzdPim.Common', 'AzdPim.Graph', 'AzdPim.Authentication') {
            Import-Module (Join-Path $scripts "$module.psm1") -Force
        }
        $pre = Join-Path $scripts 'Pre-Provision.ps1'
        $post = Join-Path $scripts 'Post-Provision.ps1'
    }

    BeforeEach {
        $prior = @{}
        $settings = @{
            AZURE_ENV_NAME = 'test-' + [guid]::NewGuid().ToString('N')
            AZURE_SUBSCRIPTION_ID = '22222222-2222-4222-8222-222222222222'
            AZD_PIM_MODE = 'enforced'
            AZD_PIM_CONFIRM_ENFORCED = $null
            AZD_PIM_PRIVILEGED_ROLE_SCOPE = 'selected'
            AZD_PIM_PRIVILEGED_ROLE_IDS = '33333333-3333-4333-8333-333333333333'
        }
        foreach ($key in $settings.Keys) {
            $prior[$key] = [Environment]::GetEnvironmentVariable($key)
            [Environment]::SetEnvironmentVariable($key, $settings[$key])
        }
        Mock Import-Module {}
        Mock Import-AzdEnvironment {}
        Mock Test-AzdPimInteractiveSetup { $true }
        Mock Get-AzdPimAzureOperatorContext { [pscustomobject]@{ tenantId = '11111111-1111-4111-8111-111111111111'; account = 'fixture@example.invalid' } }
        Mock Connect-AzdPimConfiguredGraph {}
        Mock Get-AzdPimConfiguration {
            [pscustomobject]@{
                Mode = $env:AZD_PIM_MODE; NotificationMode = 'none'; EnableSessionRevocation = $false
                PrivilegedRoleScope = 'selected'; LessPrivilegedRoleScope = 'selected'
                ConfirmAllPrivilegedRoles = $false; ConfirmAllLessPrivilegedRoles = $false
            }
        }
        Mock Get-AzdPimState {}
        Mock Save-AzdPimState {}
        Mock Get-AzdPimPortalLinks { [pscustomobject]@{} }
        Mock New-AzdPimDeploymentReceipt { [pscustomobject]@{} }
        Mock New-AzdPimPlan {
            $role = [pscustomobject]@{ id = $env:AZD_PIM_PRIVILEGED_ROLE_IDS; displayName = 'Synthetic role'; isPrivileged = $true }
            [pscustomobject]@{
                tenantId = '11111111-1111-4111-8111-111111111111'; generatedAt = [guid]::NewGuid()
                mode = $Configuration.Mode; warnings = @(); configuration = $Configuration
                tiers = @{
                    privileged = @{ roles = @($role); roleRules = @(@{ role = $role; policyId = 'fixture-policy' }) }
                    lessPrivileged = @{ roles = @(); roleRules = @() }
                }
            }
        }
        Mock Read-Host { '11111111-1111-4111-8111-111111111111' }
        Mock Invoke-AzdPimApply { [pscustomobject]@{ contexts = @{}; conditionalAccessPolicies = @{} } }
    }

    AfterEach {
        foreach ($key in $prior.Keys) { [Environment]::SetEnvironmentVariable($key, $prior[$key]) }
    }

    It 'runs both plan hooks with environment <_>' -ForEach @('dev.v2', 'dev(pilot)') {
        $env:AZURE_ENV_NAME = $_
        $env:AZD_PIM_MODE = 'plan'
        & $pre
        & $post
        Should -Invoke Read-Host -Times 0 -Exactly
        Should -Invoke Invoke-AzdPimApply -Times 0 -Exactly
    }

    It 'rejects invalid review directory names <_>' -ForEach @('.', '..', '...', 'dev/pilot', 'dev\pilot', ('a' * 65)) {
        $env:AZURE_ENV_NAME = $_
        { Clear-AzdPimEnforcementReview } | Should -Throw '*Invalid azd environment name*'
    }

    It 'uses one prompt for the matching rebuilt plan and consumes the review' {
        $env:AZURE_ENV_NAME = 'enforced.v2(pilot)'
        & $pre
        # ARM can populate settings after the first hook. The tenant plan is unchanged.
        & $post
        { & $post } | Should -Throw '*No pre-provision enforcement review*'
        Should -Invoke Read-Host -Times 1 -Exactly
        Should -Invoke Invoke-AzdPimApply -Times 1 -Exactly
    }

    It 'rejects plan-to-enforced drift and discards a stale earlier review' {
        & $pre
        $env:AZD_PIM_MODE = 'plan'
        & $pre
        $env:AZD_PIM_MODE = 'enforced'
        $env:AZD_PIM_CONFIRM_ENFORCED = 'true'
        { & $post } | Should -Throw '*No pre-provision enforcement review*'
        Should -Invoke Invoke-AzdPimApply -Times 0 -Exactly
    }

    It 'rejects a changed role selection before apply' {
        & $pre
        $env:AZD_PIM_PRIVILEGED_ROLE_IDS = '44444444-4444-4444-8444-444444444444'
        { & $post } | Should -Throw '*plan or target changed*'
        Should -Invoke Read-Host -Times 1 -Exactly
        Should -Invoke Invoke-AzdPimApply -Times 0 -Exactly
    }

    It 'keeps the unattended confirmation path independent of interactive review' {
        Mock Test-AzdPimInteractiveSetup { $false }
        $env:AZD_PIM_CONFIRM_ENFORCED = 'true'
        & $pre
        & $post
        Should -Invoke Read-Host -Times 0 -Exactly
        Should -Invoke Invoke-AzdPimApply -Times 1 -Exactly
    }
}
