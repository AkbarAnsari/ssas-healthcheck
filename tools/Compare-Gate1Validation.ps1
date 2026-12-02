<#
.SYNOPSIS
Compares local and hosted Gate 1 validation evidence for one executable tree.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [string] $LocalEvidencePath,
    [Parameter(Mandatory)]
    [string] $HostedEvidencePath
)

$ErrorActionPreference = 'Stop'
$schemaPath = Join-Path $PSScriptRoot '../schemas/closure/gate1-validation.schema.json'
foreach ($path in @($LocalEvidencePath, $HostedEvidencePath)) {
    if (-not (Test-Json -LiteralPath $path -SchemaFile $schemaPath -ErrorAction Stop)) {
        throw "Validation evidence does not match its schema: $path"
    }
}
$local = Get-Content -LiteralPath $LocalEvidencePath -Raw | ConvertFrom-Json -AsHashtable
$hosted = Get-Content -LiteralPath $HostedEvidencePath -Raw | ConvertFrom-Json -AsHashtable
if ([string]$local.CommitSha -cne [string]$hosted.CommitSha -or
    [string]$local.TreeSha -cne [string]$hosted.TreeSha) {
    throw 'Local and hosted evidence do not reference the same commit and tree.'
}
foreach ($field in @('Discovered', 'Executed', 'Passed', 'Failed', 'Skipped', 'Inconclusive', 'NotRun', 'CriticalSkipped')) {
    if ([int]$local.TestSuite[$field] -ne [int]$hosted.TestSuite[$field]) {
        throw "Local and hosted test count '$field' differs."
    }
}
if (Compare-Object `
        -ReferenceObject @($local.TestSuite.TestIdentities | Sort-Object) `
        -DifferenceObject @($hosted.TestSuite.TestIdentities | Sort-Object)) {
    throw 'Local and hosted test inventories differ.'
}
if (Compare-Object `
        -ReferenceObject @($local.Checks | ForEach-Object { "$($_.Name):$($_.Status)" } | Sort-Object) `
        -DifferenceObject @($hosted.Checks | ForEach-Object { "$($_.Name):$($_.Status)" } | Sort-Object)) {
    throw 'Local and hosted validation checks differ.'
}
if (-not $local.Determinism.Equivalent -or -not $hosted.Determinism.Equivalent -or
    [string]$local.Determinism.SemanticSnapshotSha256A -cne [string]$hosted.Determinism.SemanticSnapshotSha256A -or
    [string]$local.Determinism.SemanticSnapshotSha256B -cne [string]$hosted.Determinism.SemanticSnapshotSha256B) {
    throw 'Local and hosted semantic snapshots are not equivalent.'
}
[pscustomobject]@{
    Status = 'Equivalent'
    CommitSha = [string]$local.CommitSha
    TreeSha = [string]$local.TreeSha
    TestIdentities = @($local.TestSuite.TestIdentities).Count
    TestsPassed = [int]$local.TestSuite.Passed
    SemanticSnapshotSha256 = [string]$local.Determinism.SemanticSnapshotSha256A
}
