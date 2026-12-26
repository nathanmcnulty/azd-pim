BeforeAll {
    Import-Module Microsoft.Graph.Authentication -MinimumVersion 2.30.0 -Force
    Import-Module (Join-Path $PSScriptRoot '../scripts/AzdPim.Graph.psm1') -Force
}

Describe 'Standalone Graph collection paging' {
    BeforeEach {
        $script:first = 'https://graph.microsoft.com/beta/roleManagement/directory/roleDefinitions?$filter=isPrivileged%20eq%20true'
        $script:second = $script:first + '&$skiptoken=synthetic-private-token%2B%3D'
        $script:third = $script:first + '&$skiptoken=done'
        $script:less = $script:first.Replace('true', 'false')
        $script:privileged = [pscustomobject]@{ id = '11111111-1111-1111-1111-111111111111'; displayName = 'Privileged'; isPrivileged = $true }
        $script:unprivileged = [pscustomobject]@{ id = '22222222-2222-2222-2222-222222222222'; displayName = 'Less'; isPrivileged = $false }
        $script:pages = @{}
        $script:requests = [Collections.Generic.List[string]]::new()
        $script:pages[$script:less] = [pscustomobject]@{ value = @($script:unprivileged) }

        Mock Invoke-AzdPimGraphRequest -ModuleName AzdPim.Graph {
            $requestUri = if ($Uri -is [uri]) { $Uri.OriginalString } else { [string]$Uri }
            $script:requests.Add($requestUri)
            if ($script:requests.Count -gt 102 -or -not $script:pages.ContainsKey($requestUri)) { throw 'Unexpected synthetic-private-token response.' }
            return ,$script:pages[$requestUri]
        }
    }

    It 'feeds the selected-role inventory through documented verbatim pagination including an empty intermediate page' {
        $script:pages[$script:first] = [pscustomobject]@{ value = @($script:privileged); '@odata.nextLink' = $script:second }
        $emptyPage = [Collections.Generic.Dictionary[string, object]]::new()
        $emptyPage.Add('value', @())
        $emptyPage.Add('@odata.nextLink', $script:third)
        $script:pages[$script:second] = $emptyPage
        $script:pages[$script:third] = [pscustomobject]@{ value = @() }

        $roles = @(Get-AzdPimRoleInventory)
        $roles.id | Should -Be @($script:unprivileged.id, $script:privileged.id)
        $script:requests.ToArray() | Should -Be @($script:first, $script:second, $script:third, $script:less)
    }

    It 'rejects a <Shape> later page without returning partial inventory' -ForEach @(
        @{ Shape = 'missing value'; Page = [pscustomobject]@{ unrelated = @() } }
        @{ Shape = 'null value'; Page = [pscustomobject]@{ value = $null } }
        @{ Shape = 'scalar value'; Page = [pscustomobject]@{ value = 'bad' } }
        @{ Shape = 'object value'; Page = [pscustomobject]@{ value = [pscustomobject]@{ id = 'a' } } }
        @{ Shape = 'null row'; Page = [pscustomobject]@{ value = @($null) } }
        @{ Shape = 'scalar row'; Page = [pscustomobject]@{ value = @(42) } }
        @{ Shape = 'array root'; Page = @([pscustomobject]@{ value = @() }) }
    ) {
        $script:pages[$script:first] = [pscustomobject]@{ value = @($script:privileged); '@odata.nextLink' = $script:second }
        $script:pages[$script:second] = $Page
        $emitted = [Collections.Generic.List[object]]::new()
        { Get-AzdPimRoleInventory | ForEach-Object { $emitted.Add($_) } } |
            Should -Throw '*invalid collection page*'
        $emitted.Count | Should -Be 0
        $script:requests.Count | Should -Be 2
    }

    It 'rejects mixed success and error on page <PageNumber> with a <Shape> envelope' -ForEach @(
        @{ Shape = 'first object with a null error'; PageNumber = 1 }
        @{ Shape = 'late object with a mixed-case error'; PageNumber = 2 }
        @{ Shape = 'first dictionary with a Keys entry'; PageNumber = 1 }
        @{ Shape = 'late dictionary with a null mixed-case error and Keys entry'; PageNumber = 2 }
        @{ Shape = 'late scalar wrapper with an adapted value'; PageNumber = 2 }
    ) {
        $script:pages[$script:first] = [pscustomobject]@{ value = @($script:privileged); '@odata.nextLink' = $script:second }
        $url = if ($PageNumber -eq 1) { $script:first } else { $script:second }
        $record = @($script:privileged)
        $script:pages[$url] = switch -Wildcard ($Shape) {
            'first object*' { [pscustomobject]@{ value = $record; error = $null } }
            'late object*' { [pscustomobject]@{ value = $record; ErRoR = 'synthetic-private-token' } }
            'first dictionary*' { [ordered]@{ value = $record; Keys = @('value'); error = 'synthetic-private-token' } }
            'late dictionary*' { [ordered]@{ value = $record; Keys = @('value'); ErRoR = $null } }
            'late scalar*' { 42 | Add-Member -NotePropertyName value -NotePropertyValue $record -PassThru }
        }
        $emitted = [Collections.Generic.List[object]]::new()
        $failure = { Get-AzdPimGraphCollection -Uri $script:first | ForEach-Object { $emitted.Add($_) } } |
            Should -Throw '*invalid collection page*' -PassThru
        $failure.Exception.Message | Should -Not -Match 'synthetic-private-token'
        $emitted.Count | Should -Be 0
        $script:requests.Count | Should -Be $PageNumber
    }

    It 'rejects a mis-cased continuation on page <PageNumber> of a <Shape> without following it or publishing rows' -ForEach @(
        @{ Shape = 'PSCustomObject'; PageNumber = 1 }
        @{ Shape = 'PSCustomObject'; PageNumber = 2 }
        @{ Shape = 'dictionary'; PageNumber = 1 }
        @{ Shape = 'dictionary'; PageNumber = 2 }
    ) {
        $script:pages[$script:first] = [pscustomobject]@{ value = @($script:privileged); '@odata.nextLink' = $script:second }
        $url = if ($PageNumber -eq 1) { $script:first } else { $script:second }
        $page = @{ value = @(); '@odata.nextlink' = $script:third }
        $script:pages[$url] = if ($Shape -eq 'dictionary') { $page } else { [pscustomobject]$page }
        $script:pages[$script:third] = [pscustomobject]@{ value = @($script:unprivileged) }

        $emitted = [Collections.Generic.List[object]]::new()
        { Get-AzdPimGraphCollection -Uri $script:first | ForEach-Object { $emitted.Add($_) } } |
            Should -Throw '*invalid collection continuation*'
        $script:requests.Count | Should -Be $PageNumber
        $emitted.Count | Should -Be 0
    }

    It 'rejects a late generic dictionary with duplicate <Field> fields without emitting earlier rows' -ForEach @(
        @{ Field = 'value'; Key = 'Value' }
        @{ Field = 'continuation'; Key = '@odata.NextLink' }
    ) {
        $script:pages[$script:first] = [pscustomobject]@{ value = @($script:privileged); '@odata.nextLink' = $script:second }
        $duplicatePage = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::Ordinal)
        $duplicatePage.Add('value', @($script:privileged))
        $duplicatePage.Add('@odata.nextLink', $script:third)
        $duplicatePage.Add($Key, $null)
        $script:pages[$script:second] = $duplicatePage
        $emitted = [Collections.Generic.List[object]]::new()
        { Get-AzdPimGraphCollection -Uri $script:first | ForEach-Object { $emitted.Add($_) } } |
            Should -Throw "*duplicate ${Field} fields*"
        $emitted.Count | Should -Be 0
        $script:requests.Count | Should -Be 2
    }

    It 'rejects a <Kind> continuation before issuing a second request' -ForEach @(
        @{ Kind = 'null'; Link = $null }
        @{ Kind = 'blank'; Link = '' }
        @{ Kind = 'array'; Link = @('https://graph.microsoft.com/beta/roleManagement/directory/roleDefinitions') }
        @{ Kind = 'foreign host'; Link = 'https://example.invalid/beta/roleManagement/directory/roleDefinitions' }
        @{ Kind = 'foreign route'; Link = 'https://graph.microsoft.com/beta/groups' }
        @{ Kind = 'relative'; Link = '/beta/roleManagement/directory/roleDefinitions' }
    ) {
        $script:pages[$script:first] = [pscustomobject]@{ value = @($script:privileged); '@odata.nextLink' = $Link }
        { Get-AzdPimGraphCollection -Uri $script:first } | Should -Throw '*invalid collection continuation*'
        $script:requests.Count | Should -Be 1
    }

    It 'stops a repeated continuation before requesting it again' {
        $script:pages[$script:first] = [pscustomobject]@{ value = @(); '@odata.nextLink' = $script:second }
        $script:pages[$script:second] = [pscustomobject]@{ value = @(); '@odata.nextLink' = $script:second }
        { Get-AzdPimGraphCollection -Uri $script:first } | Should -Throw '*repeated collection continuation*'
        $script:requests.Count | Should -Be 2
    }

    It 'bounds distinct continuations at 100 pages without returning a partial collection' {
        for ($i = 0; $i -le 100; $i++) {
            $url = if ($i -eq 0) { $script:first } else { $script:first + '&$skiptoken=' + $i }
            $script:pages[$url] = [pscustomobject]@{ value = @(); '@odata.nextLink' = $script:first + '&$skiptoken=' + ($i + 1) }
        }
        { Get-AzdPimGraphCollection -Uri $script:first } | Should -Throw '*collection page limit*'
        $script:requests.Count | Should -Be 100
    }

    It 'sanitizes later-page request failures without returning a partial collection' {
        $script:pages[$script:first] = [pscustomobject]@{ value = @($script:privileged); '@odata.nextLink' = $script:second }
        $emitted = [Collections.Generic.List[object]]::new()
        $failure = { Get-AzdPimGraphCollection -Uri $script:first | ForEach-Object { $emitted.Add($_) } } |
            Should -Throw '*collection request failed*' -PassThru
        $emitted.Count | Should -Be 0
        $failure.Exception.Message | Should -Not -Match 'synthetic-private-token|https://'
        $script:requests.Count | Should -Be 2
    }

    It 'rejects a role with non-boolean privilege classification' {
        $script:privileged.isPrivileged = 'false'
        $script:pages[$script:first] = [pscustomobject]@{ value = @($script:privileged) }
        { Get-AzdPimRoleInventory } | Should -Throw '*invalid role definition*'
    }

    It 'rejects a boolean role returned in the wrong privilege partition' {
        $script:privileged.isPrivileged = $false
        $script:pages[$script:first] = [pscustomobject]@{ value = @($script:privileged) }
        { Get-AzdPimRoleInventory } | Should -Throw '*invalid role definition*'
    }
}

Describe 'Shared pagination callers and transport shapes' {
    It 'rejects malformed policy assignment pages without leaking a partial result' {
        Mock Invoke-AzdPimGraphRequest -ModuleName AzdPim.Graph {
            if ([string]$Uri -match 'skiptoken') {
                return [pscustomobject]@{ value = $null }
            }
            [pscustomobject]@{
                value = @([pscustomobject]@{ policyId = 'known-policy' })
                '@odata.nextLink' = 'https://graph.microsoft.com/v1.0/policies/roleManagementPolicyAssignments?$skiptoken=offline'
            }
        }
        $emitted = [Collections.Generic.List[object]]::new()
        { InModuleScope AzdPim.Graph { Get-AzdPimRolePolicyAssignments } | ForEach-Object { $emitted.Add($_) } } |
            Should -Throw '*invalid collection page*'
        $emitted.Count | Should -Be 0
        Should -Invoke Invoke-AzdPimGraphRequest -ModuleName AzdPim.Graph -Exactly -Times 2
    }

    It 'keeps an owned JSON singleton array as an invalid root instead of unwrapping it' {
        InModuleScope AzdPim.Graph {
            $reader = [pscustomobject]@{}
            $reader | Add-Member ScriptMethod ReadPimJson { '[{"value":[]}]' }
            $script:ReadPlanContext = $reader
            try {
                { Get-AzdPimGraphCollection -Uri 'https://graph.microsoft.com/v1.0/policies/roleManagementPolicies' } |
                    Should -Throw '*invalid collection page*'
            } finally {
                $script:ReadPlanContext = $null
            }
        }
    }
}

Describe 'Graph SDK raw collection transport' {
    It 'requires a raw SDK response for collection GETs and keeps ordinary GETs decoded' {
        Mock Get-MgContext -ModuleName AzdPim.Graph { [pscustomobject]@{ TenantId = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa' } }
        Mock Invoke-MgGraphRequest -ModuleName AzdPim.Graph { [pscustomobject]@{ value = @() } }
        $uri = 'https://graph.microsoft.com/v1.0/groups'
        { Get-AzdPimGraphCollection -Uri $uri } | Should -Throw '*collection request failed on page 1*'
        $null = Invoke-AzdPimGraphRequest -Method GET -Uri $uri
        Should -Invoke Invoke-MgGraphRequest -ModuleName AzdPim.Graph -Exactly -Times 1 -ParameterFilter { $OutputType -eq 'HttpResponseMessage' }
        Should -Invoke Invoke-MgGraphRequest -ModuleName AzdPim.Graph -Exactly -Times 1 -ParameterFilter { $OutputType -eq 'PSObject' }
    }

    It 'rejects partial or ambiguous responses before releasing inventory' {
        $sdk = (Get-Module Microsoft.Graph.Authentication).Version
        $fixture = Join-Path $PSScriptRoot 'helpers/Invoke-GraphCollectionFixture.ps1'
        $result = & (Get-Process -Id $PID).Path -NoProfile -NonInteractive -File $fixture -SdkVersion $sdk
        $LASTEXITCODE | Should -Be 0
        $result | Should -Match '^SDK .* passed paged inventory'
    }
}
