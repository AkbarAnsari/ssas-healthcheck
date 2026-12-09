function Publish-SsasHealthExecutiveSummary {
    <#
    .SYNOPSIS
    Publishes an evidence-traceable executive and server assessment report.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)] [string] $PackageRoot,
        [string] $AssessmentContextPath,
        [string] $JobId,
        [string] $OperationalOutputRoot
    )

    $root = Get-SsasHealthFullPath -Path $PackageRoot
    $null = $AssessmentContextPath
    $normalized = Join-Path $root 'normalized/1.0.0'
    $verified = Read-SsasHealthVerifiedCanonicalEvidence -CanonicalPath (Join-Path $normalized 'canonical-evidence.json')
    $completeness = Read-SsasHealthJson -Path (Join-Path $normalized 'completeness.json')
    $triage = Read-SsasHealthJson -Path (Join-Path $normalized 'triage.json')
    $findings = Read-SsasHealthJson -Path (Join-Path $normalized 'findings.json')
    $recommendations = Read-SsasHealthJson -Path (Join-Path $normalized 'recommendations.json')
    $executionStatus = if ($JobId -and $OperationalOutputRoot) {
        (Get-SsasHealthJobStatus -OperationalOutputRoot $OperationalOutputRoot -JobId $JobId).JobStatus
    } else { $null }
    $diagnosticPath = Join-Path $root 'reports/diagnostic-correlation.json'
    $diagnostics = if (Test-Path -LiteralPath $diagnosticPath -PathType Leaf) { Read-SsasHealthJson -Path $diagnosticPath } else { $null }
    $decisions = @($triage.Decisions)
    $assessmentCompleteness = if (@($decisions | Where-Object { -not $_.AssessmentComplete }).Count -eq 0) { 'Complete' }
        elseif (@($decisions | Where-Object AssessmentComplete).Count -eq 0) { 'Incomplete' } else { 'Mixed' }
    $assessmentStatus = if (@($decisions.AssessmentOutcome | Sort-Object -Unique).Count -eq 1) {
        [string]($decisions[0].AssessmentOutcome)
    } else { 'Mixed' }
    $evidenceIds = @($findings.Findings.EvidenceIds + $decisions.EvidenceIds | Sort-Object -Unique)
    $executiveFindings = @($findings.Findings | Sort-Object Severity, ServerId | Select-Object -First 20 | ForEach-Object {
        [ordered]@{
            FindingId = $_.FindingId; RuleId = $_.RuleId; ServerId = $_.ServerId
            Severity = $_.Severity; Category = $_.Category; ObservedValue = $_.ObservedValue
            ExpectedValue = $_.ExpectedValue; EvidenceIds = @($_.EvidenceIds)
            Classification = 'RuleEvaluation'; RecommendationId = (@($recommendations.Recommendations |
                Where-Object FindingId -eq $_.FindingId | ForEach-Object RecommendationId) | Select-Object -First 1)
        }
    })
    $executive = [ordered]@{
        ReportSchemaVersion = '2.0.0'; RunId = $verified.Canonical.RunId; GeneratedAtUtc = [DateTime]::UtcNow.ToString('o')
        ExecutionStatus = $executionStatus; AssessmentStatus = $assessmentStatus
        EvidenceCompleteness = $completeness.Status; AssessmentCompleteness = $assessmentCompleteness
        Counts = [ordered]@{
            Server = $decisions.Count; Healthy = @($decisions | Where-Object AssessmentOutcome -eq Healthy).Count
            Review = @($decisions | Where-Object AssessmentOutcome -eq Review).Count
            DeepDive = @($decisions | Where-Object AssessmentOutcome -eq DeepDive).Count
            Incomplete = @($decisions | Where-Object AssessmentOutcome -eq Incomplete).Count
            Finding = @($findings.Findings).Count; Recommendation = @($recommendations.Recommendations).Count
        }
        ExecutiveFindings = $executiveFindings
        Caveats = @(
            'Execution status is operational and is not a health verdict.'
            'Observed data, derived measurements, rule evaluations, diagnostic inference and recommendations are separate report classes.'
            'Diagnostic inference is non-causal unless explicitly supported by multiple independent evidence streams.'
            'AAS file-target XEvent compatibility and live environment validation remain NotVerified where no evidence exists.'
        )
        EvidenceIds = $evidenceIds
        Classification = [ordered]@{
            ObservedData = $true; DerivedMeasurements = $true; RuleEvaluation = $true
            DiagnosticInference = $null -ne $diagnostics; Recommendations = $true
        }
    }
    $servers = foreach ($decision in $decisions) {
        $serverCompleteness = @($completeness.Servers | Where-Object ServerId -eq $decision.ServerId)[0]
        $serverFindings = @($findings.Findings | Where-Object ServerId -eq $decision.ServerId)
        $serverRecommendations = @($recommendations.Recommendations | Where-Object ServerId -eq $decision.ServerId)
        $diagnostic = if ($diagnostics) { @($diagnostics.Servers | Where-Object ServerId -eq $decision.ServerId)[0] } else { $null }
        [ordered]@{
            ServerId = $decision.ServerId; InstanceId = $decision.InstanceId; Platform = $serverCompleteness.Platform
            EvidenceCompleteness = $serverCompleteness.Status; AssessmentCompleteness = $decision.AssessmentComplete
            AssessmentOutcome = $decision.AssessmentOutcome; Confidence = $decision.Confidence
            EvidenceCount = $serverCompleteness.ArtifactCount; FindingCount = $serverFindings.Count
            RecommendationCount = $serverRecommendations.Count
            DiagnosticStatus = if ($diagnostic) { $diagnostic.LikelyBottleneck.Classification } else { 'NotAvailable' }
            EvidenceIds = @($decision.EvidenceIds)
        }
    }
    $serverSummary = [ordered]@{ ReportSchemaVersion = '1.0.0'; RunId = $verified.Canonical.RunId; Servers = @($servers) }
    if (-not $PSCmdlet.ShouldProcess($root, 'Publish executive and server assessment reports')) { return }
    $reports = Join-Path $root 'reports'
    $null = New-Item -ItemType Directory -Path $reports -Force
    $executivePath = Join-Path $reports 'executive-summary.json'
    $serverPath = Join-Path $reports 'server-assessment-summary.json'
    Write-SsasHealthJson -InputObject $executive -Path $executivePath
    Write-SsasHealthJson -InputObject $serverSummary -Path $serverPath
    $executiveSchema = Join-Path $PSScriptRoot '../../../schemas/reports/executive-summary.schema.json'
    $serverSchema = Join-Path $PSScriptRoot '../../../schemas/reports/server-assessment-summary.schema.json'
    if (-not (Test-Json -LiteralPath $executivePath -SchemaFile $executiveSchema -ErrorAction Stop) -or
        -not (Test-Json -LiteralPath $serverPath -SchemaFile $serverSchema -ErrorAction Stop)) {
        throw [IO.InvalidDataException]::new('Generated executive reports do not match their schemas.')
    }
    @($servers | Select-Object ServerId, InstanceId, Platform, EvidenceCompleteness, AssessmentCompleteness,
        AssessmentOutcome, Confidence, EvidenceCount, FindingCount, RecommendationCount, DiagnosticStatus,
        @{Name='EvidenceIds';Expression={@($_.EvidenceIds) -join ';'}}) |
        Export-Csv -LiteralPath (Join-Path $reports 'server-assessment-summary.csv') -Encoding utf8
    [pscustomobject]@{ Status = 'Succeeded'; ExecutivePath = $executivePath; ServerSummaryPath = $serverPath }
}
