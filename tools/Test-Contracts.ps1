<#
.SYNOPSIS
Compiles installed schemas and validates synthetic end-to-end assessment outputs.
.DESCRIPTION
Uses only local synthetic data, checks reviewed policy/catalog configuration,
and removes its own temporary package. It never contacts infrastructure.
.PARAMETER IncludeEstateFixture
Additionally checks estate comparison using two synthetic servers. The default
installation/development contract check uses exactly one server.
#>
[CmdletBinding()]
param([switch] $IncludeEstateFixture)

$ErrorActionPreference = 'Stop'
$schemaFiles = Get-ChildItem -LiteralPath (Join-Path $PSScriptRoot '../schemas') -Filter '*.json' -File -Recurse
foreach ($file in $schemaFiles) {
    $null = Get-Content -LiteralPath $file.FullName -Raw | ConvertFrom-Json -ErrorAction Stop
    if (-not (Test-Json -LiteralPath $file.FullName)) {
        throw "Invalid JSON Schema document: $($file.FullName)"
    }
    try {
        $null = Test-Json -Json 'null' -SchemaFile $file.FullName -ErrorAction Stop
    }
    catch {
        if ($_.FullyQualifiedErrorId -notlike 'InvalidJsonAgainstSchema*') {
            throw [System.IO.InvalidDataException]::new("Unable to compile JSON Schema: $($file.FullName)", $_.Exception)
        }
    }
}

$rules = Get-Content -LiteralPath (Join-Path $PSScriptRoot '../config/rules/baseline.json') -Raw | ConvertFrom-Json
$null = Test-Json -LiteralPath (Join-Path $PSScriptRoot '../config/rules/baseline.json') -SchemaFile (Join-Path $PSScriptRoot '../schemas/rules/rules.schema.json') -ErrorAction Stop
$null = Test-Json -LiteralPath (Join-Path $PSScriptRoot '../queries/dmv/rowsets.json') -SchemaFile (Join-Path $PSScriptRoot '../schemas/raw/dmv-rowsets.schema.json') -ErrorAction Stop
$null = Test-Json -LiteralPath (Join-Path $PSScriptRoot '../queries/perf/windows-counters.json') -SchemaFile (Join-Path $PSScriptRoot '../schemas/raw/windows-perf-counters.schema.json') -ErrorAction Stop
$null = Test-Json -LiteralPath (Join-Path $PSScriptRoot '../queries/sql-agent/query-catalog.json') -SchemaFile (Join-Path $PSScriptRoot '../schemas/raw/sql-agent-query-catalog.schema.json') -ErrorAction Stop
$null = Test-Json -LiteralPath (Join-Path $PSScriptRoot '../config/evidence-requirements.json') -SchemaFile (Join-Path $PSScriptRoot '../schemas/canonical/evidence-requirements.schema.json') -ErrorAction Stop
$ids = @($rules.Rules | ForEach-Object RuleId)
if ($ids.Count -ne (@($ids | Sort-Object -Unique)).Count) {
    throw 'Rule IDs must be unique.'
}
if (@($rules.Rules | Where-Object { $_.PSObject.Properties.Name -contains 'Fix' -or $_.PSObject.Properties.Name -contains 'Expression' }).Count -gt 0) {
    throw 'Rule definitions must not contain executable properties.'
}

$tempRoot = Join-Path ([System.IO.Path]::GetTempPath()) "ssas-healthcheck-contracts-$([guid]::NewGuid().ToString('N'))"
try {
    $modulePath = Join-Path $PSScriptRoot '../src/SSAS.HealthCheck/SSAS.HealthCheck.psd1'
    Import-Module $modulePath -Force
    & (Join-Path $PSScriptRoot 'New-SyntheticEvidence.ps1') -OutputRoot $tempRoot -SingleServer:(-not $IncludeEstateFixture) | Out-Null
    $null = Test-Json -LiteralPath (Join-Path $tempRoot 'package.json') -SchemaFile (Join-Path $PSScriptRoot '../schemas/raw/package.schema.json') -ErrorAction Stop
    $null = Test-Json -LiteralPath (Join-Path $tempRoot 'manifest.json') -SchemaFile (Join-Path $PSScriptRoot '../schemas/manifest/evidence-manifest.schema.json') -ErrorAction Stop
    $assessment = Invoke-SsasHealthBaseline -PackageRoot $tempRoot -RulesPath (Join-Path $PSScriptRoot '../config/rules/baseline.json')
    if ($assessment.Status -ne 'Succeeded' -or $assessment.Completeness -ne 'Complete') {
        throw 'The synthetic contract assessment did not succeed with complete evidence.'
    }
    $null = Test-Json -LiteralPath (Join-Path $tempRoot 'normalized/1.0.0/canonical-evidence.json') -SchemaFile (Join-Path $PSScriptRoot '../schemas/canonical/canonical-evidence.schema.json') -ErrorAction Stop
    $null = Test-Json -LiteralPath (Join-Path $tempRoot 'normalized/1.0.0/completeness.json') -SchemaFile (Join-Path $PSScriptRoot '../schemas/canonical/completeness.schema.json') -ErrorAction Stop
    $null = Test-Json -LiteralPath (Join-Path $tempRoot 'normalized/1.0.0/triage.json') -SchemaFile (Join-Path $PSScriptRoot '../schemas/canonical/triage.schema.json') -ErrorAction Stop
    $null = Test-Json -LiteralPath (Join-Path $tempRoot 'normalized/1.0.0/rule-results.json') -SchemaFile (Join-Path $PSScriptRoot '../schemas/canonical/rule-results.schema.json') -ErrorAction Stop
    $null = Test-Json -LiteralPath (Join-Path $tempRoot 'normalized/1.0.0/findings.json') -SchemaFile (Join-Path $PSScriptRoot '../schemas/canonical/findings.schema.json') -ErrorAction Stop
    $null = Test-Json -LiteralPath (Join-Path $tempRoot 'normalized/1.0.0/recommendations.json') -SchemaFile (Join-Path $PSScriptRoot '../schemas/canonical/recommendations.schema.json') -ErrorAction Stop
    $comparisonPath = Join-Path $tempRoot 'reports/estate-comparison.json'
    if ($IncludeEstateFixture) {
        $null = Test-Json -LiteralPath $comparisonPath -SchemaFile (Join-Path $PSScriptRoot '../schemas/reports/estate-comparison.schema.json') -ErrorAction Stop
        $comparison = Get-Content -LiteralPath $comparisonPath -Raw | ConvertFrom-Json
        if (@($comparison.Profiles | Where-Object {
                    $_.ModelInventoryStatus -ne 'Partial' -or
                    $null -ne $_.HostMetrics.MemoryBytes -or
                    $_.ModelMetrics.ModelCount -ne 1
                }).Count -gt 0) {
            throw 'Synthetic model rowsets must be projected, while missing host values remain unknown.'
        }
        $memorySummary = $comparison.MetricSummaries | Where-Object Metric -eq 'MemoryBytes'
        if ($memorySummary.ObservedCount -ne 0 -or $memorySummary.MissingCount -ne $comparison.ServerCount -or
            $null -ne $memorySummary.Minimum -or $null -ne $memorySummary.Median -or $null -ne $memorySummary.Maximum) {
            throw 'Unavailable synthetic memory values must have null statistics and be counted as missing.'
        }
    }
    elseif ($assessment.Reports.EstateComparison.Status -ne 'NotApplicable' -or
        (Test-Path -LiteralPath $comparisonPath)) {
        throw 'A one-server assessment must not claim or publish an estate comparison.'
    }
    $findings = Get-Content -LiteralPath (Join-Path $tempRoot 'normalized/1.0.0/findings.json') -Raw | ConvertFrom-Json
    $recommendations = Get-Content -LiteralPath (Join-Path $tempRoot 'normalized/1.0.0/recommendations.json') -Raw | ConvertFrom-Json
    if (@($findings.Findings).Count -ne 0 -or @($recommendations.Recommendations).Count -ne 0) {
        throw 'Passing synthetic rules must produce valid empty findings and recommendations arrays.'
    }
}
finally {
    if (Test-Path -LiteralPath $tempRoot -PathType Container) {
        Remove-Item -LiteralPath $tempRoot -Recurse -Force
    }
}

Write-Output "Validated $($schemaFiles.Count) schema documents and generated package outputs against their schemas, including findings, recommendations, and missing-value handling; checked $($ids.Count) rules."
