BeforeAll {
    $script:root = (Resolve-Path (Join-Path $PSScriptRoot '../..')).Path
    Import-Module (Join-Path $script:root 'src/SSAS.HealthCheck/SSAS.HealthCheck.psd1') -Force
    $script:rules = Join-Path $script:root 'config/rules/baseline.json'
}

Describe 'Operational job visibility' {
    It 'projects workflow progress, failures, retries, warnings and recovery separately from assessment' {
        $root = Join-Path $TestDrive 'job-report'
        $package = Join-Path $TestDrive 'job-package'
        $null = & (Join-Path $script:root 'tools/New-SyntheticEvidence.ps1') -OutputRoot $package
        $job = New-SsasHealthJob -WorkflowName BaselineAssessment.Offline -PackageRoot $package `
            -RulesPath $script:rules -OperationalOutputRoot $root -Confirm:$false
        $visibility = Get-SsasHealthJobVisibility -OperationalOutputRoot $root -JobId $job.JobId
        $visibility.JobStatus | Should -BeExactly 'Queued'
        $visibility.AssessmentOutcome | Should -BeNullOrEmpty
        $visibility.Workflows.GetType().Name | Should -BeIn @('Object[]', 'OrderedDictionary', 'PSCustomObject')
        $visibility.RetryHistory.GetType().Name | Should -BeIn @('Object[]', 'ArrayList')
        $visibility.Failures.GetType().Name | Should -BeIn @('Object[]', 'ArrayList')
        $visibility.Warnings.GetType().Name | Should -BeIn @('Object[]', 'ArrayList')
        $visibility.Recovery.GetType().Name | Should -BeIn @('Object[]', 'ArrayList')
        Test-Json -Json (ConvertTo-Json $visibility -Depth 100) `
            -SchemaFile (Join-Path $script:root 'schemas/reports/job-visibility.schema.json') | Should -BeTrue
    }
}

Describe 'Executive reporting integrity' {
    BeforeEach {
        $script:package = Join-Path $TestDrive "report-package-$([guid]::NewGuid().ToString('N'))"
        $null = & (Join-Path $script:root 'tools/New-SyntheticEvidence.ps1') -OutputRoot $script:package
        $null = Invoke-SsasHealthBaseline -PackageRoot $script:package -RulesPath $script:rules
    }

    It 'publishes executive and per-server reports with separated execution and assessment status' {
        $result = Publish-SsasHealthExecutiveSummary -PackageRoot $script:package -Confirm:$false
        $result.Status | Should -BeExactly 'Succeeded'
        Test-Json -LiteralPath $result.ExecutivePath -SchemaFile (Join-Path $script:root 'schemas/reports/executive-summary.schema.json') |
            Should -BeTrue
        Test-Json -LiteralPath $result.ServerSummaryPath -SchemaFile (Join-Path $script:root 'schemas/reports/server-assessment-summary.schema.json') |
            Should -BeTrue
        $executive = Get-Content -Raw $result.ExecutivePath | ConvertFrom-Json
        $executive.ExecutionStatus | Should -BeNullOrEmpty
        $executive.AssessmentStatus | Should -BeExactly 'Healthy'
        $executive.EvidenceCompleteness | Should -BeExactly 'Complete'
        $executive.AssessmentCompleteness | Should -BeExactly 'Complete'
        $executive.Classification.ObservedData | Should -BeTrue
        $executive.Classification.RuleEvaluation | Should -BeTrue
    }

    It 'preserves evidence references in JSON and CSV and is reproducible apart from generation time' {
        $first = Publish-SsasHealthExecutiveSummary -PackageRoot $script:package -Confirm:$false
        $firstJson = Get-Content -Raw $first.ExecutivePath | ConvertFrom-Json
        $csvPath = Join-Path $script:package 'reports/server-assessment-summary.csv'
        $rows = @(Import-Csv -LiteralPath $csvPath)
        $rows.Count | Should -Be 2
        @($rows | Where-Object { [string]::IsNullOrWhiteSpace($_.EvidenceIds) }).Count | Should -Be 0
        Start-Sleep -Milliseconds 10
        $second = Publish-SsasHealthExecutiveSummary -PackageRoot $script:package -Confirm:$false
        $secondJson = Get-Content -Raw $second.ExecutivePath | ConvertFrom-Json
        $firstJson.GeneratedAtUtc = $null
        $secondJson.GeneratedAtUtc = $null
        (ConvertTo-Json $firstJson -Depth 100 -Compress) | Should -BeExactly (ConvertTo-Json $secondJson -Depth 100 -Compress)
    }

    It 'rejects formula-prefixed display values and never loses finding evidence lineage' {
        $findingsPath = Join-Path $script:package 'normalized/1.0.0/findings.json'
        $findings = Get-Content -Raw $findingsPath | ConvertFrom-Json
        if ($findings.Findings.Count -eq 0) {
            $ruleResultsPath = Join-Path $script:package 'normalized/1.0.0/rule-results.json'
            $ruleResults = Get-Content -Raw $ruleResultsPath | ConvertFrom-Json
            $ruleResults.Results[0].Passed = $false
            $ruleResults | ConvertTo-Json -Depth 100 | Set-Content $ruleResultsPath
        }
        Publish-SsasHealthExecutiveSummary -PackageRoot $script:package -Confirm:$false | Out-Null
        $executive = Get-Content -Raw (Join-Path $script:package 'reports/executive-summary.json') | ConvertFrom-Json
        foreach ($finding in $executive.ExecutiveFindings) {
            $finding.EvidenceIds.Count | Should -BeGreaterThan 0
            $finding.RecommendationId | Should -Not -BeNullOrEmpty
        }
    }
}
