<#
.SYNOPSIS
Builds an offline-review bundle from the explicit customer package allowlist.
.DESCRIPTION
Copies only Git-tracked allowlisted files, scans them, writes provenance and
SHA-256 checksums, and verifies the extracted ZIP. An existing output directory
is never overwritten. Creating a bundle does not approve distribution or use.
.PARAMETER OutputDirectory
New directory for the staged package, ZIP, and trusted-channel ZIP checksum.
.EXAMPLE
.\tools\New-HandoverPackage.ps1 -OutputDirectory .\dist\handover-review
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)]
    [string] $OutputDirectory
)

$ErrorActionPreference = 'Stop'
$root = (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot '..')).Path
$output = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutputDirectory)
if (Test-Path -LiteralPath $output) {
    throw 'OutputDirectory already exists; choose a new directory.'
}
$contractPath = Join-Path $root 'config/packaging/customer-package.json'
if (-not (Test-Json -LiteralPath $contractPath `
        -SchemaFile (Join-Path $root 'schemas/packaging/customer-package.schema.json') -ErrorAction Stop)) {
    throw 'Customer package contract is invalid.'
}
$contract = Get-Content -LiteralPath $contractPath -Raw |
    ConvertFrom-Json
$tracked = @(& git -C $root ls-files)
if ($LASTEXITCODE -ne 0) { throw 'Unable to list tracked package inputs.' }
$selected = @($tracked | Where-Object {
        $relative = $_
        $relative -cin @($contract.Files) -or @($contract.Directories | Where-Object {
                $relative.StartsWith("$_/", [StringComparison]::Ordinal)
            }).Count -gt 0
    } | Sort-Object -Unique)
foreach ($required in @($contract.Files) + @($contract.RequiredFiles)) {
    if ($required -cnotin $selected) { throw "Required package input is not tracked: $required" }
}
$sourceCommit = [string](& git -C $root rev-parse HEAD)
if ($LASTEXITCODE -ne 0) { throw 'Unable to resolve source commit.' }
$sourceChanges = @(& git -C $root status --porcelain --untracked-files=all)
if ($LASTEXITCODE -ne 0) { throw 'Unable to inspect source worktree.' }
$module = Import-PowerShellDataFile -LiteralPath (Join-Path $root 'src/SSAS.HealthCheck/SSAS.HealthCheck.psd1')
$packageName = "ssas-healthcheck-$($module.ModuleVersion)-review"
if (-not $PSCmdlet.ShouldProcess($output, 'Build and verify offline handover review bundle')) { return }

$stage = Join-Path $output $packageName
$null = New-Item -ItemType Directory -Path $stage -ErrorAction Stop
foreach ($relative in $selected) {
    $source = Join-Path $root $relative
    $item = Get-Item -LiteralPath $source -Force -ErrorAction Stop
    if ($item -isnot [IO.FileInfo] -or $item.Attributes -band [IO.FileAttributes]::ReparsePoint) {
        throw "Package input must be a regular non-link file: $relative"
    }
    $destination = Join-Path $stage $relative
    $null = New-Item -ItemType Directory -Path (Split-Path -Parent $destination) -Force -ErrorAction Stop
    Copy-Item -LiteralPath $source -Destination $destination -ErrorAction Stop
}
# The source marker distinguishes an uncommitted offline preview from a commit-bound build.
$metadata = [ordered]@{
    PackageContractVersion = [string]$contract.PackageContractVersion
    ModuleVersion = [string]$module.ModuleVersion
    SourceCommit = $sourceCommit.Trim()
    SourceWorktreeClean = $sourceChanges.Count -eq 0
    ReleaseStatus = 'BlockedPendingIndependentReviewAndOwnerApproval'
    AuthorizedScope = 'Offline synthetic validation only'
    Files = @($selected)
}
$metadata | ConvertTo-Json -Depth 10 |
    Set-Content -LiteralPath (Join-Path $stage 'HANDOVER.json') -Encoding utf8 -ErrorAction Stop
$checksums = foreach ($file in Get-ChildItem -LiteralPath $stage -Recurse -File | Sort-Object FullName) {
    $relative = [IO.Path]::GetRelativePath($stage, $file.FullName).Replace('\', '/')
    '{0}  {1}' -f (Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash.ToLowerInvariant(), $relative
}
$checksums | Set-Content -LiteralPath (Join-Path $stage 'SHA256SUMS.txt') -Encoding utf8 -ErrorAction Stop
& (Join-Path $stage 'tools/Test-HandoverPackage.ps1') -PackageRoot $stage | Out-Null
$zip = Join-Path $output "$packageName.zip"
Compress-Archive -LiteralPath $stage -DestinationPath $zip -ErrorAction Stop
$extracted = Join-Path $output 'verification'
try {
    Expand-Archive -LiteralPath $zip -DestinationPath $extracted -ErrorAction Stop
    & (Join-Path $extracted "$packageName/tools/Test-HandoverPackage.ps1") `
        -PackageRoot (Join-Path $extracted $packageName) | Out-Null
}
finally {
    if (Test-Path -LiteralPath $extracted) {
        Remove-Item -LiteralPath $extracted -Recurse -Force -ErrorAction Stop
    }
}
$zipHash = (Get-FileHash -LiteralPath $zip -Algorithm SHA256).Hash.ToLowerInvariant()
"$zipHash  $packageName.zip" | Set-Content -LiteralPath "$zip.sha256" -Encoding utf8 -ErrorAction Stop
[pscustomobject]@{
    PackageRoot = $stage
    ArchivePath = $zip
    Sha256 = $zipHash
    SourceCommit = $metadata.SourceCommit
    SourceWorktreeClean = $metadata.SourceWorktreeClean
    ReleaseStatus = $metadata.ReleaseStatus
    FileCount = $selected.Count + 2
}
