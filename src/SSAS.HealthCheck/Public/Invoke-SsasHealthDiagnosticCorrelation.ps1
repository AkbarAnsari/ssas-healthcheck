function Invoke-SsasHealthDiagnosticCorrelation {
    <#
    .SYNOPSIS
    Correlates verified processing, DMV, performance, Azure and XEvent evidence.
    .DESCRIPTION
    Produces descriptive, non-causal diagnostic findings with confidence, clock
    skew uncertainty, missing evidence, supporting IDs and follow-up collection.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string] $PackageRoot,
        [ValidateRange(0, 3600)] [int] $ClockSkewSeconds = 15
    )

    $root = Get-SsasHealthFullPath -Path $PackageRoot
    $entityPath = Join-Path $root 'normalized/2.0.0/canonical-entities.json'
    $processingPath = Join-Path $root 'normalized/1.0.0/processing-history.json'
    $verified = Read-SsasHealthVerifiedCanonicalEntitySet -Path $entityPath
    if (-not (Test-Path -LiteralPath $processingPath -PathType Leaf)) {
        throw [IO.FileNotFoundException]::new('Verified processing history is required for correlation.')
    }
    $processing = Read-SsasHealthJson -Path $processingPath
    if (-not $PSCmdlet.ShouldProcess($root, 'Generate diagnostic correlation report')) { return }
    $servers = @($verified.VerifiedEvidence.Inventory)
    $serverReports = foreach ($server in $servers) {
        ConvertTo-SsasHealthDiagnosticServerReport -Server $server -EntitySet $verified.EntitySet `
            -ProcessingHistory @($processing.ProcessingHistory) -ClockSkewSeconds $ClockSkewSeconds
    }
    $questions = foreach ($server in $serverReports) {
        [pscustomobject]@{
            Question = 'Which processing operation was running?'
            Answer = if ($server.ProcessingOperations.Count) { (@($server.ProcessingOperations | ForEach-Object { "$($_.JobAlias) $($_.StartedAtUtc)..$($_.EndedAtUtc)" }) -join '; ') } else { 'No converted processing operation was observed.' }
            EvidenceIds = @($server.ProcessingOperations.EvidenceIds | Sort-Object -Unique); Confidence = if ($server.ProcessingOperations.Count) { 'High' } else { 'Low' }
        }
        [pscustomobject]@{
            Question = 'Were sessions blocked or waiting?'
            Answer = if ($server.WaitsAndLocks.Count) { "$($server.WaitsAndLocks.Count) lock/wait observations were found; blocking direction is not inferred." } else { 'No lock/wait evidence was available.' }
            EvidenceIds = @($server.WaitsAndLocks.EvidenceIds | Sort-Object -Unique); Confidence = if ($server.WaitsAndLocks.Count) { 'Medium' } else { 'Low' }
        }
        [pscustomobject]@{
            Question = 'What was CPU and memory utilization?'
            Answer = if ($server.ResourceSummary.Count) { 'Counter summaries are present; no universal health threshold is applied.' } else { 'No CPU or memory samples were available.' }
            EvidenceIds = @($server.ResourceSummary.Values | ForEach-Object EvidenceIds | Sort-Object -Unique); Confidence = if ($server.ResourceSummary.Count) { 'Medium' } else { 'Low' }
        }
        [pscustomobject]@{
            Question = 'Did processing overlap user queries?'
            Answer = if (@($server.Overlaps | Where-Object Type -eq ProcessingQuery).Count) { 'XEvent/query activity overlaps a processing window, but timestamp proximity is not causality.' } else { 'No supported overlap was observed; absence may reflect missing samples.' }
            EvidenceIds = @($server.Overlaps.EvidenceIds | Sort-Object -Unique); Confidence = if ($server.Overlaps.Count) { 'Medium' } else { 'Low' }
        }
        [pscustomobject]@{
            Question = 'What evidence supports the likely bottleneck?'
            Answer = "$($server.LikelyBottleneck.Explanation) Additional collection: $($server.AdditionalCollection -join '; ')."
            EvidenceIds = $server.LikelyBottleneck.EvidenceIds; Confidence = $server.LikelyBottleneck.Confidence
        }
    }
    $report = [ordered]@{
        ReportSchemaVersion = '1.0.0'; RunId = $verified.EntitySet.RunId
        GeneratedAtUtc = [DateTime]::UtcNow.ToString('o'); ClockSkewSeconds = $ClockSkewSeconds
        Servers = @($serverReports); Questions = @($questions)
    }
    $reportPath = Join-Path $root 'reports/diagnostic-correlation.json'
    $null = New-Item -ItemType Directory -Path (Split-Path -Parent $reportPath) -Force -ErrorAction Stop
    Write-SsasHealthJson -InputObject $report -Path $reportPath
    $schema = Join-Path $PSScriptRoot '../../../schemas/reports/diagnostic-correlation.schema.json'
    if (-not (Test-Json -LiteralPath $reportPath -SchemaFile $schema -ErrorAction Stop)) {
        throw [IO.InvalidDataException]::new('Diagnostic correlation report does not match its schema.')
    }
    [pscustomobject]@{ Status = 'Succeeded'; RunId = $report.RunId; ServerCount = $servers.Count; OutputPath = $reportPath }
}
