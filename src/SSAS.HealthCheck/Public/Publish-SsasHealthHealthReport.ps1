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

    .PARAMETER AssessmentContextPath
    Original operator inventory required to verify context-based triage scores.

    .PARAMETER OperationalOutputRoot
    Optional access-controlled directory outside the package that receives execution tracking.

    .PARAMETER TrackingScope
    Execution scope supplied by a parent operation; omit when invoking the command directly.

    .EXAMPLE
    Publish-SsasHealthHealthReport -PackageRoot .\EvidencePack
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string] $PackageRoot,
        [string] $AssessmentContextPath,
        [string] $OperationalOutputRoot,
        [object] $TrackingScope
    )

    $tracked = Invoke-SsasHealthTrackedCommand -Command $MyInvocation.MyCommand -BoundParameters $PSBoundParameters -Specification @{
        OperationCode = 'Assess.Reports'
        Name = 'Generate reports'
        EvidenceRootParameter = 'PackageRoot'
        RunIdFromPackageParameter = 'PackageRoot'
    }
    if ($tracked.Handled) { return $tracked.Output }
    $operation = Get-SsasHealthExecutionSelf -Scope $TrackingScope -Command $MyInvocation.MyCommand
    $nested = if ($operation) { @{ TrackingScope = $operation } } else { @{} }

    $root = Get-SsasHealthFullPath -Path $PackageRoot
    $normalizedRoot = Join-Path $root 'normalized/1.0.0'
    $canonicalPath = Join-Path $normalizedRoot 'canonical-evidence.json'
    $completenessPath = Join-Path $normalizedRoot 'completeness.json'
    $ruleResultsPath = Join-Path $normalizedRoot 'rule-results.json'
    $triagePath = Join-Path $normalizedRoot 'triage.json'
    $findingsPath = Join-Path $normalizedRoot 'findings.json'
    $recommendationsPath = Join-Path $normalizedRoot 'recommendations.json'
    $null = Test-SsasHealthEvidenceCompleteness -PackageRoot $root @nested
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
    $criticalityModifiers = Get-SsasHealthCriticalityModifier `
        -PackageRoot $root `
        -AssessmentContextPath $AssessmentContextPath
    $triage = Read-SsasHealthVerifiedTriage `
        -TriagePath $triagePath `
        -Completeness $completeness `
        -RuleResults $ruleResults `
        -CriticalityModifiers $criticalityModifiers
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
            (([string]$serverCompleteness.Status -eq 'Complete') -ne [bool]$decision.EvidenceComplete)) {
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
    $priorityBySeverity = @{
        Critical = 'P1'
        High = 'P1'
        Medium = 'P2'
        Low = 'P3'
        Informational = 'P4'
    }
    foreach ($finding in @($findingDocument.Findings)) {
        $serverId = [string]$finding.ServerId
        $pair = "$($serverId.Length):$serverId$($finding.RuleId)"
        $ruleResult = $failedRuleByPair[$pair]
        $expectedDescription = if ($null -ne $ruleResult.FindingDescription) {
            [string]$ruleResult.FindingDescription
        }
        else {
            "The reviewed rule '$($finding.RuleId)' was not satisfied. Review collection coverage and cited evidence."
        }
        if (-not $findingPairs.Add($pair) -or
            -not $inventoryByServer.ContainsKey($serverId) -or
            $null -eq $ruleResult -or
            [string]$finding.InstanceId -cne [string]$inventoryByServer[$serverId].InstanceId -or
            [string]$finding.Title -cne [string]$ruleResult.Title -or
            [string]$finding.Description -cne $expectedDescription -or
            [string]$finding.Impact -cne [string]$ruleResult.Impact -or
            [string]$finding.Owner -cne 'Unassigned' -or
            [string]$finding.ValidationMethod -cne [string]$ruleResult.ValidationMethod -or
            [string]$finding.Severity -cne [string]$ruleResult.Severity -or
            [string]$finding.Status -cne 'ReviewRequired' -or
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
        $pair = "$($recommendation.ServerId.Length):$($recommendation.ServerId)$($recommendation.RuleId)"
        $ruleResult = $failedRuleByPair[$pair]
        $expectedRecommendationText = if ($null -ne $ruleResult.RecommendationText) {
            [string]$ruleResult.RecommendationText
        }
        else {
            'Have a qualified reviewer validate the cited evidence and collection context before considering remediation.'
        }
        if (-not $recommendationIds.Add([string]$recommendation.RecommendationId) -or
            -not $recommendedFindingIds.Add([string]$recommendation.FindingId) -or
            -not $findingById.TryGetValue([string]$recommendation.FindingId, [ref]$finding) -or
            $null -eq $ruleResult -or
            [string]$finding.ServerId -cne [string]$recommendation.ServerId -or
            [string]$finding.InstanceId -cne [string]$recommendation.InstanceId -or
            [string]$finding.RuleId -cne [string]$recommendation.RuleId -or
            [string]$recommendation.Priority -cne [string]$priorityBySeverity[[string]$ruleResult.Severity] -or
            [string]$recommendation.Text -cne $expectedRecommendationText -or
            [string]$recommendation.Owner -cne 'Unassigned' -or
            [string]$recommendation.ValidationMethod -cne [string]$ruleResult.ValidationMethod -or
            [string]$recommendation.ReviewStatus -cne 'HumanReviewRequired' -or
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
        ExceptionCount      = $recommendations.Count
        AssessmentCompleteness = if (@($decisions | Where-Object { -not $_.AssessmentComplete }).Count -eq 0) {
            'Complete'
        } elseif (@($decisions | Where-Object AssessmentComplete).Count -eq 0) {
            'Incomplete'
        } else { 'Mixed' }
        ReportClassification = [ordered]@{
            ObservedData = $true; DerivedMeasurements = $true; RuleEvaluation = $true
            DiagnosticInference = Test-Path -LiteralPath (Join-Path $reportsRoot 'diagnostic-correlation.json')
            Recommendations = $true
        }
        Decisions           = $decisions
        Findings            = $findings
        Recommendations     = $recommendations
    }
    Write-SsasHealthJson -InputObject $summary -Path (Join-Path $reportsRoot 'assessment-summary.json')
    Write-SsasHealthExecutionProgress -Operation $operation -Completed 1 -Total 7 -Unit Reports -Force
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
                Impact = ConvertTo-SsasHealthSafeComparisonCsvText -Value $_.Impact
                Owner = ConvertTo-SsasHealthSafeComparisonCsvText -Value $_.Owner
                ValidationMethod = ConvertTo-SsasHealthSafeComparisonCsvText -Value $_.ValidationMethod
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
                Owner = ConvertTo-SsasHealthSafeComparisonCsvText -Value $_.Owner
                ValidationMethod = ConvertTo-SsasHealthSafeComparisonCsvText -Value $_.ValidationMethod
                ReviewStatus = $_.ReviewStatus
                EvidenceIds = $_.EvidenceIds -join ';'
            }
        }) | Export-Csv -LiteralPath (Join-Path $reportsRoot 'recommendations-register.csv') -Encoding utf8
    Write-SsasHealthExecutionProgress -Operation $operation -Completed 2 -Total 7 -Unit Reports -Force

    $readinessServers = foreach ($server in @($completeness.Servers | Sort-Object ServerId)) {
        $capabilities = foreach ($capability in @($server.Capabilities | Sort-Object Id)) {
            [ordered]@{
                CapabilityId = [string]$capability.Id
                Status = [string]$capability.Status
                ReasonCode = if ($capability.ContainsKey('ReasonCode')) { [string]$capability.ReasonCode } else { $null }
                Reason = if ($capability.ContainsKey('Reason')) { [string]$capability.Reason } else { $null }
                EvidenceIds = @($capability.EvidenceIds)
            }
        }
        [ordered]@{
            ServerId = [string]$server.ServerId
            InstanceId = [string]$server.InstanceId
            Platform = [string]$server.Platform
            Status = [string]$server.Status
            ArtifactCount = [int]$server.ArtifactCount
            MissingKinds = @($server.MissingKinds)
            Capabilities = @($capabilities)
        }
    }
    $readiness = [ordered]@{
        EvidenceReadinessSchemaVersion = '1.0.0'
        RunId = [string]$completeness.RunId
        Status = [string]$completeness.Status
        ServerCount = @($readinessServers).Count
        Servers = @($readinessServers)
    }
    $readinessJson = ConvertTo-Json -InputObject $readiness -Depth 100
    $readinessSchemaPath = Join-Path $PSScriptRoot '../../../schemas/reports/evidence-readiness.schema.json'
    try {
        $readinessValid = Test-Json -Json $readinessJson -SchemaFile $readinessSchemaPath -ErrorAction Stop
    }
    catch {
        throw [System.IO.InvalidDataException]::new('Generated evidence readiness report does not match its schema.', $_.Exception)
    }
    if (-not $readinessValid) {
        throw [System.IO.InvalidDataException]::new('Generated evidence readiness report does not match its schema.')
    }
    $readinessJsonPath = Join-Path $reportsRoot 'evidence-readiness.json'
    Write-SsasHealthJson -InputObject $readiness -Path $readinessJsonPath
    $readinessRows = foreach ($server in $readiness.Servers) {
        foreach ($capability in $server.Capabilities) {
            [pscustomobject]@{
                ServerId = ConvertTo-SsasHealthSafeComparisonCsvText -Value $server.ServerId
                InstanceId = ConvertTo-SsasHealthSafeComparisonCsvText -Value $server.InstanceId
                Platform = ConvertTo-SsasHealthSafeComparisonCsvText -Value $server.Platform
                ServerStatus = $server.Status
                CapabilityId = ConvertTo-SsasHealthSafeComparisonCsvText -Value $capability.CapabilityId
                CapabilityStatus = $capability.Status
                ReasonCode = ConvertTo-SsasHealthSafeComparisonCsvText -Value $capability.ReasonCode
                Reason = ConvertTo-SsasHealthSafeComparisonCsvText -Value $capability.Reason
                EvidenceIds = @($capability.EvidenceIds) -join ';'
            }
        }
    }
    @($readinessRows) | Export-Csv -LiteralPath (Join-Path $reportsRoot 'evidence-readiness.csv') -Encoding utf8
    $readinessHtmlRows = foreach ($server in $readiness.Servers) {
        foreach ($capability in $server.Capabilities) {
            $cells = @(
                $server.ServerId, $server.InstanceId, $server.Platform, $server.Status,
                $capability.CapabilityId, $capability.Status, $capability.ReasonCode,
                $capability.Reason, (@($capability.EvidenceIds) -join ', ')
            ) | ForEach-Object { [System.Net.WebUtility]::HtmlEncode([string]$_) }
            "<tr><td>$($cells -join '</td><td>')</td></tr>"
        }
    }
    $readinessHtml = @"
<!doctype html>
<html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
<title>Evidence readiness $([System.Net.WebUtility]::HtmlEncode([string]$readiness.RunId))</title>
<style>body{font:15px system-ui,sans-serif;max-width:1100px;margin:2rem auto;padding:0 1rem;color:#17212b}table{border-collapse:collapse;width:100%}th,td{border:1px solid #ccd4dc;padding:.55rem;text-align:left}th{background:#edf2f7}</style></head>
<body><h1>Evidence readiness</h1><p>Run: $([System.Net.WebUtility]::HtmlEncode([string]$readiness.RunId)); package completeness: $([System.Net.WebUtility]::HtmlEncode([string]$readiness.Status))</p>
<p>Capability statuses are copied from verified completeness. NotApplicable does not imply complete or healthy.</p>
<table><thead><tr><th>Server</th><th>Instance</th><th>Platform</th><th>Server status</th><th>Capability</th><th>Capability status</th><th>Reason code</th><th>Reason</th><th>Evidence IDs</th></tr></thead><tbody>$($readinessHtmlRows -join "`n")</tbody></table>
</body></html>
"@
    [System.IO.File]::WriteAllText((Join-Path $reportsRoot 'evidence-readiness.html'), $readinessHtml, [System.Text.UTF8Encoding]::new($false))
    Write-SsasHealthExecutionProgress -Operation $operation -Completed 3 -Total 7 -Unit Reports -Force

    $exceptionRows = foreach ($recommendation in $recommendations) {
        $finding = $findingById[[string]$recommendation.FindingId]
        [pscustomobject]@{
            FindingId = $finding.FindingId
            RecommendationId = $recommendation.RecommendationId
            ServerId = $recommendation.ServerId
            InstanceId = $recommendation.InstanceId
            RuleId = $recommendation.RuleId
            Title = $finding.Title
            Description = $finding.Description
            Impact = $finding.Impact
            RecommendationText = $recommendation.Text
            Severity = $finding.Severity
            Priority = $recommendation.Priority
            Owner = $recommendation.Owner
            ValidationMethod = $recommendation.ValidationMethod
            Status = $recommendation.ReviewStatus
            EvidenceIds = @($finding.EvidenceIds) -join ';'
        }
    }
    $exceptionCsvPath = Join-Path $reportsRoot 'exception-register.csv'
    $exceptionColumns = @(
        'FindingId', 'RecommendationId', 'ServerId', 'InstanceId', 'RuleId', 'Title',
        'Description', 'Impact', 'RecommendationText', 'Severity', 'Priority', 'Owner', 'ValidationMethod', 'Status', 'EvidenceIds'
    )
    if (@($exceptionRows).Count -gt 0) {
        @($exceptionRows | ForEach-Object {
                [pscustomobject]@{
                    FindingId = $_.FindingId
                    RecommendationId = $_.RecommendationId
                    ServerId = ConvertTo-SsasHealthSafeComparisonCsvText -Value $_.ServerId
                    InstanceId = ConvertTo-SsasHealthSafeComparisonCsvText -Value $_.InstanceId
                    RuleId = ConvertTo-SsasHealthSafeComparisonCsvText -Value $_.RuleId
                    Title = ConvertTo-SsasHealthSafeComparisonCsvText -Value $_.Title
                    Description = ConvertTo-SsasHealthSafeComparisonCsvText -Value $_.Description
                    Impact = ConvertTo-SsasHealthSafeComparisonCsvText -Value $_.Impact
                    RecommendationText = ConvertTo-SsasHealthSafeComparisonCsvText -Value $_.RecommendationText
                    Severity = $_.Severity
                    Priority = $_.Priority
                    Owner = ConvertTo-SsasHealthSafeComparisonCsvText -Value $_.Owner
                    ValidationMethod = ConvertTo-SsasHealthSafeComparisonCsvText -Value $_.ValidationMethod
                    Status = $_.Status
                    EvidenceIds = $_.EvidenceIds
                }
            }) | Export-Csv -LiteralPath $exceptionCsvPath -Encoding utf8
    }
    else {
        [System.IO.File]::WriteAllText(
            $exceptionCsvPath,
            ($exceptionColumns -join ',') + [Environment]::NewLine,
            [System.Text.UTF8Encoding]::new($false)
        )
    }
    $exceptionHtmlRows = foreach ($exception in $exceptionRows) {
        $cells = @(
            $exception.FindingId, $exception.ServerId, $exception.InstanceId, $exception.RuleId,
            $exception.Title, $exception.Description, $exception.Impact, $exception.RecommendationText, $exception.Severity,
            $exception.Priority, $exception.Owner, $exception.ValidationMethod, $exception.Status,
            $exception.EvidenceIds
        ) | ForEach-Object { [System.Net.WebUtility]::HtmlEncode([string]$_) }
        "<tr><td>$($cells -join '</td><td>')</td></tr>"
    }
    $exceptionEmptyMessage = if (@($exceptionRows).Count -eq 0) { '<p>No exceptions recorded.</p>' } else { '' }
    $exceptionHtml = @"
<!doctype html>
<html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
<title>Exception register $([System.Net.WebUtility]::HtmlEncode([string]$canonical.RunId))</title>
<style>body{font:15px system-ui,sans-serif;max-width:1200px;margin:2rem auto;padding:0 1rem;color:#17212b}table{border-collapse:collapse;width:100%}th,td{border:1px solid #ccd4dc;padding:.55rem;text-align:left}th{background:#edf2f7}</style></head>
<body><h1>Exception register</h1><p>Run: $([System.Net.WebUtility]::HtmlEncode([string]$canonical.RunId)); exceptions require human review.</p>
$exceptionEmptyMessage
<table><thead><tr><th>Finding</th><th>Server</th><th>Instance</th><th>Rule</th><th>Title</th><th>Description</th><th>Impact</th><th>Recommendation</th><th>Severity</th><th>Priority</th><th>Owner</th><th>Validation method</th><th>Status</th><th>Evidence IDs</th></tr></thead><tbody>$($exceptionHtmlRows -join "`n")</tbody></table>
</body></html>
"@
    [System.IO.File]::WriteAllText((Join-Path $reportsRoot 'exception-register.html'), $exceptionHtml, [System.Text.UTF8Encoding]::new($false))
    Write-SsasHealthExecutionProgress -Operation $operation -Completed 4 -Total 7 -Unit Reports -Force

    $rows = foreach ($decision in $decisions) {
        $statusText = if ($decision.Status -eq 'DeepDive') { 'Deep Dive' } else { [string]$decision.Status }
        $escapedServer = [System.Net.WebUtility]::HtmlEncode([string]$decision.ServerId)
        $escapedInstance = [System.Net.WebUtility]::HtmlEncode([string]$decision.InstanceId)
        $escapedStatus = [System.Net.WebUtility]::HtmlEncode($statusText)
        "<tr><td>$escapedServer</td><td>$escapedInstance</td><td>$escapedStatus</td><td>$($decision.Score)</td><td>$([System.Net.WebUtility]::HtmlEncode([string]$decision.Confidence))</td></tr>"
    }
    $findingRows = foreach ($finding in $findings) {
        $cells = @(
            $finding.ServerId, $finding.InstanceId, $finding.Title, $finding.Description, $finding.Impact,
            $finding.Owner, $finding.ValidationMethod, $finding.Severity, $finding.Confidence, $finding.Status,
            ($finding.EvidenceIds -join ', ')
        ) | ForEach-Object { [System.Net.WebUtility]::HtmlEncode([string]$_) }
        "<tr><td>$($cells -join '</td><td>')</td></tr>"
    }
    $recommendationRows = foreach ($recommendation in $recommendations) {
        $cells = @(
            $recommendation.ServerId, $recommendation.InstanceId, $recommendation.RuleId, $recommendation.Priority,
            $recommendation.Text, $recommendation.Owner, $recommendation.ValidationMethod,
            $recommendation.ReviewStatus, ($recommendation.EvidenceIds -join ', ')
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
<div class="notice"><strong>Observed evidence, derived measurements, rule evaluation and diagnostic inference are separate.</strong> Job execution completion is not technical assessment outcome. Advisory recommendations require qualified human review and are non-executable.</div>
<h2>Server summary</h2><table><thead><tr><th>Server</th><th>Instance</th><th>Status</th><th>Score</th><th>Confidence</th></tr></thead><tbody>$($rows -join "`n")</tbody></table>
<h2>Findings ($($findings.Count))</h2><table><thead><tr><th>Server</th><th>Instance</th><th>Finding</th><th>Description</th><th>Impact</th><th>Owner</th><th>Validation method</th><th>Severity</th><th>Confidence</th><th>Status</th><th>Evidence IDs</th></tr></thead><tbody>$($findingRows -join "`n")</tbody></table>
<h2>Recommendations ($($recommendations.Count))</h2><table><thead><tr><th>Server</th><th>Instance</th><th>Rule</th><th>Priority</th><th>Advisory text</th><th>Owner</th><th>Validation method</th><th>Review status</th><th>Evidence IDs</th></tr></thead><tbody>$($recommendationRows -join "`n")</tbody></table>
</body></html>
"@
    [System.IO.File]::WriteAllText((Join-Path $reportsRoot 'assessment-review.html'), $html, [System.Text.UTF8Encoding]::new($false))
    Write-SsasHealthExecutionProgress -Operation $operation -Completed 5 -Total 7 -Unit Reports -Force

    $estateComparison = New-SsasHealthEstateComparisonReport -PackageRoot $root `
        -CriticalityModifiers $criticalityModifiers
    Write-SsasHealthExecutionProgress -Operation $operation -Completed 6 -Total 7 -Unit Reports -Force
    $deepDiveAnalysis = New-SsasHealthDeepDiveAnalysisReport `
        -PackageRoot $root `
        -VerifiedCanonical $verifiedCanonical `
        -Triage $triage `
        -FindingDocument $findingDocument
    Write-SsasHealthExecutionProgress -Operation $operation -Completed 7 -Total 7 -Unit Reports -Force
    $reportPaths = [System.Collections.Generic.List[string]]::new()
    $reportPaths.Add((Join-Path $reportsRoot 'assessment-summary.json'))
    $reportPaths.Add((Join-Path $reportsRoot 'triage-register.csv'))
    $reportPaths.Add((Join-Path $reportsRoot 'evidence-index.csv'))
    $reportPaths.Add((Join-Path $reportsRoot 'findings-register.csv'))
    $reportPaths.Add((Join-Path $reportsRoot 'recommendations-register.csv'))
    $reportPaths.Add((Join-Path $reportsRoot 'evidence-readiness.json'))
    $reportPaths.Add((Join-Path $reportsRoot 'evidence-readiness.csv'))
    $reportPaths.Add((Join-Path $reportsRoot 'evidence-readiness.html'))
    $reportPaths.Add((Join-Path $reportsRoot 'exception-register.csv'))
    $reportPaths.Add((Join-Path $reportsRoot 'exception-register.html'))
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
