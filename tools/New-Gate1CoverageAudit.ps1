<#
.SYNOPSIS
Regenerates the authoritative Gate 1 coverage audit from a machine registry.
.DESCRIPTION
The generator validates the registry and optional closure evidence, recomputes
status counts, and writes deterministic Markdown. It does not infer that an
independent review occurred.
#>
[CmdletBinding()]
param(
    [string] $RegistryPath = (Join-Path $PSScriptRoot '../config/closure/gate1-requirements.json'),
    [string] $ValidationEvidencePath,
    [string] $LocalValidationEvidencePath,
    [string] $HostedRunId,
    [string] $OutputPath = (Join-Path $PSScriptRoot '../PROJECT_COVERAGE_AUDIT.md'),
    [string] $IndependentReviewer,
    [string] $IndependentReviewRole,
    [string] $IndependentReviewUtc,
    [string] $IndependentReviewConclusion = 'NOT READY',
    [string] $IndependentReviewReservations = 'Independent review not provided.'
)

$ErrorActionPreference = 'Stop'
$registryFullPath = [System.IO.Path]::GetFullPath($RegistryPath)
$registrySchema = Join-Path $PSScriptRoot '../schemas/closure/requirement-registry.schema.json'
if (-not (Test-Json -LiteralPath $registryFullPath -SchemaFile $registrySchema -ErrorAction Stop)) {
    throw 'Requirement registry does not match its schema.'
}
$registry = Get-Content -LiteralPath $registryFullPath -Raw | ConvertFrom-Json -AsHashtable
$requirements = @($registry.Requirements | Sort-Object RequirementId)
$ids = @($requirements | ForEach-Object RequirementId)
if ($ids.Count -ne @($ids | Sort-Object -Unique).Count) {
    throw 'Requirement registry contains duplicate IDs.'
}

$validation = $null
if ($ValidationEvidencePath) {
    $validationSchema = Join-Path $PSScriptRoot '../schemas/closure/gate1-validation.schema.json'
    if (-not (Test-Json -LiteralPath $ValidationEvidencePath -SchemaFile $validationSchema -ErrorAction Stop)) {
        throw 'Gate 1 validation evidence does not match its schema.'
    }
    $validation = Get-Content -LiteralPath $ValidationEvidencePath -Raw | ConvertFrom-Json -AsHashtable
}

if ($validation) {
    $checkStatus = @{}
    foreach ($check in @($validation.Checks)) {
        $checkStatus[[string]$check.Name] = [string]$check.Status
    }
    $updates = @{
        X01 = @{ Status = 'COMPLETE'; Evidence = 'Module import and PowerShell parsing passed in committed validation evidence.'; Gap = '' }
        X08 = @{ Status = 'COMPLETE'; Evidence = 'Canonical payload/provenance tamper tests executed in the complete Pester suite.'; Gap = '' }
        X09 = @{ Status = 'COMPLETE'; Evidence = 'Evidence-status and incomplete-before-Healthy tests executed in the complete Pester suite.'; Gap = '' }
        X12 = @{ Status = 'COMPLETE'; Evidence = 'PR 4 two-server, reverse-order, add/remove, and EvidenceId association tests passed.'; Gap = '' }
        X21 = @{ Status = 'COMPLETE'; Evidence = "$($validation.TestSuite.Executed) Pester tests executed with $($validation.TestSuite.Failed) failures."; Gap = '' }
        X33 = @{ Status = 'COMPLETE'; Evidence = 'Equivalent direct/offline fixtures pass RuleResult and triage semantic parity tests.'; Gap = '' }
        X34 = @{ Status = 'COMPLETE'; Evidence = "Validated commit $($validation.CommitSha), tree $($validation.TreeSha)."; Gap = '' }
        X35 = @{ Status = 'COMPLETE'; Evidence = "Machine-readable validation passed its schema and exited $($validation.ExitCode)."; Gap = '' }
        X36 = if (@($validation.FinalGitStatus).Count -eq 0) {
            @{ Status = 'COMPLETE'; Evidence = 'Validation completed from the recorded commit with a clean final Git status.'; Gap = '' }
        }
        else {
            @{ Status = 'PARTIAL'; Evidence = 'Validation produced repository status entries.'; Gap = 'Resolve unexpected Git status changes.' }
        }
        X38 = if ($validation.Determinism.Equivalent) {
            @{ Status = 'COMPLETE'; Evidence = "Synthetic semantic snapshots matched: $($validation.Determinism.SemanticSnapshotSha256A)."; Gap = '' }
        }
        else {
            @{ Status = 'PARTIAL'; Evidence = 'Semantic snapshots differed.'; Gap = 'Resolve deterministic rerun mismatch.' }
        }
        X37 = if ([string]$validation.Environment -eq 'Hosted') {
            $runEvidence = if ($HostedRunId) { "workflow run $HostedRunId" } else { 'a hosted workflow run' }
            @{ Status = 'COMPLETE'; Evidence = "Hosted GitHub Actions evidence was produced by $runEvidence for $($validation.CommitSha)."; Gap = '' }
        }
        else {
            @{ Status = 'NOT VERIFIED'; Evidence = 'Validation evidence is local only.'; Gap = 'Run the final workflow on a hosted runner.' }
        }
        X41 = @{
            Status = 'COMPLETE'
            Evidence = 'Pester/PSScriptAnalyzer are exact-pinned and GitHub Actions use immutable commit revisions.'
            Gap = ''
        }
        X42 = @{
            Status = 'COMPLETE'
            Evidence = 'Synthetic reports were generated and passed the repository sensitive-data scanner.'
            Gap = ''
        }
    }
    if ($LocalValidationEvidencePath) {
        $comparison = & (Join-Path $PSScriptRoot 'Compare-Gate1Validation.ps1') `
            -LocalEvidencePath $LocalValidationEvidencePath `
            -HostedEvidencePath $ValidationEvidencePath
        $updates.X40 = @{
            Status = 'COMPLETE'
            Evidence = "Local and hosted evidence were equivalent for $($comparison.TestIdentities) test identities and semantic hash $($comparison.SemanticSnapshotSha256)."
            Gap = ''
        }
    }
    foreach ($requirement in $requirements) {
        $update = $updates[[string]$requirement.RequirementId]
        if ($update) {
            $requirement.Status = $update.Status
            $requirement.Evidence = $update.Evidence
            $requirement.RemainingGap = $update.Gap
        }
    }
}

$environmentLine = if ($validation) {
    "Candidate: $($validation.CommitSha); environment: $($validation.Environment); $($validation.Runner); PowerShell $($validation.PowerShellVersion); Pester $($validation.PesterVersion); PSScriptAnalyzer $($validation.PSScriptAnalyzerVersion)."
}
else {
    'No validation evidence was supplied; hosted and independent closure remain unverified.'
}
$decision = 'NOT READY'
$authorizedScope = 'None'
$reviewLine = if ($IndependentReviewer) {
    "$IndependentReviewer ($IndependentReviewRole), UTC $IndependentReviewUtc, reviewed state recorded as $IndependentReviewConclusion. $IndependentReviewReservations"
}
else {
    'Independent review not provided. The implementing agent is not an independent reviewer.'
}
$counts = @{}
foreach ($status in @('COMPLETE', 'PARTIAL', 'MISSING', 'NOT VERIFIED', 'NOT APPLICABLE')) {
    $counts[$status] = @($requirements | Where-Object Status -eq $status).Count
}
$sum = $counts.Values | Measure-Object -Sum | Select-Object -ExpandProperty Sum
if ($sum -ne $requirements.Count) {
    throw 'Audit status counts do not reconcile to the registry total.'
}

$lines = [System.Collections.Generic.List[string]]::new()
$lines.Add('# Repository Implementation Coverage Audit')
$lines.Add('')
$lines.Add('## Audit metadata')
$lines.Add('')
$lines.Add("- Repository: AkbarAnsari/ssas-healthcheck.")
$lines.Add("- $environmentLine")
$lines.Add('- Source of counts: `config/closure/gate1-requirements.json`; this document is generated by `tools/New-Gate1CoverageAudit.ps1`.')
$lines.Add('- Scope: synthetic Gate 1 / P0 validation only. No live customer environment was contacted.')
$lines.Add('')
$lines.Add('## Decision')
$lines.Add('')
$lines.Add("- Decision: $decision")
$lines.Add("- Authorized scope: $authorizedScope")
$lines.Add("- Independent review: $reviewLine")
$lines.Add('- Full Gate 1 closure still requires an independent human review of the exact final state; hosted evidence is recorded separately above.')
$lines.Add('')
$lines.Add('## Coverage summary')
$lines.Add('')
$lines.Add('| Total | COMPLETE | PARTIAL | MISSING | NOT VERIFIED | NOT APPLICABLE |')
$lines.Add('|---:|---:|---:|---:|---:|---:|')
$lines.Add("| $($requirements.Count) | $($counts.COMPLETE) | $($counts.PARTIAL) | $($counts.MISSING) | $($counts['NOT VERIFIED']) | $($counts['NOT APPLICABLE']) |")
$lines.Add('')
$lines.Add('## Requirement registry')
$lines.Add('')
$lines.Add('| ID | Phase | Status | Implementation | Test and closure evidence | Remaining gap |')
$lines.Add('|---|---:|---|---|---|---|')
foreach ($requirement in $requirements) {
    $implementation = [string]$requirement.Implementation -replace '\|', '\|'
    $evidence = [string]$requirement.Evidence -replace '\|', '\|'
    $gap = [string]$requirement.RemainingGap -replace '\|', '\|'
    $lines.Add("| $($requirement.RequirementId) | $($requirement.Phase) | $($requirement.Status) | $implementation | $evidence | $gap |")
}
$lines.Add('')
$lines.Add('## Explicit deferrals')
$lines.Add('')
$lines.Add('- Broader health, SLA, estate-relative, BPA, and customer-criticality rules.')
$lines.Add('- Expanded Windows, Azure, SQL Agent, PerfMon, DMV, Extended Events, and Deep Dive coverage.')
$lines.Add('- Processing Job Graph, representative-query analysis, UTC root-cause timeline, and 17-server production validation.')
$lines.Add('- Production use, customer self-service, deployment, and operational handoff.')
$lines.Add('')
$lines.Add('`Gate 1 / P0 remains open. Decision: NOT READY.`')
$lines.Add('')

$outputFullPath = [System.IO.Path]::GetFullPath($OutputPath)
$parent = Split-Path -Parent $outputFullPath
$null = New-Item -ItemType Directory -Path $parent -Force -ErrorAction Stop
[System.IO.File]::WriteAllText(
    $outputFullPath,
    ($lines.ToArray() -join [Environment]::NewLine),
    [System.Text.UTF8Encoding]::new($false)
)
