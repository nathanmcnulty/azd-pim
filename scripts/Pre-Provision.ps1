#Requires -Version 7.6
param([object] $OwnedLifecycleTransport)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

Import-Module (Join-Path $PSScriptRoot 'AzdPim.Common.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'AzdPim.Graph.psm1') -Force

$preprovision = {
    param($owned)
    if ($null -eq $owned) {
        Import-AzdEnvironment
        Clear-AzdPimEnforcementReview

        $graphModule = Get-Module -ListAvailable Microsoft.Graph.Authentication | Sort-Object Version -Descending | Select-Object -First 1
        if (-not $graphModule -or $graphModule.Version -lt [version]'2.42.0') {
            throw 'Microsoft.Graph.Authentication 2.42.0 or later is required. Install-PSResource Microsoft.Graph.Authentication -Scope CurrentUser'
        }
        Import-Module Microsoft.Graph.Authentication -MinimumVersion 2.42.0 -Force
        Import-Module (Join-Path $PSScriptRoot 'AzdPim.Authentication.psm1') -Force

        $configuration = Get-AzdPimConfiguration
        $interactive = Test-AzdPimInteractiveSetup
        if (-not $interactive) { Assert-AzdPimNoninteractiveSetup -Configuration $configuration }
        $operator = Get-AzdPimAzureOperatorContext
        Connect-AzdPimConfiguredGraph `
            -TenantId $operator.tenantId `
            -ExpectedAccount $operator.account `
            -Configuration $configuration `
            -ReadOnly:($configuration.Mode -eq 'plan') `
            -NonInteractive:(-not $interactive) `
            -AllowInteractive:$interactive `
            -AllowContextReplacement:$interactive | Out-Null

    } else {
        $configuration = Get-AzdPimConfiguration
    }

    $state = Get-AzdPimState
    $plan = New-AzdPimPlan -Configuration $configuration -State $state
    $reportPath = Join-Path (Split-Path -Parent $PSScriptRoot) 'reports/azd-pim-plan.json'
    Write-AzdPimPlanReport -Plan $plan -Path $reportPath

    $privilegedCount = @($plan.tiers.privileged.roles).Count
    $lessPrivilegedCount = @($plan.tiers.lessPrivileged.roles).Count
    Write-Host "Microsoft Entra plan written to $reportPath"
    Write-Host "Tenant: $($plan.tenantId)"
    Write-Host "Privileged roles selected: $privilegedCount"
    Write-Host "Less-privileged roles selected: $lessPrivilegedCount"
    foreach ($warning in @($plan.warnings)) { Write-Warning $warning }

    if ($configuration.NotificationMode -eq 'sentinel') {
        Write-Host 'Sentinel notification mode will reuse the configured Log Analytics workspace and deploy a scheduled alert plus Logic App.'
    } elseif ($configuration.NotificationMode -eq 'polling') {
        Write-Host 'Polling notification mode will deploy a Flex Consumption Function App with a durable event watermark.'
    }
    if ($configuration.EnableSessionRevocation) {
        Write-Host 'Session revocation will deploy and onboard an OAuth-protected PIM custom-extension endpoint.'
        if (-not [string]::IsNullOrWhiteSpace($configuration.RevocationAlertActionGroupResourceId)) {
            Write-Host 'Revocation action failures will alert the configured existing Azure Monitor action group.'
        }
    }

    if ($configuration.Mode -eq 'enforced') {
        if (($privilegedCount + $lessPrivilegedCount) -eq 0) {
            throw 'Enforced mode selected no roles. Select role IDs or change a role scope to all.'
        }

        Confirm-AzdPimAllRoleScopes -Configuration $configuration -Plan $plan

        if ($null -ne $owned) {
            & $owned.Approve $plan
            return
        }

        $confirmed = Get-AzdPimBoolean -Value $env:AZD_PIM_CONFIRM_ENFORCED -Default $false -Name 'AZD_PIM_CONFIRM_ENFORCED'
        if (-not $confirmed) {
            $answer = Read-Host "Type the tenant ID '$($plan.tenantId)' to apply this plan after provisioning"
            if ($answer.Trim() -ne $plan.tenantId) {
                throw 'Enforced deployment was not confirmed. The plan report is available for review.'
            }
        }
        if ($interactive) { Save-AzdPimEnforcementReview $plan $operator.account }
    }
}
if ($PSBoundParameters.ContainsKey('OwnedLifecycleTransport')) {
    Import-Module (Join-Path $PSScriptRoot 'AzdPim.OwnedLifecycle.psm1') -ErrorAction Stop
    Invoke-AzdPimOwnedLifecycle -Transport $OwnedLifecycleTransport -Phase preprovision -Action {
        param($owned)
        Invoke-AzdPimWithLifecycleGraph -TenantId $owned.TenantId -Request $owned.Graph -Action { & $preprovision $owned }
    }
} else {
    & $preprovision
}
