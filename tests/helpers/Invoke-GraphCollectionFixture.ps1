# Run in a fresh pwsh process so the synthetic SDK session cannot replace a caller's session.
param([Parameter(Mandatory)] [version] $SdkVersion)
$ErrorActionPreference = 'Stop'
Import-Module Microsoft.Graph.Authentication -RequiredVersion $SdkVersion
Import-Module "$PSScriptRoot/../../scripts/AzdPim.Graph.psm1" -Force

Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Net;
using System.Net.Http;
using System.Text;
using System.Threading;
using System.Threading.Tasks;

public sealed class CollectionHandler : HttpMessageHandler {
    public readonly List<string> Calls = new();
    public readonly Queue<HttpResponseMessage> Pages = new();

    public void Page(string body, int status = 200, string range = null) {
        var page = new HttpResponseMessage((HttpStatusCode)status) {
            Content = new StringContent(body, Encoding.UTF8, "application/json")
        };
        if (range != null) page.Content.Headers.TryAddWithoutValidation("Content-Range", range);
        Pages.Enqueue(page);
    }

    protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken token) {
        Calls.Add(request.RequestUri.AbsoluteUri);
        if (request.Method != HttpMethod.Get || request.Headers.Authorization != null)
            throw new InvalidOperationException("Unexpected request");
        var response = Pages.Dequeue();
        response.RequestMessage = request;
        return Task.FromResult(response);
    }
}
'@

function Get-SdkType([string] $Name) {
    foreach ($assembly in [AppDomain]::CurrentDomain.GetAssemblies()) {
        $type = $assembly.GetType("Microsoft.Graph.PowerShell.Authentication.$Name")
        if ($type) { return $type }
    }
    throw "Missing SDK type $Name"
}

$session = (Get-SdkType GraphSession)::Instance
$session.AuthContext = (Get-SdkType AuthContext)::new()
$session.AuthContext.TenantId = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa'
$handler = [CollectionHandler]::new()
$session.GraphHttpClient = [Net.Http.HttpClient]::new($handler)
$initial = 'https://graph.microsoft.com/beta/roleManagement/directory/roleDefinitions?$filter=isPrivileged%20eq%20true'
$next = $initial + '&$skiptoken=private-fixture%2B%3D'
$less = $initial.Replace('true', 'false')
$role = '{"id":"11111111-1111-4111-8111-111111111111","displayName":"Role A","isPrivileged":true}'
$other = $role.Replace('11111111-', '22222222-').Replace('Role A', 'Role B').Replace('true', 'false')
$first = '{"value":[' + $role + '],"@odata.nextLink":"' + $next + '"}'
$last = '{"value":[' + $other + ']}'
try {
    $handler.Page($first)
    $handler.Page('{"value":[]}')
    $handler.Page($last)
    $roles = @(Get-AzdPimRoleInventory)
    if (($roles.displayName -join ',') -cne 'Role A,Role B' -or
        ($handler.Calls -join '|') -cne (@($initial, $next, $less) -join '|')) {
        throw 'Valid paged inventory or opaque continuation changed.'
    }

    # The same field name in separate objects is valid. Preserve the SDK's
    # object, array and scalar shapes for the other collection callers.
    $handler.Page('{"@odata.context":"fixture","value":[{"id":"café","rules":[{"id":1},{"id":2}],"optional":null,"enabled":false}]}')
    $items = @(Get-AzdPimGraphCollection -Uri 'https://graph.microsoft.com/v1.0/policies/roleManagementPolicies')
    if ($items.Count -ne 1 -or $items[0].id -cne 'café' -or $items[0].rules -isnot [array] -or
        ($items[0].rules.id -join ',') -ne '1,2' -or $items[0].enabled -isnot [bool] -or
        $items[0].enabled -or $null -ne $items[0].optional) {
        throw 'Valid nested collection changed.'
    }

    $failures = @()
    foreach ($case in @(
        @{ Name = '206'; Status = 206 }
        @{ Name = '201'; Status = 201 }
        @{ Name = '204'; Status = 204 }
        @{ Name = 'range'; Range = 'bytes 0-1/3' }
        @{ Name = 'invalid range'; Range = 'invalid' }
        @{ Name = 'duplicate value'; Body = '{"value":[{}],"value":[]}' }
        @{ Name = 'duplicate continuation'; Body = '{"value":[],"@odata.nextLink":null,"@odata.nextLink":"' + $next + '"}' }
        @{ Name = 'escaped duplicate'; Body = '{"value":[],"v\u0061lue":[]}' }
        @{ Name = 'duplicate flag'; Body = '{"value":[' + $role.Replace('"isPrivileged":true','"isPrivileged":false,"isPrivileged":true') + ']}' }
        @{ Name = 'nested case alias'; Body = '{"value":[{"rules":[{"id":1,"ID":2}]}]}' }
        @{ Name = 'malformed'; Body = '{"value":[],"private-fixture":' }
    )) {
        # Also fail after the first tier completed, before the inventory is published.
        foreach ($position in 'first', 'continuation', 'less privileged') {
            $handler.Calls.Clear()
            $page = if ($position -eq 'continuation') { 2 } else { 1 }
            if ($position -eq 'continuation') { $handler.Page($first) }
            if ($position -eq 'less privileged') { $handler.Page('{"value":[' + $role + ']}') }
            $expectedCalls = $handler.Pages.Count + 1
            $handler.Page(($case.Body ?? '{"value":[]}'), ($case.Status ?? 200), $case.Range)
            $rows = [Collections.Generic.List[object]]::new()
            $message = $null
            try { Get-AzdPimRoleInventory | ForEach-Object { $rows.Add($_) } }
            catch { $message = $_.Exception.Message }
            if ($message -cne "Microsoft Graph collection request failed on page $page." -or
                $handler.Calls.Count -ne $expectedCalls -or $rows.Count -ne 0) {
                $failures += "$($case.Name)/$position"
            }
        }
    }
    if ($failures.Count) { throw "Unexpected collection behavior for $($failures -join ', ')" }
    "SDK $SdkVersion passed paged inventory and raw response rejection checks."
} finally {
    $session.GraphHttpClient.Dispose()
}
