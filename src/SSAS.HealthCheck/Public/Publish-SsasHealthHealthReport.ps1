function Publish-SsasHealthHealthReport {
    <#
    .SYNOPSIS
    Creates CSV, JSON, and HTML reports from canonical package outputs.

    .DESCRIPTION
    Baseline reports are rendered from validated normalized data. Deep Dive
    summaries are separately derived from manifest-verified raw evidence.

    .OUTPUTS
    PSCustomObject with report paths and descriptive estate/Deep Dive results.

    .NOTES
    Revalidates server decisions, findings and evidence before rendering.
    Writes derived reports only; no recommendation or imported artifact is executed.

    .PARAMETER PackageRoot
    Root directory of the evidence package.

    .EXAMPLE
    Publish-SsasHealthHealthReport -PackageRoot .\EvidencePack
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string] $PackageRoot
    )

    $root = Get-SsasHealthFullPath -Path $PackageRoot
    $normalizedRoot = Join-Path $root 'normalized/1.0.0'
    $canonicalPath = Join-Path $normalizedRoot 'canonical-evidence.json'
    $completenessPath = Join-Path $normalizedRoot 'completeness.json'
    $ruleResultsPath = Join-Path $normalizedRoot 'rule-results.json'
    $triagePath = Join-Path $normalizedRoot 'triage.json'
    $findingsPath = Join-Path $normalizedRoot 'findings.json'
    $recommendationsPath = Join-Path $normalizedRoot 'recommendations.json'
    $null = Test-SsasHealthEvidenceCompleteness -PackageRoot $root
    $verifiedCanonical = Read-SsasHealthVerifiedCanonicalEvidence -CanonicalPath $canonicalPath
    foreach ($required in @($canonicalPath, $completenessPath, $ruleResultsPath, $triagePath, $findingsPath, $recommendationsPath)) {
        if (-not (Test-Path -LiteralPath $required -PathType Leaf)) {
            throw [System.IO.FileNotFoundException]::new("Required normalized dataset is missing: $required")
        }
        if ((Get-Item -LiteralPath $required -ErrorAction Stop).Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
            throw [System.IO.InvalidDataException]::new("Normalized report input cannot be a symbolic link or reparse point: $required")
        }
    }

    $canonicalSchemaPath = Join-Path $PSScriptRoot '../../../schemas/canonical/canonical-evidence.schema.json'
    $completenessSchemaPath = Join-Path $PSScriptRoot '../../../schemas/canonical/completeness.schema.json'
    $ruleResultsSchemaPath = Join-Path $PSScriptRoot '../../../schemas/canonical/rule-results.schema.json'
    $triageSchemaPath = Join-Path $PSScriptRoot '../../../schemas/canonical/triage.schema.json'
    $findingsSchemaPath = Join-Path $PSScriptRoot '../../../schemas/canonical/findings.schema.json'
    $recommendationsSchemaPath = Join-Path $PSScriptRoot '../../../schemas/canonical/recommendations.schema.json'
    foreach ($check in @(
            @{ Path = $canonicalPath; Schema = $canonicalSchemaPath; Name = 'canonical evidence' },
            @{ Path = $completenessPath; Schema = $completenessSchemaPath; Name = 'completeness' },
            @{ Path = $ruleResultsPath; Schema = $ruleResultsSchemaPath; Name = 'rule results' },
            @{ Path = $triagePath; Schema = $triageSchemaPath; Name = 'triage' },
            @{ Path = $findingsPath; Schema = $findingsSchemaPath; Name = 'findings' },
            @{ Path = $recommendationsPath; Schema = $recommendationsSchemaPath; Name = 'recommendations' }
        )) {
        try {
            $schemaValid = Test-Json -LiteralPath $check.Path -SchemaFile $check.Schema -ErrorAction Stop
        }
        catch {
            throw [System.IO.InvalidDataException]::new("Report input $($check.Name) does not match its schema.", $_.Exception)
        }
        if (-not $schemaValid) {
            throw [System.IO.InvalidDataException]::new("Report input $($check.Name) does not match its schema.")
        }
    }

    $canonical = $verifiedCanonical.Canonical
    $completeness = Read-SsasHealthVerifiedCompleteness `
        -CompletenessPath $completenessPath `
        -VerifiedCanonical $verifiedCanonical
    $ruleResults = Read-SsasHealthVerifiedRuleResultSet `
        -RuleResultsPath $ruleResultsPath `
        -VerifiedCanonical $verifiedCanonical
    $triage = Read-SsasHealthVerifiedTriage `
        -TriagePath $triagePath `
        -Completeness $completeness `
        -RuleResults $ruleResults
    $findingDocument = Read-SsasHealthJson -Path $findingsPath
    $recommendationDocument = Read-SsasHealthJson -Path $recommendationsPath
    if ([string]$completeness.RunId -cne [string]$canonical.RunId -or
        [string]$triage.RunId -cne [string]$canonical.RunId -or
        [string]$findingDocument.RunId -cne [string]$canonical.RunId -or
        [string]$recommendationDocument.RunId -cne [string]$canonical.RunId) {
        throw [System.IO.InvalidDataException]::new('Report inputs do not share the same RunId.')
    }
    $completenessByServer = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($serverCompleteness in @($completeness.Servers)) {
        $completenessByServer.Add([string]$serverCompleteness.ServerId, $serverCompleteness)
    }
    foreach ($decision in @($triage.Decisions)) {
        $serverCompleteness = $null
        if (-not $completenessByServer.TryGetValue([string]$decision.ServerId, [ref]$serverCompleteness) -or
            (([string]$serverCompleteness.Status -eq 'Complete') -ne ([string]$decision.Status -ne 'Incomplete'))) {
            throw [System.IO.InvalidDataException]::new("Triage status conflicts with verified completeness for server '$($decision.ServerId)'.")
        }
    }
    if (@($findingDocument.Findings).Count -ne @($recommendationDocument.Recommendations).Count) {
        throw [System.IO.InvalidDataException]::new('Every finding must have exactly one human-review recommendation.')
    }
    $findingById = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::Ordinal)
    $findingPairs = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    $failedRuleByPair = @{}
    foreach ($result in @($ruleResults.Results | Where-Object { -not $_.Passed })) {
        $pair = "$($result.ServerId.Length):$($result.ServerId)$($result.RuleId)"
        $failedRuleByPair[$pair] = $result
    }
    $inventoryByServer = @{}
    foreach ($server in @($verifiedCanonical.Inventory)) {
        $inventoryByServer[[string]$server.ServerId] = $server
    }
    foreach ($finding in @($findingDocument.Findings)) {
        $serverId = [string]$finding.ServerId
        $pair = "$($serverId.Length):$serverId$($finding.RuleId)"
        $ruleResult = $failedRuleByPair[$pair]
        if (-not $findingPairs.Add($pair) -or
            -not $inventoryByServer.ContainsKey($serverId) -or
            $null -eq $ruleResult -or
            [string]$finding.InstanceId -cne [string]$inventoryByServer[$serverId].InstanceId -or
            [string]$finding.Title -cne [string]$ruleResult.Title -or
            [string]$finding.Severity -cne [string]$ruleResult.Severity -or
            (Compare-Object -ReferenceObject @($finding.EvidenceIds) -DifferenceObject @($ruleResult.EvidenceIds))) {
            throw [System.IO.InvalidDataException]::new("Finding does not match its verified server rule result: $pair")
        }
        $findingById.Add([string]$finding.FindingId, $finding)
    }
    if ($findingPairs.Count -ne $failedRuleByPair.Count) {
        throw [System.IO.InvalidDataException]::new('Findings do not include exactly one record for every failed server/rule association.')
    }
    $recommendationIds = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    $recommendedFindingIds = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    foreach ($recommendation in @($recommendationDocument.Recommendations)) {
        $finding = $null
        if (-not $recommendationIds.Add([string]$recommendation.RecommendationId) -or
            -not $recommendedFindingIds.Add([string]$recommendation.FindingId) -or
            -not $findingById.TryGetValue([string]$recommendation.FindingId, [ref]$finding) -or
            [string]$finding.ServerId -cne [string]$recommendation.ServerId -or
            [string]$finding.InstanceId -cne [string]$recommendation.InstanceId -or
            [string]$finding.RuleId -cne [string]$recommendation.RuleId -or
            (Compare-Object -ReferenceObject @($finding.EvidenceIds) -DifferenceObject @($recommendation.EvidenceIds))) {
            throw [System.IO.InvalidDataException]::new("Recommendation does not match its finding: $($recommendation.RecommendationId)")
        }
    }
    $decisions = @($triage.Decisions | Sort-Object ServerId)
    $findings = @($findingDocument.Findings | Sort-Object ServerId, Severity, RuleId, FindingId)
    $recommendations = @($recommendationDocument.Recommendations | Sort-Object ServerId, Priority, RuleId, RecommendationId)
    $reportsRoot = Join-Path $root 'reports'
    $null = New-Item -ItemType Directory -Path $reportsRoot -Force -ErrorAction Stop

    $summary = [ordered]@{
        ReportSchemaVersion = '1.0.0'
        RunId               = [string]$canonical.RunId
        Completeness        = [string]$completeness.Status
        ServerCount         = $decisions.Count
        HealthyCount        = @($decisions | Where-Object Status -eq 'Healthy').Count
        ReviewCount         = @($decisions | Where-Object Status -eq 'Review').Count
        DeepDiveCount       = @($decisions | Where-Object Status -eq 'DeepDive').Count
        IncompleteCount     = @($decisions | Where-Object Status -eq 'Incomplete').Count
        EvidenceCount       = @($canonical.Evidence).Count
        FindingCount        = $findings.Count
        RecommendationCount = $recommendations.Count
        Decisions           = $decisions
        Findings            = $findings
        Recommendations     = $recommendations
    }
    Write-SsasHealthJson -InputObject $summary -Path (Join-Path $reportsRoot 'assessment-summary.json')
    $decisions | Select-Object ServerId, InstanceId, Status, Score, Confidence,
        @{ Name = 'RuleIds'; Expression = { $_.RuleIds -join ';' } },
        @{ Name = 'EvidenceIds'; Expression = { $_.EvidenceIds -join ';' } } |
        Export-Csv -LiteralPath (Join-Path $reportsRoot 'triage-register.csv') -Encoding utf8
    @($canonical.Evidence | Sort-Object ServerId, RelativePath) |
        Select-Object EvidenceId, RunId, ServerId, InstanceId, Kind, RelativePath, SourceSha256, Status, ParseStatus |
        Export-Csv -LiteralPath (Join-Path $reportsRoot 'evidence-index.csv') -Encoding utf8
    @($findings | ForEach-Object {
            [pscustomobject]@{
                FindingId = $_.FindingId
                ServerId = $_.ServerId
                InstanceId = $_.InstanceId
                RuleId = $_.RuleId
                Title = ConvertTo-SsasHealthSafeComparisonCsvText -Value $_.Title
                Description = ConvertTo-SsasHealthSafeComparisonCsvText -Value $_.Description
                Severity = $_.Severity
                Confidence = $_.Confidence
                Status = $_.Status
                EvidenceIds = $_.EvidenceIds -join ';'
            }
        }) | Export-Csv -LiteralPath (Join-Path $reportsRoot 'findings-register.csv') -Encoding utf8
    @($recommendations | ForEach-Object {
            [pscustomobject]@{
                RecommendationId = $_.RecommendationId
                FindingId = $_.FindingId
                ServerId = $_.ServerId
                InstanceId = $_.InstanceId
                RuleId = $_.RuleId
                Priority = $_.Priority
                Text = ConvertTo-SsasHealthSafeComparisonCsvText -Value $_.Text
                ReviewStatus = $_.ReviewStatus
                EvidenceIds = $_.EvidenceIds -join ';'
            }
        }) | Export-Csv -LiteralPath (Join-Path $reportsRoot 'recommendations-register.csv') -Encoding utf8

    $rows = foreach ($decision in $decisions) {
        $statusText = if ($decision.Status -eq 'DeepDive') { 'Deep Dive' } else { [string]$decision.Status }
        $escapedServer = [System.Net.WebUtility]::HtmlEncode([string]$decision.ServerId)
        $escapedInstance = [System.Net.WebUtility]::HtmlEncode([string]$decision.InstanceId)
        $escapedStatus = [System.Net.WebUtility]::HtmlEncode($statusText)
        "<tr><td>$escapedServer</td><td>$escapedInstance</td><td>$escapedStatus</td><td>$($decision.Score)</td><td>$([System.Net.WebUtility]::HtmlEncode([string]$decision.Confidence))</td></tr>"
    }
    $findingRows = foreach ($finding in $findings) {
        $cells = @(
            $finding.ServerId, $finding.InstanceId, $finding.Title, $finding.Description, $finding.Severity,
            $finding.Confidence, $finding.Status, ($finding.EvidenceIds -join ', ')
        ) | ForEach-Object { [System.Net.WebUtility]::HtmlEncode([string]$_) }
        "<tr><td>$($cells -join '</td><td>')</td></tr>"
    }
    $recommendationRows = foreach ($recommendation in $recommendations) {
        $cells = @(
            $recommendation.ServerId, $recommendation.InstanceId, $recommendation.RuleId, $recommendation.Priority,
            $recommendation.Text, $recommendation.ReviewStatus, ($recommendation.EvidenceIds -join ', ')
        ) | ForEach-Object { [System.Net.WebUtility]::HtmlEncode([string]$_) }
        "<tr><td>$($cells -join '</td><td>')</td></tr>"
    }
    $html = @"
<!doctype html>
<html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
<title>SSAS assessment $([System.Net.WebUtility]::HtmlEncode([string]$canonical.RunId))</title>
<style>body{font:15px system-ui,sans-serif;max-width:1100px;margin:2rem auto;padding:0 1rem;color:#17212b}table{border-collapse:collapse;width:100%}th,td{border:1px solid #ccd4dc;padding:.55rem;text-align:left}th{background:#edf2f7}.notice{padding:1rem;background:#fff4d6}</style></head>
<body><h1>SSAS assessment</h1><p>Run: $([System.Net.WebUtility]::HtmlEncode([string]$canonical.RunId))</p>
<p>Evidence completeness: $([System.Net.WebUtility]::HtmlEncode([string]$completeness.Status)); evidence items: $(@($canonical.Evidence).Count)</p>
<div class="notice">Candidate triage and advisory recommendations require qualified human review. Recommendations are non-executable and do not certify optimal configuration.</div>
<h2>Server summary</h2><table><thead><tr><th>Server</th><th>Instance</th><th>Status</th><th>Score</th><th>Confidence</th></tr></thead><tbody>$($rows -join "`n")</tbody></table>
<h2>Findings ($($findings.Count))</h2><table><thead><tr><th>Server</th><th>Instance</th><th>Finding</th><th>Description</th><th>Severity</th><th>Confidence</th><th>Status</th><th>Evidence IDs</th></tr></thead><tbody>$($findingRows -join "`n")</tbody></table>
<h2>Recommendations ($($recommendations.Count))</h2><table><thead><tr><th>Server</th><th>Instance</th><th>Rule</th><th>Priority</th><th>Advisory text</th><th>Review status</th><th>Evidence IDs</th></tr></thead><tbody>$($recommendationRows -join "`n")</tbody></table>
</body></html>
"@
    [System.IO.File]::WriteAllText((Join-Path $reportsRoot 'assessment-review.html'), $html, [System.Text.UTF8Encoding]::new($false))

    $estateComparison = New-SsasHealthEstateComparisonReport -PackageRoot $root
    $deepDiveAnalysis = New-SsasHealthDeepDiveAnalysisReport `
        -PackageRoot $root `
        -VerifiedCanonical $verifiedCanonical `
        -Triage $triage `
        -FindingDocument $findingDocument
    $reportPaths = [System.Collections.Generic.List[string]]::new()
    $reportPaths.Add((Join-Path $reportsRoot 'assessment-summary.json'))
    $reportPaths.Add((Join-Path $reportsRoot 'triage-register.csv'))
    $reportPaths.Add((Join-Path $reportsRoot 'evidence-index.csv'))
    $reportPaths.Add((Join-Path $reportsRoot 'findings-register.csv'))
    $reportPaths.Add((Join-Path $reportsRoot 'recommendations-register.csv'))
    $reportPaths.Add((Join-Path $reportsRoot 'assessment-review.html'))
    foreach ($comparisonPath in @($estateComparison.ReportPaths)) {
        $reportPaths.Add([string]$comparisonPath)
    }
    foreach ($deepDivePath in @($deepDiveAnalysis.ReportPaths)) {
        $reportPaths.Add([string]$deepDivePath)
    }

    [pscustomobject]@{
        Status       = 'Succeeded'
        RunId        = [string]$canonical.RunId
        EstateComparison = $estateComparison
        DeepDiveAnalysis = $deepDiveAnalysis
        ReportPaths  = @($reportPaths.ToArray())
    }
}
