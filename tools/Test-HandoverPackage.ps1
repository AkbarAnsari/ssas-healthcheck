<#
.SYNOPSIS
Verifies extracted toolkit bundle inventory and checksums without live access.
.DESCRIPTION
Run only from an already trusted toolkit source. Rejects links, unsafe paths,
duplicate, missing, changed, and unexpected files, then runs the local
credential-pattern scanner. Checksums are integrity checks, not signatures.
.PARAMETER PackageRoot
Extracted review bundle containing HANDOVER.json and SHA256SUMS.txt.
.EXAMPLE
.\tools\Test-HandoverPackage.ps1 -PackageRoot .
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [string] $PackageRoot
)

$ErrorActionPreference = 'Stop'
$root = (Resolve-Path -LiteralPath $PackageRoot -ErrorAction Stop).Path
$directories = @((Get-Item -LiteralPath $root -Force)) +
    @(Get-ChildItem -LiteralPath $root -Directory -Recurse -Force -ErrorAction Stop)
if (@($directories | Where-Object { $_.Attributes -band [IO.FileAttributes]::ReparsePoint }).Count) {
    throw 'Bundle contains a linked directory.'
}
$manifestPath = Join-Path $root 'SHA256SUMS.txt'
$metadataPath = Join-Path $root 'HANDOVER.json'
foreach ($path in @($manifestPath, $metadataPath)) {
    $item = Get-Item -LiteralPath $path -Force -ErrorAction Stop
    if ($item -isnot [IO.FileInfo] -or $item.Attributes -band [IO.FileAttributes]::ReparsePoint) {
        throw 'Bundle metadata must be regular non-link files.'
    }
}
$expected = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
$null = $expected.Add('SHA256SUMS.txt')
foreach ($line in Get-Content -LiteralPath $manifestPath -ErrorAction Stop) {
    if ($line -cnotmatch '^(?<hash>[0-9a-f]{64})  (?<path>[A-Za-z0-9._/-]+)$') {
        throw 'Malformed bundle checksum entry.'
    }
    $hash, $relative = $Matches.hash, $Matches.path
    if ($relative.StartsWith('/') -or
        @($relative.Split('/') | Where-Object { $_ -in @('', '.', '..') -or $_.EndsWith('.') }).Count -gt 0 -or
        -not $expected.Add($relative)) {
        throw 'Unsafe or duplicate bundle checksum path.'
    }
    $item = Get-Item -LiteralPath (Join-Path $root $relative) -Force -ErrorAction Stop
    if ($item -isnot [IO.FileInfo] -or $item.Attributes -band [IO.FileAttributes]::ReparsePoint -or
        (Get-FileHash -LiteralPath $item.FullName -Algorithm SHA256).Hash.ToLowerInvariant() -cne $hash) {
        throw "Bundle integrity verification failed: $relative"
    }
}
$files = @(Get-ChildItem -LiteralPath $root -File -Recurse -Force -ErrorAction Stop)
if ($files.Count -ne $expected.Count -or
    @($files | Where-Object {
            -not $expected.Contains([IO.Path]::GetRelativePath($root, $_.FullName).Replace('\', '/'))
        }).Count -gt 0) {
    throw 'Bundle contains unexpected files.'
}
$metadata = Get-Content -LiteralPath $metadataPath -Raw | ConvertFrom-Json -AsHashtable
if ($metadata.PackageContractVersion -cne '1.0.0' -or
    $metadata.SourceCommit -cnotmatch '^[0-9a-f]{40}$' -or
    $metadata.SourceWorktreeClean -isnot [bool] -or
    $metadata.ReleaseStatus -cne 'BlockedPendingIndependentReviewAndOwnerApproval' -or
    $metadata.AuthorizedScope -cne 'Offline synthetic validation only' -or
    @($metadata.Files).Count -ne $expected.Count - 2) {
    throw 'Bundle provenance or readiness metadata is invalid.'
}
$declared = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
foreach ($relative in @($metadata.Files)) {
    if ($relative -isnot [string] -or -not $declared.Add($relative) -or
        $relative -in @('HANDOVER.json', 'SHA256SUMS.txt') -or -not $expected.Contains($relative)) {
        throw 'Bundle inventory does not match checksum entries.'
    }
}
foreach ($required in @('docs/HOW_TO_USE.md', 'docs/PACKAGE_GUIDE.md', 'NOTICE.md', 'SECURITY.md',
        'src/SSAS.HealthCheck/SSAS.HealthCheck.psd1', 'src/SSAS.HealthCheck/SSAS.HealthCheck.psm1')) {
    if (-not $declared.Contains($required)) { throw "Required bundle file is missing: $required" }
}
& (Join-Path $PSScriptRoot 'Test-SensitiveData.ps1') -FilePath @($files.FullName) | Out-Null
[pscustomobject]@{
    Status = 'Verified'
    FileCount = $files.Count
    SourceCommit = $metadata.SourceCommit
    SourceWorktreeClean = $metadata.SourceWorktreeClean
    ReleaseStatus = $metadata.ReleaseStatus
}
