#Requires -Version 7.6
<#
.SYNOPSIS
Preview a released template change from a trusted separate source clone.
Use -Apply to patch local files only. Review the result before azd up.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string] $Source,
    [Parameter(Mandatory)][ValidatePattern('^v\d+\.\d+\.\d+$')][string] $From,
    [Parameter(Mandatory)][ValidatePattern('^v\d+\.\d+\.\d+$')][string] $To,
    [switch] $Apply
)
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
$sourcePath = [IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetFullPath((Resolve-Path -LiteralPath $Source).ProviderPath))
if ([version]$To.Substring(1) -le [version]$From.Substring(1)) { throw 'Select a newer release.' }
$projectPath = [IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetFullPath((Get-Location).ProviderPath))
if (!(Test-Path -LiteralPath ./azure.yaml -PathType Leaf)) {
    throw 'Run this script from its initialized template root.'
}
$sourceRoot = [IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetFullPath((git -C $sourcePath rev-parse --show-toplevel)))
$pathComparison = if ($IsWindows) { [StringComparison]::OrdinalIgnoreCase } else { [StringComparison]::Ordinal }
$separator = [IO.Path]::DirectorySeparatorChar
if (-not $sourceRoot.Equals($sourcePath, $pathComparison) -or $sourceRoot.Equals($projectPath, $pathComparison) -or
    $projectPath.StartsWith("$sourceRoot$separator", $pathComparison) -or
    $sourceRoot.StartsWith("$projectPath$separator", $pathComparison)) {
    throw 'Use the root of a separate trusted source checkout outside the installed project.'
}
$base = git -C $sourcePath rev-parse --verify "refs/tags/$From^{commit}"
$next = git -C $sourcePath rev-parse --verify "refs/tags/$To^{commit}"
git -C $sourcePath merge-base --is-ancestor $base $next
function Read-Template([string[]] $Lines) {
    $match = @($Lines | Select-String '^  template: ([a-zA-Z0-9_-]+@[0-9.]+)\s*$')
    if ($match.Count -ne 1) { throw 'Cannot identify a unique template version.' }
    $match[0].Matches[0].Groups[1].Value
}
$installedManifest = @(Get-Content -LiteralPath ./azure.yaml)
$sourceManifest = @(git -C $sourcePath show "${base}:azure.yaml")
$current = Read-Template $installedManifest
$expected = Read-Template $sourceManifest
$target = Read-Template (git -C $sourcePath show "${next}:azure.yaml")
$templateName = $expected.Split('@')[0]
if ($current -cne $expected -or $target -cne "$templateName@$($To.Substring(1))") {
    throw 'Template identity or version mismatch. Review the original installation before upgrading.'
}
if ($expected -cne "$templateName@$($From.Substring(1))") {
    # The original public PIM release retained its prerelease template metadata.
    $isHistoricalPimRelease = $From -ceq 'v1.0.0' -and $expected -ceq 'azd-pim@0.1.0' -and
        $base -ceq '8b6d957a51d2f7df64b2d940d89bd2bf24bc049c'
    if (-not $isHistoricalPimRelease) {
        throw 'Template identity or version mismatch. Review the original installation before upgrading.'
    }
    $historicalTag = git -C $sourcePath rev-parse --verify 'refs/tags/v1.0.0'
    if ($historicalTag -cne 'b4d80d75cb05a1f62e574e462465cf6cdffbf52a' -or
        ($installedManifest -join "`n") -cne ($sourceManifest -join "`n")) {
        throw 'The historical PIM upgrade requires the original v1.0.0 tag and its unmodified azure.yaml.'
    }
}
# A source installation includes tracked development files that the deployment ZIP
# omits. Ignore .git and azd-generated metadata when distinguishing the two.
$sourceMarkers = @(git -C $sourcePath ls-tree -r --name-only $base -- .gitattributes BACKLOG.md .github tests)
$isSourceInstall = @($sourceMarkers | Where-Object { Test-Path -LiteralPath $_ -PathType Leaf }).Count -gt 0
$scratch = New-Item -ItemType Directory -Path (Join-Path ([IO.Path]::GetTempPath()) "azd-upgrade-$([guid]::NewGuid())")
$patch = Join-Path $scratch.FullName 'solution.patch'
$patchSource = @('-C', $sourcePath)
$patchBase = $base
try {
    if ($isSourceInstall) {
        # Keep source updates intact while excluding workspace state and CI configuration.
        $paths = @('.', ':(exclude,icase).azure', ':(exclude,icase).github', ':(exclude,icase).env',
            ':(exclude,icase)reports', ':(exclude,icase).azdignore')
        git -C $sourcePath diff --binary --no-renames --no-ext-diff --no-textconv "--output=$patch" $base $next -- @paths
    } else {
        $archiveInventoryScript = 'Get-DeploymentArchivePaths.ps1'
        $targetPaths = @(& (Join-Path $PSScriptRoot $archiveInventoryScript))
        $basePaths = $targetPaths
        if (!(Test-Path -LiteralPath './azd-permissions.json') -and
            -not (git -C $sourcePath ls-tree --name-only $base -- "scripts/$archiveInventoryScript")) {
            # Earlier deployment ZIPs omitted the manifest even when the source contained it.
            $basePaths = @($basePaths | Where-Object { $_ -cne 'azd-permissions.json' })
        }

        foreach ($file in @(git -C $sourcePath ls-tree -r --name-only $base -- @basePaths)) {
            if (!(Test-Path -LiteralPath $file -PathType Leaf)) {
                throw "Deployment ZIP file is missing: '$file'. Restore it from $From before upgrading."
            }
        }

        # Compare the two packaged trees so additions, removals, and changed files
        # form a single patch, including a manifest omitted from an older ZIP.
        $projectedGit = Join-Path $scratch.FullName 'archive-trees'
        git init --quiet --bare $projectedGit
        $sourceObjects = git -C $sourcePath rev-parse --path-format=absolute --git-path objects
        Set-Content -LiteralPath (Join-Path $projectedGit 'objects/info/alternates') -Value $sourceObjects -Encoding utf8NoBOM
        $baseTree = git -C $sourcePath ls-tree $base -- @basePaths | git "--git-dir=$projectedGit" mktree
        $targetTree = git -C $sourcePath ls-tree $next -- @targetPaths | git "--git-dir=$projectedGit" mktree
        git "--git-dir=$projectedGit" diff --binary --no-renames --no-ext-diff --no-textconv "--output=$patch" $baseTree $targetTree
        $patchSource = @("--git-dir=$projectedGit")
        $patchBase = $baseTree
    }
    # Keep the line-ending attributes private and prevent parent repository discovery.
    $gitDir = Join-Path $scratch.FullName 'git'
    git init --quiet --bare $gitDir
    $projectGit = @('-c', 'core.autocrlf=false', "--git-dir=$gitDir", "--work-tree=$projectPath")
    $numstat = Join-Path $scratch.FullName 'numstat'
    $baseFile = Join-Path $scratch.FullName 'base-file'
    git @projectGit apply --numstat -z -- $patch > $numstat
    $attributes = @(
        foreach ($entry in [IO.File]::ReadAllText($numstat).Split([char]0, [StringSplitOptions]::RemoveEmptyEntries)) {
            # Git reports binary patches with dashes instead of numeric line counts.
            if ($entry -notmatch '^[0-9]+\t[0-9]+\t') { continue }
            $relativePath = $entry.Substring($Matches[0].Length)
            $filePath = $projectPath
            foreach ($part in $relativePath.Split('/')) {
                $filePath = [IO.Path]::Combine($filePath, $part)
                $item = Get-Item -LiteralPath $filePath -Force -ErrorAction Ignore
                if (-not $item -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) { break }
            }
            if (-not $item -or $item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) { continue }
            $content = [Text.Encoding]::Latin1.GetString([IO.File]::ReadAllBytes($filePath))
            if ($content -notmatch '\r\n' -or $content -match '(?<!\r)\n|\r(?!\n)|\x00') { continue }

            # A release blob already stored as CRLF needs its original patch bytes.
            if (-not (git --literal-pathspecs @patchSource ls-tree -r --name-only $patchBase -- $relativePath)) { continue }
            git @patchSource cat-file blob "${patchBase}:$relativePath" > $baseFile
            if ([Text.Encoding]::Latin1.GetString([IO.File]::ReadAllBytes($baseFile)).Contains("`r`n")) { continue }

            # Escape the attribute pattern literally before applying Git's C-style quoting.
            $pattern = $relativePath -creplace '[\\*?\[\]]', '\$0'
            $pattern = $pattern.Replace('\', '\\').Replace('"', '\"').Replace("`r", '\r').Replace("`n", '\n').Replace("`t", '\t')
            '"/{0}" text eol=crlf' -f $pattern
        }
    )
    if ($attributes.Count -gt 0) {
        [void] [IO.Directory]::CreateDirectory((Join-Path $gitDir 'info'))
        Set-Content -LiteralPath (Join-Path $gitDir 'info/attributes') -Value $attributes -Encoding utf8NoBOM
    }
    git @projectGit apply --stat -- $patch
    git @projectGit apply --check -- $patch
    if ($Apply) {
        git @projectGit apply -- $patch
        Write-Host 'Local source updated. Review the changed files and release guidance before deploying.'
    } else {
        Write-Host 'Preview only. Review permissions and migration notes, then repeat with -Apply.'
    }
} finally {
    Remove-Item -LiteralPath $scratch.FullName -Recurse -Force
}
