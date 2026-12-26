#Requires -Version 7.6
Describe 'Connect-Graph entry point client binding' {
    BeforeAll {
        $scripts = Join-Path $TestDrive 'scripts'
        $vendor = Join-Path $scripts 'vendor/Azd.GraphAuthentication'
        New-Item -ItemType Directory -Path $vendor -Force | Out-Null
        foreach ($file in 'Connect-Graph.ps1', 'AzdPim.Common.psm1', 'AzdPim.Authentication.psm1') {
            Copy-Item (Join-Path $PSScriptRoot "../scripts/$file") $scripts
        }
        $entry = Join-Path $scripts 'Connect-Graph.ps1'
        $tenant = '11111111-1111-4111-8111-111111111111'
        $savedClient = '22222222-2222-4222-8222-222222222222'
        $explicitClient = '33333333-3333-4333-8333-333333333333'
        New-ModuleManifest -Path (Join-Path $vendor 'Azd.GraphAuthentication.psd1') -RootModule 'Fixture.psm1'
        @'
function az {
    $global:LASTEXITCODE = 0
    '{"tenantId":"11111111-1111-4111-8111-111111111111","user":{"type":"user","name":"operator@example.test"}}'
}
function Connect-AzdGraphSession {
    param($TenantId, $ExpectedClientId, $ExpectedAccount, $Scopes, $ProbeUri, $Environment,
        $ClientTimeoutSeconds, [switch] $AllowInteractive, [switch] $AllowContextReplacement)
    @{ clientId = $ExpectedClientId.Guid; tenantId = $TenantId; account = $ExpectedAccount; scopes = $Scopes }
}
Export-ModuleMember -Function az, Connect-AzdGraphSession
'@ | Set-Content -LiteralPath (Join-Path $vendor 'Fixture.psm1')

        # Place the offline env reader in module scope so the real importer exercises its normal parser.
        Add-Content -LiteralPath (Join-Path $scripts 'AzdPim.Common.psm1') -Value @'
function azd {
    if (($args -join ' ') -cne 'env get-values') { throw 'Unexpected azd call.' }
    "AZD_PIM_GRAPH_CLIENT_ID=`"$env:AZD_PIM_TEST_SAVED_CLIENT`""
}
'@
    }
    BeforeEach {
        $previousClient = $env:AZD_PIM_GRAPH_CLIENT_ID
        $previousSaved = $env:AZD_PIM_TEST_SAVED_CLIENT
        $env:AZD_PIM_GRAPH_CLIENT_ID = $null
        $env:AZD_PIM_TEST_SAVED_CLIENT = $savedClient
    }
    AfterEach {
        $env:AZD_PIM_GRAPH_CLIENT_ID = $previousClient
        $env:AZD_PIM_TEST_SAVED_CLIENT = $previousSaved
        Get-Module AzdPim.Common,AzdPim.Authentication,Azd.GraphAuthentication -All |
            Where-Object { $_.Path.StartsWith($scripts + [IO.Path]::DirectorySeparatorChar) } | Remove-Module -Force
    }

    It 'loads the selected azd environment client through the normal CLI entry point' {
        $result = & $entry -TenantId $tenant | ConvertFrom-Json
        $result.clientId | Should -Be $savedClient
        $result.tenantId | Should -Be $tenant
        $result.account | Should -Be 'operator@example.test'
    }

    It 'uses the process setting and lets an explicit ID take precedence' {
        $env:AZD_PIM_GRAPH_CLIENT_ID = $savedClient
        (& $entry -TenantId $tenant | ConvertFrom-Json).clientId | Should -Be $savedClient
        $result = & $entry -TenantId $tenant -ExpectedClientId $explicitClient -IncludeAllOptionalPermissions | ConvertFrom-Json
        $result.clientId | Should -Be $explicitClient
        $result.scopes | Should -Contain 'PrivilegedAccess-CustomExt.ReadWrite.All'
    }

    It 'rejects the shared SDK client from either input path' {
        $sharedClient = '14D82EEC-204B-4C2F-B7E8-296A70DAB67E'
        { & $entry -TenantId $tenant -ExpectedClientId $sharedClient } | Should -Throw '*SDK app ID is reserved*'
        $env:AZD_PIM_TEST_SAVED_CLIENT = $sharedClient
        { & $entry -TenantId $tenant } | Should -Throw '*SDK app ID is reserved*'
    }
}
