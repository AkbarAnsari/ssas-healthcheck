function Test-SsasHealthEvidenceFreshness {
    <#
    .SYNOPSIS
    Assesses evidence timestamps against caller-supplied freshness and clock-skew limits.

    .DESCRIPTION
    Uses only explicitly declared, offset-bearing collector timestamps from a
    verified manifest. Legacy, missing, or uninspected timestamps remain
    Unknown. This report does not change completeness, triage, or health status.

    .OUTPUTS
    PSCustomObject containing freshness status and report paths.

    .NOTES
    Reads verified raw timestamp provenance and writes only derived freshness
    output. Invalid caller policy throws; absent timestamps remain Unknown.

    .PARAMETER PackageRoot
    Root directory of a verified evidence package.

    .PARAMETER MaximumAgeHours
    Required maximum age for evidence, in hours.

    .PARAMETER MaximumClockSkewMinutes
    Required maximum permitted future clock skew, in minutes.

    .PARAMETER OperationalOutputRoot
    Optional access-controlled directory outside the package that receives execution tracking.

    .PARAMETER TrackingScope
    Execution scope supplied by a parent operation; omit when invoking the command directly.

    .EXAMPLE
    Test-SsasHealthEvidenceFreshness -PackageRoot .\EvidencePack -MaximumAgeHours 24 -MaximumClockSkewMinutes 5
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string] $PackageRoot,
        [Parameter(Mandatory)]
        [ValidateRange(0.0001, 87600)]
        [double] $MaximumAgeHours,
        [Parameter(Mandatory)]
        [ValidateRange(0, 1440)]
        [double] $MaximumClockSkewMinutes,
        [string] $OperationalOutputRoot,
        [object] $TrackingScope
    )

    $tracked = Invoke-SsasHealthTrackedCommand -Command $MyInvocation.MyCommand -BoundParameters $PSBoundParameters -Specification @{
        OperationCode = 'Assess.Freshness'
        Name = 'Check evidence freshness'
        EvidenceRootParameter = 'PackageRoot'
        RunIdFromPackageParameter = 'PackageRoot'
    }
    if ($tracked.Handled) { return $tracked.Output }
    $operation = Get-SsasHealthExecutionSelf -Scope $TrackingScope -Command $MyInvocation.MyCommand
    $nested = if ($operation) { @{ TrackingScope = $operation } } else { @{} }

    $root = Get-SsasHealthFullPath -Path $PackageRoot
    $null = Import-SsasHealthOfflineEvidence -PackageRoot $root @nested
    $manifest = Read-SsasHealthJson -Path (Join-Path $root 'manifest.json')
    $now = [DateTimeOffset]::UtcNow
    $maximumAgeMinutes = $MaximumAgeHours * 60
    $artifactResults = [System.Collections.Generic.List[object]]::new()

    foreach ($artifact in @($manifest.Artifacts | Sort-Object RelativePath)) {
        $timestampStatus = if ($artifact.Contains('TimestampStatus')) {
            [string]$artifact.TimestampStatus
        }
        else {
            'LegacyUnknown'
        }
        $freshnessStatus = 'Unknown'
        $ageMinutes = $null
        $collectedAtUtc = $artifact.CollectedAtUtc

        if ([string]$artifact.Status -in @('Excluded', 'Failed', 'NotApplicable', 'NotCollected')) {
            $freshnessStatus = 'NotApplicable'
        }
        elseif ($timestampStatus -eq 'Invalid') {
            $freshnessStatus = 'Invalid'
        }
        elseif ($timestampStatus -eq 'DeclaredValid' -and $null -ne $collectedAtUtc) {
            $timestamp = [DateTimeOffset]::MinValue
            $timestampIsValid = $false
            if ($collectedAtUtc -is [DateTime] -and $collectedAtUtc.Kind -eq [DateTimeKind]::Utc) {
                $timestamp = [DateTimeOffset]$collectedAtUtc
                $timestampIsValid = $true
            }
            elseif ($collectedAtUtc -is [DateTimeOffset]) {
                $timestamp = $collectedAtUtc
                $timestampIsValid = $true
            }
            else {
                $timestampIsValid = [DateTimeOffset]::TryParse(
                    [string]$collectedAtUtc,
                    [System.Globalization.CultureInfo]::InvariantCulture,
                    [System.Globalization.DateTimeStyles]::RoundtripKind,
                    [ref]$timestamp
                )
            }
            if (-not $timestampIsValid -or $timestamp.Offset -ne [TimeSpan]::Zero) {
                $freshnessStatus = 'Invalid'
            }
            else {
                $delta = $timestamp.ToUniversalTime() - $now
                if ($delta.TotalMinutes -gt $MaximumClockSkewMinutes) {
                    $freshnessStatus = 'ClockSkew'
                }
                else {
                    $ageMinutes = [Math]::Max(0, ($now - $timestamp.ToUniversalTime()).TotalMinutes)
                    $freshnessStatus = if ($ageMinutes -gt $maximumAgeMinutes) { 'Stale' } else { 'Current' }
                }
            }
        }

        $artifactResults.Add([pscustomobject][ordered]@{
                EvidenceId = [string]$artifact.EvidenceId
                RelativePath = [string]$artifact.RelativePath
                ServerId = $artifact.ServerId
                ManifestStatus = [string]$artifact.Status
                TimestampStatus = $timestampStatus
                FreshnessStatus = $freshnessStatus
                CollectedAtUtc = $collectedAtUtc
                AgeMinutes = $ageMinutes
            })
    }

    $statuses = @($artifactResults | Where-Object FreshnessStatus -ne 'NotApplicable' | ForEach-Object FreshnessStatus)
    $overallStatus = if ($statuses.Count -eq 0) {
        'NotApplicable'
    }
    elseif ('Invalid' -in $statuses) {
        'Invalid'
    }
    elseif ('ClockSkew' -in $statuses) {
        'ClockSkew'
    }
    elseif ('Stale' -in $statuses) {
        'Stale'
    }
    elseif ('Unknown' -in $statuses) {
        'Unknown'
    }
    else {
        'Current'
    }

    $result = [ordered]@{
        SchemaVersion = '1.0.0'
        RunId = [string]$manifest.RunId
        Status = $overallStatus
        EvaluatedAtUtc = $now.ToString('o', [System.Globalization.CultureInfo]::InvariantCulture)
        MaximumAgeMinutes = $maximumAgeMinutes
        MaximumClockSkewMinutes = $MaximumClockSkewMinutes
        Artifacts = @($artifactResults.ToArray())
    }
    $outputPath = Join-Path $root 'normalized/1.0.0/evidence-freshness.json'
    Write-SsasHealthJson -InputObject $result -Path $outputPath
    $schemaPath = Join-Path $PSScriptRoot '../../../schemas/canonical/evidence-freshness.schema.json'
    if (-not (Test-Json -LiteralPath $outputPath -SchemaFile $schemaPath -ErrorAction Stop)) {
        throw [System.IO.InvalidDataException]::new('Evidence freshness report does not match its schema.')
    }
    $result.Artifacts |
        Select-Object EvidenceId, RelativePath, ServerId, ManifestStatus, TimestampStatus,
        FreshnessStatus, CollectedAtUtc, AgeMinutes |
        Export-Csv -LiteralPath (Join-Path $root 'normalized/1.0.0/evidence-freshness.csv') -Encoding utf8

    [pscustomobject]@{
        Status = $overallStatus
        RunId = [string]$manifest.RunId
        ArtifactCount = $artifactResults.Count
        OutputPath = $outputPath
        CsvPath = Join-Path $root 'normalized/1.0.0/evidence-freshness.csv'
        TriageChanged = $false
    }
}
