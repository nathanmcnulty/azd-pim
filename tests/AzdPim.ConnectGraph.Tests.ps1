#Requires -Version 7.6
Describe 'Connect-Graph entry point operator binding' {
    BeforeAll {
        $scripts = Join-Path $TestDrive 'scripts'
        $vendor = Join-Path $scripts 'vendor/Azd.GraphAuthentication'
        New-Item -ItemType Directory -Path $vendor -Force | Out-Null
        foreach ($file in 'Connect-Graph.ps1', 'AzdPim.Common.psm1', 'AzdPim.Authentication.psm1') {
            Copy-Item (Join-Path $PSScriptRoot "../scripts/$file") $scripts
        }
        $entry = Join-Path $scripts 'Connect-Graph.ps1'
        $tenant = '11111111-1111-4111-8111-111111111111'
        New-ModuleManifest -Path (Join-Path $vendor 'Azd.GraphAuthentication.psd1') -RootModule 'Fixture.psm1'
        @'
function az {
    $global:LASTEXITCODE = 0
    '{"tenantId":"11111111-1111-4111-8111-111111111111","user":{"type":"user","name":"operator@example.test"}}'
}
function Connect-AzdGraphSession {
    param($TenantId, $ExpectedAccount, $Scopes, $ProbeUri, $Environment,
        $ClientTimeoutSeconds, [switch] $AllowInteractive, [switch] $AllowContextReplacement)
    @{ tenantId = $TenantId; account = $ExpectedAccount; scopes = $Scopes }
}
Export-ModuleMember -Function az, Connect-AzdGraphSession
'@ | Set-Content -LiteralPath (Join-Path $vendor 'Fixture.psm1')

    }
    AfterEach {
        Get-Module AzdPim.Authentication,Azd.GraphAuthentication -All |
            Where-Object { $_.Path.StartsWith($scripts + [IO.Path]::DirectorySeparatorChar) } | Remove-Module -Force
    }

    It 'connects to the selected tenant and operator with no client setting' {
        $result = & $entry -TenantId $tenant | ConvertFrom-Json
        $result.tenantId | Should -Be $tenant
        $result.account | Should -Be 'operator@example.test'
        $result.scopes | Should -Contain 'RoleManagement.Read.Directory'
        $result.scopes | Should -Not -Contain 'Application.ReadWrite.All'
    }

    It 'selects the optional workflow permissions when requested' {
        $result = & $entry -TenantId $tenant -IncludeAllOptionalPermissions | ConvertFrom-Json
        $result.scopes | Should -Contain 'PrivilegedAccess-CustomExt.ReadWrite.All'
    }

    It 'requires the current Azure CLI tenant' {
        { & $entry -TenantId '33333333-3333-4333-8333-333333333333' } | Should -Throw '*does not match*'
    }
}
