#Requires -Version 7.6
# Branch supervisor only. Never copy this script into the reviewed checkout.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$commit = '558036d82caa8d8fea9c41f151df7cdd0e039c47'
$tree = '652ecd86ccbfbb65c31246119f4f52a8acaaf539'
$psHash = '02fe458be20493fbdf43f61ea20610b811ee6c738ab1676c61b9cfcd1a33c860'
$pesterHash = 'e6ac7418d4f12500269aaca58ae56cf1caafbbf1afa2cec334e289d1cf50a239'
$caseHash = 'f24a106056daef1eb4e709ece80ac5f27b4c34ef03045f086722b85a46ceca4c'

function Get-Digest([string]$Path) {
    (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant()
}

function Expand-PinnedPackage($Url, $Name, $Length, $Digest, $Destination) {
    $archive = Join-Path $root $Name
    Invoke-WebRequest -Uri $Url -OutFile $archive -MaximumRedirection 5
    if ((Get-Item -LiteralPath $archive).Length -ne $Length -or (Get-Digest $archive) -cne $Digest) {
        throw "Unexpected package: $Name"
    }
    # Only the exact reviewed archives may reach extraction, each in a new directory.
    [IO.Compression.ZipFile]::ExtractToDirectory($archive, $Destination)
}

function Invoke-LocalGit {
    & $git @args
    if ($LASTEXITCODE -ne 0) { throw 'Local Git verification failed.' }
}

function Assert-Payload {
    if ((Invoke-LocalGit -C $repo rev-parse HEAD) -cne $commit -or
        (Invoke-LocalGit -C $repo rev-parse 'HEAD^{tree}') -cne $tree -or
        (Invoke-LocalGit -C $repo status --porcelain --untracked-files=all --ignored)) {
        throw 'Unexpected payload checkout.'
    }
    $files = @(Invoke-LocalGit -C $repo ls-tree -r --name-only HEAD)
    if ($files.Count -ne 84) { throw 'Unexpected payload inventory.' }
    foreach ($file in $files) {
        $path = Join-Path $repo $file
        if ([IO.File]::GetAttributes($path) -band [IO.FileAttributes]::ReparsePoint) { throw 'Redirected source.' }
        $locks.Add([IO.File]::Open($path, 'Open', 'Read', 'Read'))
    }
    $actual = @($files | & $git -C $repo hash-object --no-filters --stdin-paths)
    if ($LASTEXITCODE -ne 0 -or $actual.Count -ne $files.Count) { throw 'Incomplete source hashes.' }
    $expected = @(Invoke-LocalGit -C $repo ls-tree -r '--format=%(objectname)' HEAD)
    if (($actual -join ',') -cne ($expected -join ',')) { throw 'Source bytes differ from Git.' }
}

function New-PrivateDirectory([string]$Path) {
    if (Test-Path -LiteralPath $Path) { throw 'Expected a new directory.' }
    $acl = [Security.AccessControl.DirectorySecurity]::new()
    $acl.SetOwner($sid)
    $acl.SetAccessRuleProtection($true, $false)
    $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new(
        $sid, 'FullControl', 'ContainerInherit,ObjectInherit', 'None', 'Allow'))
    $null = [IO.FileSystemAclExtensions]::CreateDirectory($acl, $Path)
    $check = Get-Acl -LiteralPath $Path
    if ($check.GetOwner([Security.Principal.SecurityIdentifier]) -ne $sid -or
        -not $check.AreAccessRulesProtected -or $check.GetSecurityDescriptorSddlForm('Access') -cne
        $acl.GetSecurityDescriptorSddlForm('Access')) { throw 'Private directory ACL mismatch.' }
}

function Test-Host {
    if (-not $IsWindows -or -not [OperatingSystem]::IsWindowsVersionAtLeast(10,0,19041) -or
        [Runtime.InteropServices.RuntimeInformation]::OSArchitecture -ne 'X64' -or
        [Runtime.InteropServices.RuntimeInformation]::ProcessArchitecture -ne 'X64' -or
        -not [Security.Principal.WindowsPrincipal]::new($identity).IsInRole(
            [Security.Principal.WindowsBuiltInRole]::Administrator)) { throw 'Ineligible Windows token or host.' }
    $drive = [IO.DriveInfo]::new([IO.Path]::GetPathRoot($profileRoot))
    if ($drive.DriveType -ne 'Fixed' -or $drive.DriveFormat -cne 'NTFS' -or
        $profileRoot -cnotmatch '^[A-Z]:\\[A-Za-z0-9 ._()\\-]+$') { throw 'Unsupported profile path or drive.' }
    for ($p = [IO.DirectoryInfo]::new($profileRoot); $null -ne $p; $p = $p.Parent) {
        if (-not $p.Exists -or ($p.Attributes -band [IO.FileAttributes]::ReparsePoint)) { throw 'Redirected profile.' }
    }
    New-PrivateDirectory $root
    # Test the existing owner capability on a disposable file, never change privileges.
    $file = Join-Path $root 'owner.txt'
    [IO.File]::WriteAllText($file,'probe')
    $acl = [Security.AccessControl.FileSecurity]::new()
    $acl.SetOwner($sid)
    $acl.SetAccessRuleProtection($true,$false)
    $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($sid,'FullControl','Allow'))
    Set-Acl -LiteralPath $file -AclObject $acl
    $acl = Get-Acl -LiteralPath $file
    if ($acl.GetOwner([Security.Principal.SecurityIdentifier]) -ne $sid) { throw 'Unexpected initial owner.' }
    $access = $acl.GetSecurityDescriptorSddlForm('Access')
    $admin = [Security.Principal.SecurityIdentifier]::new('S-1-5-32-544')
    $acl.SetOwner($admin)
    Set-Acl -LiteralPath $file -AclObject $acl
    $after = Get-Acl -LiteralPath $file
    if ($after.GetOwner([Security.Principal.SecurityIdentifier]) -ne $admin -or
        $after.GetSecurityDescriptorSddlForm('Access') -cne $access) { throw 'Owner probe failed.' }
    [IO.File]::Delete($file)
    # The exact fixture repeats the host checks, checks scratch identity and
    # creates, resolves, reads and removes a real symlink before Pester.
}

function Invoke-Isolated([string[]]$Arguments) {
    $start = [Diagnostics.ProcessStartInfo]::new($pwsh)
    $start.UseShellExecute = $false
    $start.WorkingDirectory = $repo
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    $start.Environment.Clear()
    foreach ($name in 'SystemRoot','windir','USERPROFILE','LOCALAPPDATA','APPDATA','ProgramFiles','ProgramData','ComSpec','PATHEXT') {
        $start.Environment[$name] = [Environment]::GetEnvironmentVariable($name)
    }
    foreach ($name in 'TEMP','TMP','TMPDIR') { $start.Environment[$name] = $scratch }
    $start.Environment['PATH'] = "$runtime;$(Split-Path $git);$env:SystemRoot\System32;$env:SystemRoot"
    $start.Environment['PSModulePath'] = "$modules;$runtime\Modules"
    $start.Environment['GIT_CONFIG_NOSYSTEM'] = '1'
    $start.Environment['GIT_CONFIG_GLOBAL'] = 'NUL'
    $start.Environment['GIT_OPTIONAL_LOCKS'] = '0'
    $start.Environment['GIT_TERMINAL_PROMPT'] = '0'
    $start.Environment['POWERSHELL_TELEMETRY_OPTOUT'] = '1'
    $start.Environment['POWERSHELL_UPDATECHECK'] = 'Off'
    $start.Environment['REVIEWED_COMMIT'] = $commit
    $start.Environment['PINNED_PESTER'] = $pester
    $start.Environment['PINNED_PWSH'] = $pwsh
    $start.Environment['PINNED_GIT'] = $git
    foreach ($arg in @('-NoLogo','-NoProfile','-NonInteractive') + $Arguments) { $start.ArgumentList.Add($arg) }
    $child = [Diagnostics.Process]::Start($start)
    try {
        # Never relay untrusted output or runner paths as workflow commands.
        $stdout = $child.StandardOutput.ReadToEndAsync()
        $stderr = $child.StandardError.ReadToEndAsync()
        if (-not $child.WaitForExit(480000)) { $child.Kill($true); throw 'Child timed out.' }
        if ($child.ExitCode -ne 0 -or $stderr.GetAwaiter().GetResult().Length -ne 0) {
            throw "Isolated child failed with exit code $($child.ExitCode)."
        }
        $stdout.GetAwaiter().GetResult()
    } finally { $child.Dispose() }
}

# Validate the original JSON tokens before any PowerShell comparison can
# enumerate a collection or coerce its elements. GetProperty is ordinal.
function Read-ReceiptObject([Text.Json.JsonElement]$Object, [string[]]$Strings,
                            [string[]]$Counters = @(), [string[]]$Children = @()) {
    if ($Object.ValueKind -ne 'Object' -or
        $Object.GetPropertyCount() -ne ($Strings.Length + $Counters.Length + $Children.Length)) {
        throw 'Unexpected receipt object.'
    }
    $values = [hashtable]::new([StringComparer]::Ordinal)
    foreach ($key in $Strings) {
        $item = $Object.GetProperty($key)
        if ($item.ValueKind -ne 'String') { throw "Expected a string for $key." }
        $values[$key] = $item.GetString()
    }
    foreach ($key in $Counters) {
        $item = $Object.GetProperty($key)
        if ($item.ValueKind -ne 'Number') { throw "Expected a number for $key." }
        $count = $item.GetInt32()
        if ($count -lt 0 -or $count -gt 46 -or $item.GetRawText() -cne $count.ToString([cultureinfo]::InvariantCulture)) {
            throw "Invalid counter for $key."
        }
        $values[$key] = $count
    }
    foreach ($key in $Children) { $values[$key] = $Object.GetProperty($key) }
    return $values
}

function Read-QualificationReceipt([byte[]]$Bytes, [string[]]$Paths) {
    $options = [Text.Json.JsonDocumentOptions]::new()
    $options.AllowDuplicateProperties = $false
    $options.MaxDepth = 3
    $root = [Text.Json.JsonElement]::Parse([Text.UTF8Encoding]::new($false,$true).GetString($Bytes), $options)
    $strings = @('scope','commit','tree','utc','os','osArchitecture','processArchitecture','powershell',
        'pester','driveType','filesystem','scratchIdentity','symbolicLink','xmlSha256','logSha256')
    $r = Read-ReceiptObject $root $strings @('passed','skipped','inconclusive','notRun','failed') @('sha256','cases')
    $r.sha256 = Read-ReceiptObject $r.sha256 $Paths
    if ($r.cases.ValueKind -ne 'Array' -or $r.cases.GetArrayLength() -ne 46) { throw 'Expected 46 cases.' }
    $r.cases = @(foreach ($case in $r.cases.EnumerateArray()) {
        Read-ReceiptObject $case @('ExpandedPath','Result')
    })
    return $r
}

# PSBase bypasses PowerShell's XML adapter, where an attribute or child can
# shadow a DOM property. Resolve each required attribute once by exact name.
function Read-PesterElement([Xml.XmlElement]$Node, [string]$Name, [string[]]$Fields) {
    if (-not [string]::Equals($Node.PSBase.LocalName, $Name, [StringComparison]::Ordinal) -or
        $Node.PSBase.NamespaceURI.Length -ne 0 -or $Node.PSBase.Attributes.Count -ne $Fields.Length) {
        throw 'Unexpected Pester XML element.'
    }
    $values = [hashtable]::new([StringComparer]::Ordinal)
    foreach ($key in $Fields) {
        [Xml.XmlAttribute]$attribute = $Node.PSBase.GetAttributeNode($key)
        if ($null -eq $attribute) { throw 'Missing Pester XML attribute.' }
        $values[$key] = [string]$attribute.PSBase.Value
    }
    return $values
}

function Assert-PesterXml([byte[]]$Bytes, [string[]]$Names) {
    # Parse the same bytes whose digest is checked against the receipt.
    $settings = [Xml.XmlReaderSettings]::new()
    $settings.DtdProcessing = [Xml.DtdProcessing]::Prohibit
    $settings.XmlResolver = $null
    $stream = [IO.MemoryStream]::new($Bytes, $false)
    $reader = [Xml.XmlReader]::Create($stream, $settings)
    $document = [Xml.XmlDocument]::new()
    try { $document.PSBase.Load($reader) } finally { $reader.Dispose(); $stream.Dispose() }

    [Xml.XmlElement]$root = $document.PSBase.DocumentElement
    $zeros = @('errors','failures','not-run','inconclusive','ignored','skipped','invalid')
    $summary = Read-PesterElement $root 'test-results' (@(
        'xmlns:xsi','xsi:noNamespaceSchemaLocation','name','total','date','time') + $zeros)
    if (-not $summary['xmlns:xsi'].Equals([Xml.Schema.XmlSchema]::InstanceNamespace) -or
        -not $summary['xsi:noNamespaceSchemaLocation'].Equals('nunit_schema_2.5.xsd') -or
        -not $summary.name.Equals('Pester') -or -not $summary.total.Equals('46')) {
        throw 'Unexpected Pester XML summary.'
    }
    foreach ($key in $zeros) {
        if (-not $summary[$key].Equals('0')) { throw 'Non-passing XML summary.' }
    }

    # Follow only the pinned Pester NUnitXml hierarchy. A descendant query
    # could silently ignore a second, namespaced or misplaced case.
    $children = $root.PSBase.ChildNodes
    if ($children.Count -ne 3 -or $children[0].PSBase.HasChildNodes -or $children[1].PSBase.HasChildNodes) {
        throw 'Unexpected Pester XML header.'
    }
    $null = Read-PesterElement $children[0] 'environment' @(
        'nunit-version','os-version','platform','cwd','machine-name','user','user-domain','clr-version')
    $null = Read-PesterElement $children[1] 'culture-info' @('current-culture','current-uiculture')
    $remaining = [Collections.Generic.HashSet[string]]::new($Names,[StringComparer]::Ordinal)
    $fields = @('name','description','time','asserts','executed','success','result')
    $pending = [Collections.Generic.Stack[Xml.XmlElement]]::new()
    $pending.Push($children[2])
    while ($pending.Count) {
        [Xml.XmlElement]$node = $pending.Pop()
        $suite = $node.PSBase.LocalName.Equals('test-suite')
        if ($suite) {
            $entry = Read-PesterElement $node 'test-suite' ($fields + 'type')
            if ($node.PSBase.ChildNodes.Count -ne 1) { throw 'Expected one results container.' }
            [Xml.XmlElement]$results = $node.PSBase.FirstChild
            $null = Read-PesterElement $results 'results' @()
            if (-not $results.PSBase.HasChildNodes) { throw 'Empty XML suite.' }
            foreach ($child in $results.PSBase.ChildNodes) { $pending.Push($child) }
        } else {
            $entry = Read-PesterElement $node 'test-case' $fields
            if ($node.PSBase.HasChildNodes -or -not $remaining.Remove($entry.name)) { throw 'Bad XML case.' }
        }
        if (-not $entry.executed.Equals('True') -or -not $entry.success.Equals('True') -or
            -not $entry.result.Equals('Success')) { throw 'Non-passing XML outcome.' }
    }
    if ($remaining.Count) { throw 'Missing XML cases.' }
}

function Get-CheckedEvidence($Directory, $Started, $Names) {
    $entries = @(Get-ChildItem -LiteralPath $Directory -Force)
    if ($entries.Count -ne 3) { throw 'Unexpected evidence inventory.' }
    foreach ($entry in $entries) {
        if ($entry.PSIsContainer -or ($entry.Attributes -band [IO.FileAttributes]::ReparsePoint) -or
            $entry.LinkType -or $entry.Length -lt 1 -or $entry.Length -gt 4MB -or
            $entry.Name -cnotin 'pester.log','results.xml','receipt.json') { throw 'Invalid evidence file.' }
    }
    $json = Join-Path $Directory 'receipt.json'
    $xml = Join-Path $Directory 'results.xml'
    $log = Join-Path $Directory 'pester.log'
    $paths = @('scripts/Adopt-Application.Native.ps1','scripts/AzdPim.Common.psm1','scripts/AzdPim.Optional.psm1',
        'scripts/AzdPim.Checkpoint.cs','tests/AzdPim.Adoption.Tests.ps1','tests/AzdPim.WindowsCheckpoint.Tests.ps1',
        'tests/windows-checkpoint/AzdPim.WindowsCheckpoint.cs','tests/windows-checkpoint/FixtureAdapter.ps1',
        'tests/windows-checkpoint/QualificationCases.ps1','tests/windows-checkpoint/Test-WindowsCheckpoint.ps1')
    $xmlBytes = [IO.File]::ReadAllBytes($xml)
    $xmlDigest = [Convert]::ToHexStringLower([Security.Cryptography.SHA256]::HashData($xmlBytes))
    $receiptBytes = [IO.File]::ReadAllBytes($json)
    $r = Read-QualificationReceipt $receiptBytes $paths
    $utc = [DateTimeOffset]::ParseExact($r.utc,'o',[cultureinfo]::InvariantCulture)
    if ($utc -lt $Started -or $utc -gt [DateTimeOffset]::UtcNow -or $utc.Offset -ne [TimeSpan]::Zero -or
        $r.scratchIdentity -cnotmatch '\A[0-9a-f]{8}:[0-9a-f]{16}\z') { throw 'Receipt mismatch.' }
    $expected = @{
        scope = 'offline-windows-checkpoint-fixture'; commit = $commit; tree = $tree
        os = [Environment]::OSVersion.Version.ToString(); osArchitecture = 'X64'; processArchitecture = 'X64'
        powershell = '7.6.6'; pester = '6.2.0'; driveType = 'Fixed'; filesystem = 'NTFS'; symbolicLink = 'verified'
        xmlSha256 = $xmlDigest
        logSha256 = Get-Digest $log
    }
    foreach ($key in $expected.Keys) {
        if (-not $r[$key].Equals($expected[$key])) { throw 'Receipt mismatch.' }
    }
    $hashes = [ordered]@{}
    foreach ($path in $paths) {
        $hashes[$path] = Get-Digest (Join-Path $repo $path)
        if (-not $r.sha256[$path].Equals($hashes[$path])) { throw 'Incorrect receipt file hash.' }
    }

    # Require independent, ordinal set equality in both receipt and Pester NUnitXml.
    if ($r.passed -ne 46 -or $r.cases.Count -ne 46) { throw 'Incomplete inventory.' }
    foreach ($field in 'failed','skipped','inconclusive','notRun') {
        if ($r[$field] -ne 0) { throw 'Non-passing receipt.' }
    }
    $receiptNames = [Collections.Generic.HashSet[string]]::new([string[]]$Names,[StringComparer]::Ordinal)
    foreach ($case in $r.cases) {
        if (-not $case.Result.Equals('Passed') -or -not $receiptNames.Remove($case.ExpandedPath)) { throw 'Bad receipt case.' }
    }
    if ($receiptNames.Count) { throw 'Missing receipt cases.' }
    Assert-PesterXml $xmlBytes $Names

    # Reconstruct a public allowlist. Never upload raw XML, transcripts, paths or scratch identities.
    [ordered]@{
        scope = 'offline-windows-checkpoint-fixture'
        supervisor = $env:GITHUB_SHA
        run = $env:GITHUB_RUN_ID
        attempt = 1
        commit = $commit
        tree = $tree
        sha256 = $hashes
        utc = $utc.ToString('o')
        os = [Environment]::OSVersion.Version.ToString()
        architecture = 'X64'
        storage = 'Fixed NTFS'
        ownerProbe = 'verified'
        symbolicLink = 'verified'
        powershell = '7.6.6'
        powershellSha256 = $psHash
        pester = '6.2.0'
        pesterSha256 = $pesterHash
        xmlSha256 = $xmlDigest
        logSha256 = Get-Digest $log
        receiptSha256 = [Convert]::ToHexStringLower([Security.Cryptography.SHA256]::HashData($receiptBytes))
        passed = 46
        failed = 0
        skipped = 0
        inconclusive = 0
        notRun = 0
        passedCases = $Names
    }
}

# All mutable paths are unique to this disposable VM and outside the source.
$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
$sid = $identity.User
$profileRoot = [Environment]::GetFolderPath('UserProfile')
$root = Join-Path $profileRoot ('pim-' + [guid]::NewGuid().ToString('N'))
$repo = Join-Path $root 'source'
$runtime = Join-Path $root 'ps'
$pwsh = Join-Path $runtime 'pwsh.exe'
$modules = Join-Path $root 'modules'
$pester = Join-Path $modules 'Pester\6.2.0'
$git = Join-Path $env:ProgramFiles 'Git\cmd\git.exe'
$locks = [Collections.Generic.List[IO.FileStream]]::new()
$stage = 'host preflight'
try {
    Test-Host
    $stage = 'payload verification'
    $env:GIT_CONFIG_NOSYSTEM = '1'
    $env:GIT_CONFIG_GLOBAL = 'NUL'
    $env:GIT_OPTIONAL_LOCKS = '0'
    $env:GIT_TERMINAL_PROMPT = '0'
    # Avoid shared files or Git metadata with the workflow checkout.
    Invoke-LocalGit clone --quiet --no-checkout --no-tags --no-local -- $env:GITHUB_WORKSPACE $repo
    Invoke-LocalGit -C $repo remote remove origin
    Invoke-LocalGit -C $repo config core.autocrlf false
    Invoke-LocalGit -C $repo checkout --quiet --detach $commit
    Assert-Payload
    . "$repo/tests/windows-checkpoint/QualificationCases.ps1"
    $names = @(Get-WindowsCheckpointCases)
    $bytes = [Text.Encoding]::UTF8.GetBytes(($names -join "`n") + "`n")
    if ($names.Count -ne 46 -or [Convert]::ToHexStringLower([Security.Cryptography.SHA256]::HashData($bytes)) -cne $caseHash) {
        throw 'Unexpected case manifest.'
    }

    $stage = 'verified tool provisioning'
    Expand-PinnedPackage 'https://github.com/PowerShell/PowerShell/releases/download/v7.6.6/PowerShell-7.6.6-win-x64.zip' 'pwsh.zip' 106328873 $psHash $runtime
    Expand-PinnedPackage 'https://www.powershellgallery.com/api/v2/package/Pester/6.2.0' 'Pester.nupkg' 465109 $pesterHash $pester
    $stage = 'isolated tool preflight'
    $scratch = Join-Path $root 'preflight'
    New-PrivateDirectory $scratch
    $probe = @'
$ErrorActionPreference = 'Stop'
Import-Module Pester -RequiredVersion 6.2.0 -Force
if (-not $IsWindows -or [Runtime.InteropServices.RuntimeInformation]::ProcessArchitecture -ne 'X64' -or
    [Environment]::ProcessPath -cne $env:PINNED_PWSH -or $PSVersionTable.PSVersion.ToString() -cne '7.6.6' -or
    (Get-Module Pester).ModuleBase -cne $env:PINNED_PESTER -or
    (Get-Command git).Source -cne $env:PINNED_GIT -or $ExecutionContext.SessionState.LanguageMode -ne 'FullLanguage') {
    throw 'Unexpected tool selection.'
}
'@
    $null = Invoke-Isolated @('-Command',$probe)
    $scratch = Join-Path $root 'qualification'
    New-PrivateDirectory $scratch
    $stage = '46-case Windows fixture'
    $started = [DateTimeOffset]::UtcNow
    $output = Invoke-Isolated @('-File','./tests/windows-checkpoint/Test-WindowsCheckpoint.ps1','-ExpectedCommit',$commit)
    $stage = 'post-run source and evidence verification'
    if ($output -cnotmatch 'All 46 offline cases passed\.') { throw 'Missing completion.' }
    Assert-Payload
    $dirs = @(Get-ChildItem -LiteralPath $scratch -Force -Filter 'qualification-*')
    if ($dirs.Count -ne 1 -or -not $dirs[0].PSIsContainer -or
        $dirs[0].Name -cnotmatch '^qualification-[0-9a-f]{32}$' -or
        ($dirs[0].Attributes -band [IO.FileAttributes]::ReparsePoint)) { throw 'Expected one new result.' }
    $report = Get-CheckedEvidence $dirs[0].FullName $started $names
    $path = Join-Path $env:RUNNER_TEMP 'pim-checkpoint-evidence.json'
    if (Test-Path -LiteralPath $path) { throw 'Stale report.' }
    [IO.File]::WriteAllText($path, ($report | ConvertTo-Json -Depth 6))
    Write-Host 'Verified 29 native and 16 portable cases plus production refusal. No activation.'
} catch {
    throw "Windows checkpoint qualification failed during $stage. No qualification granted."
} finally {
    foreach ($stream in $locks) { $stream.Dispose() }
    $identity.Dispose()
}
