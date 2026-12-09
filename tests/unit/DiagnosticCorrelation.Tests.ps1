BeforeAll {
    $script:root = (Resolve-Path (Join-Path $PSScriptRoot '../..')).Path
    Import-Module (Join-Path $script:root 'src/SSAS.HealthCheck/SSAS.HealthCheck.psd1') -Force
    $script:module = Get-Module SSAS.HealthCheck
}

Describe 'Performance profiles and diagnostic correlation' {
    It 'uses a reviewed 10-minute, 15-second baseline profile with bounded output' {
        $profile = & $script:module { Read-SsasHealthPerformanceProfile -Name Baseline }
        $profile.DurationSeconds | Should -Be 600
        $profile.SampleIntervalSeconds | Should -Be 15
        $profile.MaximumOutputBytes | Should -Be 8388608
        $profile.DurationSeconds % $profile.SampleIntervalSeconds | Should -Be 0
        { & $script:module { Read-SsasHealthPerformanceProfile -Name MissingProfile } } | Should -Throw
    }

    It 'correlates processing, query events and locks without inferring causality' {
        $entitySet = [pscustomobject]@{
            PerformanceSample = @(
                [pscustomobject]@{ ServerId = 'SYN-01'; CollectionStatus = 'Succeeded'; ObservedAtUtc = '2026-01-01T00:05:15Z'; EvidenceIds = @('ev-perf-001'); Attributes = [pscustomobject]@{ CounterId = 'processor-total'; Value = 80 } }
                [pscustomobject]@{ ServerId = 'SYN-01'; CollectionStatus = 'Succeeded'; ObservedAtUtc = '2026-01-01T00:05:30Z'; EvidenceIds = @('ev-perf-002'); Attributes = [pscustomobject]@{ CounterId = 'processor-total'; Value = 75 } }
            )
            SessionEntitySet = @([pscustomobject]@{ ServerId = 'SYN-01'; CollectionStatus = 'Succeeded'; ObservedAtUtc = '2026-01-01T00:05:20Z'; EvidenceIds = @('ev-session-001'); Attributes = [pscustomobject]@{ SessionID = 'alias' } })
            CommandEntitySet = @([pscustomobject]@{ ServerId = 'SYN-01'; CollectionStatus = 'Succeeded'; ObservedAtUtc = '2026-01-01T00:05:20Z'; EvidenceIds = @('ev-command-001'); Attributes = [pscustomobject]@{ Command_Elapsed_Time_ms = 1000 } })
            LockAndWait = @([pscustomobject]@{ ServerId = 'SYN-01'; CollectionStatus = 'Succeeded'; ObservedAtUtc = '2026-01-01T00:05:20Z'; EvidenceIds = @('ev-wait-001'); Attributes = [pscustomobject]@{ WaitType = 'lock' } })
            XEvent = @([pscustomobject]@{ ServerId = 'SYN-01'; CollectionStatus = 'Succeeded'; ObservedAtUtc = '2026-01-01T00:05:25Z'; EvidenceIds = @('ev-xevent-001'); Attributes = [pscustomobject]@{ EventName = 'query' } })
            AzureMetric = @()
        }
        $processing = @([pscustomobject]@{
            ProcessingId = 'processing-001'; ServerId = 'SYN-01'; JobAlias = 'job-0001'
            StartedAtUtc = '2026-01-01T00:05:00Z'; EndedAtUtc = '2026-01-01T00:06:00Z'
            Outcome = 'Succeeded'; TimestampStatus = 'Converted'; EvidenceIds = @('ev-processing-001')
        })
        $report = & $script:module {
            param($set, $history)
            ConvertTo-SsasHealthDiagnosticServerReport -Server ([pscustomobject]@{ ServerId = 'SYN-01'; InstanceId = 'instance-0001' }) `
                -EntitySet $set -ProcessingHistory $history -ClockSkewSeconds 15
        } $entitySet $processing
        @($report.Overlaps | Where-Object Type -eq ProcessingQuery).Count | Should -Be 1
        @($report.Overlaps | Where-Object Type -eq ProcessingWait).Count | Should -Be 1
        @($report.Overlaps | Where-Object Type -eq ProcessingResource).Count | Should -Be 1
        (@($report.Overlaps.CausalConclusion) -join '; ') | Should -Match 'causal|unproven|not inferred'
        $report.LikelyBottleneck.Classification | Should -BeExactly 'LockWait'
        $report.AdditionalCollection.Count | Should -Be 0
    }

    It 'records missing samples and clock uncertainty instead of proving absence' {
        $set = [pscustomobject]@{
            PerformanceSample = @(); AzureMetric = @(); SessionEntitySet = @(); CommandEntitySet = @()
            LockAndWait = @(); XEvent = @()
        }
        $report = & $script:module {
            param($set)
            ConvertTo-SsasHealthDiagnosticServerReport -Server ([pscustomobject]@{ ServerId = 'SYN-02'; InstanceId = 'instance-0002' }) `
                -EntitySet $set -ProcessingHistory @() -ClockSkewSeconds 300
        } $set
        $report.LikelyBottleneck.Classification | Should -BeExactly 'InsufficientEvidence'
        $report.EvidenceGaps | Should -Contain 'No converted processing history in the requested scope.'
        $report.EvidenceGaps | Should -Contain 'No SSAS XEvent file evidence; ring-buffer smoke evidence may be the only available source.'
        $report.AdditionalCollection.Count | Should -Be 4
        $report.Overlaps.Count | Should -Be 0
    }

    It 'flags overlapping processing intervals as non-causal and uncertainty-bounded' {
        $set = [pscustomobject]@{
            PerformanceSample = @(); AzureMetric = @(); SessionEntitySet = @(); CommandEntitySet = @()
            LockAndWait = @(); XEvent = @()
        }
        $history = @(
            [pscustomobject]@{ ProcessingId = 'p-1'; ServerId = 'SYN-03'; JobAlias = 'job-0001'; StartedAtUtc = '2026-01-01T00:00:00Z'; EndedAtUtc = '2026-01-01T00:01:00Z'; Outcome = 'Succeeded'; TimestampStatus = 'Converted'; EvidenceIds = @('ev-1') }
            [pscustomobject]@{ ProcessingId = 'p-2'; ServerId = 'SYN-03'; JobAlias = 'job-0002'; StartedAtUtc = '2026-01-01T00:00:55Z'; EndedAtUtc = '2026-01-01T00:02:00Z'; Outcome = 'Succeeded'; TimestampStatus = 'Converted'; EvidenceIds = @('ev-2') }
        )
        $report = & $script:module {
            param($set, $history)
            ConvertTo-SsasHealthDiagnosticServerReport -Server ([pscustomobject]@{ ServerId = 'SYN-03'; InstanceId = 'instance-0003' }) `
                -EntitySet $set -ProcessingHistory $history -ClockSkewSeconds 10
        } $set $history
        @($report.Overlaps | Where-Object Type -eq ProcessingProcessing).Count | Should -Be 1
        $report.Overlaps[0].Confidence | Should -BeExactly 'Low'
        $report.Overlaps[0].EvidenceIds | Should -Contain 'ev-1'
        $report.Overlaps[0].EvidenceIds | Should -Contain 'ev-2'
    }

    It 'writes a schema-valid diagnostic report from a verified synthetic package' {
        $package = Join-Path $TestDrive 'diagnostic-package'
        $null = & (Join-Path $script:root 'tools/New-SyntheticEvidence.ps1') -OutputRoot $package
        $canonical = ConvertTo-SsasHealthCanonicalEvidence -PackageRoot $package
        $result = Invoke-SsasHealthDiagnosticCorrelation -PackageRoot $package -Confirm:$false
        $result.Status | Should -BeExactly 'Succeeded'
        Test-Json -LiteralPath $result.OutputPath -SchemaFile (Join-Path $script:root 'schemas/reports/diagnostic-correlation.schema.json') |
            Should -BeTrue
        $report = Get-Content -Raw $result.OutputPath | ConvertFrom-Json
        $report.Servers.Count | Should -Be 2
        $report.Questions.Count | Should -Be 10
    }
}
