#Requires -Version 7.6
[CmdletBinding()]
param([Parameter(Mandatory)] [ValidatePattern('^[a-f0-9]{40}$')] [string] $ExpectedCommit)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
if (-not $IsWindows -or -not [OperatingSystem]::IsWindowsVersionAtLeast(10,0,19041) -or
    [Runtime.InteropServices.RuntimeInformation]::OSArchitecture -ne 'X64' -or
    [Runtime.InteropServices.RuntimeInformation]::ProcessArchitecture -ne 'X64' -or
    $PSVersionTable.PSVersion.ToString() -cne '7.6.6') {
    throw 'Requires Windows x64 build 19041 or newer and native x64 PowerShell 7.6.6.'
}

$tests = Split-Path -Parent $PSScriptRoot
$repo = Split-Path -Parent $tests
$files = @(
    'scripts/Adopt-Application.Native.ps1','scripts/AzdPim.Common.psm1','scripts/AzdPim.Optional.psm1',
    'scripts/AzdPim.Checkpoint.cs','tests/AzdPim.Adoption.Tests.ps1','tests/AzdPim.WindowsCheckpoint.Tests.ps1',
    'tests/windows-checkpoint/AzdPim.WindowsCheckpoint.cs','tests/windows-checkpoint/FixtureAdapter.ps1',
    'tests/windows-checkpoint/QualificationCases.ps1','tests/windows-checkpoint/Test-WindowsCheckpoint.ps1'
)
function Get-CheckedGitOutput {
    param([string[]] $Arguments)
    & git -C $repo @Arguments
    if ($LASTEXITCODE -ne 0) { throw 'Unable to verify the local Git checkout.' }
}
function Get-VerifiedSources {
    if ((Get-CheckedGitOutput @('rev-parse','HEAD')) -cne $ExpectedCommit -or
        (Get-CheckedGitOutput @('status','--porcelain','--untracked-files=all'))) {
        throw 'Use a clean checkout of the reviewed commit.'
    }
    $hashes = [ordered]@{}
    foreach ($file in $files) {
        $path = Join-Path $repo $file
        if ((Get-CheckedGitOutput @('hash-object','--no-filters','--',$file)) -cne
            (Get-CheckedGitOutput @('rev-parse',"HEAD:$file"))) {
            throw "Fixture differs from the reviewed blob $file. Check line endings."
        }
        $hashes[$file] = (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash.ToLowerInvariant()
    }
    return $hashes
}

$hashes = Get-VerifiedSources
$tree = Get-CheckedGitOutput @('rev-parse','HEAD^{tree}')
Import-Module Pester -RequiredVersion 6.2.0 -Force -ErrorAction Stop
. "$PSScriptRoot/QualificationCases.ps1"
$scratch = [IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetTempPath())
foreach ($name in 'TMP','TEMP','TMPDIR') {
    if (-not $scratch.Equals([Environment]::GetEnvironmentVariable($name))) {
        throw 'TMP, TEMP and TMPDIR must be the same canonical path without a trailing separator.'
    }
}
if ($scratch -cnotmatch '^[A-Z]:\\' -or $scratch.StartsWith($repo + '\',[StringComparison]::OrdinalIgnoreCase)) {
    throw 'Use local scratch outside the checkout.'
}
$drive = [IO.DriveInfo]::new([IO.Path]::GetPathRoot($scratch))
if ($drive.DriveType -ne 'Fixed' -or $drive.DriveFormat -cne 'NTFS') {
    throw 'Qualification requires fixed local NTFS.'
}
for ($parent = [IO.DirectoryInfo]::new($scratch); $null -ne $parent; $parent = $parent.Parent) {
    if (-not $parent.Exists -or ($parent.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        throw 'Missing or redirected scratch path.'
    }
}
$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
try {
    $admin = [Security.Principal.WindowsPrincipal]::new($identity).IsInRole(
        [Security.Principal.WindowsBuiltInRole]::Administrator)
    if (-not $admin) { throw 'Owner test needs a disposable runner already permitted to assign the local Administrators SID.' }
    $acl = Get-Acl -LiteralPath $scratch
    $rules = $acl.GetAccessRules($true,$true,[Security.Principal.SecurityIdentifier])
    if (-not $acl.AreAccessRulesProtected -or $acl.GetOwner([Security.Principal.SecurityIdentifier]) -ne $identity.User -or
        $rules.Count -ne 1 -or $rules[0].IdentityReference -ne $identity.User -or
        $rules[0].AccessControlType -ne 'Allow' -or $rules[0].FileSystemRights -ne 'FullControl' -or
        $rules[0].PropagationFlags -ne 'None' -or [int]$rules[0].InheritanceFlags -ne 3) {
        throw 'Expected a private user-owned scratch directory with one protected inheritable full-control rule.'
    }
} finally { $identity.Dispose() }

Add-Type -TypeDefinition ([IO.File]::ReadAllText("$PSScriptRoot/AzdPim.WindowsCheckpoint.cs")) -CompilerOptions '/define:AZDPIM_WINDOWS_OFFLINE'
$scratchIdentity = [AzdPim.WindowsCheckpoint]::Probe($scratch)
$out = Join-Path $scratch ('qualification-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $out -ErrorAction Stop | Out-Null
Write-Host "Qualification evidence directory $out"
$target = Join-Path $out 'probe.txt'
$link = Join-Path $out 'probe.link'
[IO.File]::WriteAllText($target,'symlink-preflight')
try {
    $null = [IO.File]::CreateSymbolicLink($link,$target)
    if ([IO.File]::ResolveLinkTarget($link,$true).FullName -cne $target -or
        [IO.File]::ReadAllText($link) -cne 'symlink-preflight') { throw 'Symbolic link probe failed.' }
} finally {
    [IO.File]::Delete($link)
    [IO.File]::Delete($target)
}

$xml = Join-Path $out 'results.xml'
$log = Join-Path $out 'pester.log'
$config = New-PesterConfiguration
$config.Run.Path = @("$tests/AzdPim.WindowsCheckpoint.Tests.ps1","$tests/AzdPim.Adoption.Tests.ps1")
$config.Run.PassThru = $true
$config.Output.Verbosity = 'Detailed'
$config.TestResult.Enabled = $true
$config.TestResult.OutputPath = $xml
Start-Transcript -LiteralPath $log -NoClobber | Out-Null
try {
    $run = Invoke-Pester -Configuration $config
    Assert-WindowsCheckpointResults $run
} finally { Stop-Transcript | Out-Null }
$null = Get-VerifiedSources
if ([AzdPim.WindowsCheckpoint]::Probe($scratch) -cne $scratchIdentity) { throw 'Scratch identity changed.' }
$receipt = [ordered]@{
    scope = 'offline-windows-checkpoint-fixture'
    commit = $ExpectedCommit
    tree = $tree
    sha256 = $hashes
    utc = [DateTimeOffset]::UtcNow.ToString('o')
    os = [Environment]::OSVersion.Version.ToString()
    osArchitecture = [Runtime.InteropServices.RuntimeInformation]::OSArchitecture.ToString()
    processArchitecture = [Runtime.InteropServices.RuntimeInformation]::ProcessArchitecture.ToString()
    powershell = $PSVersionTable.PSVersion.ToString()
    pester = (Get-Module Pester).Version.ToString()
    driveType = $drive.DriveType.ToString()
    filesystem = $drive.DriveFormat
    scratchIdentity = $scratchIdentity
    symbolicLink = 'verified'
    passed = $run.PassedCount
    skipped = $run.SkippedCount
    inconclusive = $run.InconclusiveCount
    notRun = $run.NotRunCount
    failed = $run.FailedCount
    cases = @($run.Tests | Select-Object ExpandedPath,Result)
    xmlSha256 = (Get-FileHash -LiteralPath $xml).Hash.ToLowerInvariant()
    logSha256 = (Get-FileHash -LiteralPath $log).Hash.ToLowerInvariant()
}
[IO.File]::WriteAllText((Join-Path $out 'receipt.json'), ($receipt | ConvertTo-Json -Depth 6))
Write-Host "All 42 offline cases passed. See $out"
