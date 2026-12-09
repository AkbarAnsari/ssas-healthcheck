BeforeAll {
    $script:root = (Resolve-Path (Join-Path $PSScriptRoot '../..')).Path
    Import-Module (Join-Path $script:root 'src/SSAS.HealthCheck/SSAS.HealthCheck.psd1') -Force
    $script:module = Get-Module SSAS.HealthCheck
    $script:rules = Join-Path $script:root 'config/rules/baseline.json'
}

Describe 'Release framework coverage and fail-closed branches' {
    It 'evaluates rule aggregates, ratios, existence and peer applicability' {
        & $script:module {
            $catalog = Get-SsasHealthCanonicalRuleFieldCatalog
            $server = [pscustomobject]@{ ServerId = 'SYN-RULE'; Platform = 'OnPremises' }
            $entitySet = [pscustomobject]@{
                Configuration = @(
                    [pscustomobject]@{
                        ServerId = 'SYN-RULE'; CollectionStatus = 'Succeeded'; EvidenceIds = @('ev-rule')
                        Attributes = [pscustomobject]@{
                            Volumes = @(
                                [pscustomobject]@{ FreeSpace = 20; Size = 100 },
                                [pscustomobject]@{ FreeSpace = 40; Size = 100 }
                            )
                        }
                    }
                )
            }
            $ruleBase = @{
                RuleId = 'SYN-RULE'; Entity = 'Configuration'; Field = 'Attributes.Volumes[0].FreeSpace'
                Applicability = 'Always'; Operator = 'GreaterThan'; Value = 10
            }
            $newRule = {
                param([hashtable] $Changes)
                $properties = @{} + $ruleBase
                foreach ($key in $Changes.Keys) { $properties[$key] = $Changes[$key] }
                [pscustomobject]$properties
            }
            foreach ($aggregate in @('Min', 'Max', 'Average', 'Sum')) {
                $rule = & $newRule @{ Aggregate = $aggregate }
                (Invoke-SsasHealthTypedRule -Rule $rule -EntitySet $entitySet -Server $server `
                    -EntitySetsByServer @{ 'SYN-RULE' = $entitySet } -FieldCatalog $catalog).AssessmentStatus |
                    Should -BeExactly 'Evaluated'
            }
            $ratioRule = & $newRule @{
                    Operator = 'RatioGreaterThan'; DenominatorField = 'Attributes.Volumes[0].Size'; Value = 0.1
                }
            (Invoke-SsasHealthTypedRule -Rule $ratioRule -EntitySet $entitySet -Server $server `
                -EntitySetsByServer @{ 'SYN-RULE' = $entitySet } -FieldCatalog $catalog).Passed | Should -BeTrue
            foreach ($operator in @('Exists', 'Missing')) {
                $existenceRule = & $newRule @{ Operator = $operator }
                (Invoke-SsasHealthTypedRule -Rule $existenceRule -EntitySet $entitySet -Server $server `
                    -EntitySetsByServer @{ 'SYN-RULE' = $entitySet } -FieldCatalog $catalog).AssessmentStatus |
                    Should -BeExactly 'Evaluated'
            }
            $notApplicable = & $newRule @{
                    Applicability = 'Platform'; Platforms = @('AzureAnalysisServices')
                }
            (Invoke-SsasHealthTypedRule -Rule $notApplicable -EntitySet $entitySet -Server $server `
                -EntitySetsByServer @{ 'SYN-RULE' = $entitySet } -FieldCatalog $catalog).AssessmentStatus |
                Should -BeExactly 'NotApplicable'
            $peerRule = & $newRule @{
                    Applicability = 'PeerGroup'; MinimumPeers = 1; Operator = 'PeerGreaterThanRatio'; Value = 0.5
                }
            $peerSet = [pscustomobject]@{
                Configuration = @(
                    [pscustomobject]@{
                        ServerId = 'SYN-PEER'; CollectionStatus = 'Succeeded'; EvidenceIds = @('ev-peer')
                        Attributes = [pscustomobject]@{ Volumes = @([pscustomobject]@{ FreeSpace = 10 }) }
                    }
                )
            }
            (Invoke-SsasHealthTypedRule -Rule $peerRule -EntitySet $entitySet -Server $server `
                -EntitySetsByServer @{ 'SYN-RULE' = $entitySet; 'SYN-PEER' = $peerSet } -FieldCatalog $catalog).Passed |
                Should -BeTrue
        }
    }

    It 'covers typed operator validation, allowlisted field extraction and median errors' {
        & $script:module {
            { Get-SsasHealthTypedRuleValue -Rule ([pscustomobject]@{ RuleId='X'; Entity='Configuration'; Field='Attributes.Secret' }) `
                -EntitySet ([pscustomobject]@{ Configuration=@() }) -ServerId SYN-01 `
                -FieldCatalog (Get-SsasHealthCanonicalRuleFieldCatalog) } | Should -Throw '*unapproved*'
            foreach ($operator in @('Equals', 'NotEquals', 'GreaterThan', 'GreaterThanOrEqual', 'LessThan',
                    'LessThanOrEqual', 'Between', 'In', 'NotIn', 'Exists', 'Missing',
                    'RatioGreaterThan', 'RatioGreaterThanOrEqual', 'RatioLessThan', 'RatioLessThanOrEqual')) {
                $expected = if ($operator -eq 'Between') { @(1, 2) } elseif ($operator -in @('In', 'NotIn')) { @(1, 2) } else { 1 }
                $observed = if ($operator -in @('Missing')) { $null } else { 1 }
                { Test-SsasHealthTypedComparison -Operator $operator -Observed $observed -Expected $expected } |
                    Should -Not -Throw
            }
            { Test-SsasHealthTypedComparison -Operator Unsupported -Observed 1 -Expected 1 } | Should -Throw
            $entry = [pscustomobject]@{ A = @([pscustomobject]@{ B = 42 }) }
            Get-SsasHealthPropertyPathValue -InputObject $entry -Path 'A[0].B' | Should -Be 42
            Get-SsasHealthPropertyPathValue -InputObject $entry -Path 'A[9].B' | Should -BeNullOrEmpty
            Get-SsasHealthPeerMedian -Values @(3, 1, 2) | Should -Be 2
            Get-SsasHealthPeerMedian -Values @(4, 1, 3, 2) | Should -Be 2.5
            $field = (Get-SsasHealthCanonicalRuleFieldCatalog).Fields[0]
            $rule = [pscustomobject]@{ RuleId='X'; Entity=$field.Entity; Field=$field.Path; Operator='GreaterThan'; Applicability='Always'; Value=0 }
            $empty = [pscustomobject]@{}
            $empty | Add-Member -NotePropertyName ([string]$field.Entity) -NotePropertyValue @()
            (Invoke-SsasHealthTypedRule -Rule $rule -EntitySet $empty -Server ([pscustomobject]@{ServerId='SYN-X';Platform='OnPremises'}) `
                -EntitySetsByServer @{'SYN-X'=$empty} -FieldCatalog (Get-SsasHealthCanonicalRuleFieldCatalog)).AssessmentStatus |
                Should -BeExactly 'MissingEvidence'
        }
    }

    It 'validates workflow-set dependency and activity catalog failures' {
        & $script:module {
            $a = [pscustomobject]@{ WorkflowId='A'; Definition=[pscustomobject]@{ Dependencies=@('Missing') } }
            { Resolve-SsasHealthWorkflowSet -Plans @($a) } | Should -Throw '*Undefined workflow dependency*'
            $b = [pscustomobject]@{ WorkflowId='B'; Definition=[pscustomobject]@{ Dependencies=@('C') } }
            $c = [pscustomobject]@{ WorkflowId='C'; Definition=[pscustomobject]@{ Dependencies=@('B') } }
            { Resolve-SsasHealthWorkflowSet -Plans @($b,$c) } | Should -Throw '*cycle*'
            { Resolve-SsasHealthWorkflowSet -Plans @($a,$a) } | Should -Throw '*Duplicate workflow ID*'
            $schemaPath = Join-Path $TestDrive 'bad-workflow.json'
            '{"SchemaVersion":"1.0.0","WorkflowName":"Bad","Activities":[{"Id":"A","Uses":"Unknown"}]}' | Set-Content $schemaPath
            { Read-SsasHealthWorkflowPlan -Path $schemaPath -CatalogPath (Join-Path $PSScriptRoot '../../activities/catalog.json') } |
                Should -Throw '*unknown catalog entry*'
        }
    }

    It 'projects nested operational nodes and rejects invalid job visibility serialization' {
        & $script:module {
            $node = [pscustomobject]@{
                NodeId='n-00001'; NodeType='Activity'; OperationCode='Activity.Test'; ActivityName='Test'
                Status='Failed'; StartedAtUtc='2026-01-01T00:00:00Z'; EndedAtUtc='2026-01-01T00:00:01Z'
                DurationMs=1000; Progress=$null; Failure=@{Category='Operation'}; StatusReasonCode=$null
                Association=$null; Children=@(
                    [pscustomobject]@{
                        NodeId='n-00002'; NodeType='Subactivity'; OperationCode='Activity.Step'; ActivityName='Step'
                        Status='Succeeded'; StartedAtUtc='2026-01-01T00:00:00Z'; EndedAtUtc='2026-01-01T00:00:01Z'
                        DurationMs=1000; Progress=@{Completed=1}; Failure=$null; StatusReasonCode=$null
                        Association=$null; Children=@()
                    }
                )
            }
            $projected = ConvertTo-SsasHealthJobNodeVisibility -Node $node
            $projected.Children[0].Status | Should -BeExactly 'Succeeded'
            $history = [pscustomobject]@{
                Attempts=@([pscustomobject]@{Root=$node})
                Events=@(
                    [pscustomobject]@{EventType='ActivityRetry';Data=@{Attempt=2}},
                    [pscustomobject]@{EventType='NodeEnded';Data=@{Status='Failed'}},
                    [pscustomobject]@{EventType='ActivityWarning';Data=@{}}
                )
            }
            $job = [pscustomobject]@{
                JobId='SSASHC-20260101-0001'; CorrelationId='00000000-0000-0000-0000-000000000001'
                JobStatus='Failed'; JobName='Synthetic'; JobType='Offline'; Recovery=@()
            }
            $visibility = ConvertTo-SsasHealthJobVisibility -History $history -Job $job
            $visibility.Workflows.Count | Should -Be 1
            $visibility.RetryHistory.Count | Should -Be 1
            $visibility.Failures.Count | Should -Be 1
            $visibility.Warnings.Count | Should -Be 1
        }
    }

    It 'covers diagnostic timestamp, overlap, and report classification branches' {
        & $script:module {
            { ConvertTo-SsasHealthDiagnosticTimestamp -Value 'invalid' } | Should -Throw '*invalid UTC*'
            $overlap = Get-SsasHealthIntervalOverlap -LeftStart ([DateTimeOffset]'2026-01-01T00:00:00Z') `
                -LeftEnd ([DateTimeOffset]'2026-01-01T00:00:10Z') `
                -RightStart ([DateTimeOffset]'2026-01-01T00:00:40Z') `
                -RightEnd ([DateTimeOffset]'2026-01-01T00:00:50Z') -ClockSkewSeconds 5
            $overlap | Should -BeNullOrEmpty
            $summary = Get-SsasHealthDiagnosticCounterSummary -Samples @() -ClockSkewSeconds 0
            $summary.Count | Should -Be 0
            $server = [pscustomobject]@{ServerId='SYN-X';InstanceId='instance-0001'}
            $set = [pscustomobject]@{
                PerformanceSample=@([pscustomobject]@{ServerId='SYN-X';CollectionStatus='Succeeded';ObservedAtUtc='2026-01-01T00:00:00Z';EvidenceIds=@('ev-1');Attributes=[pscustomobject]@{CounterId='physical-disk-read-latency';Value=0.01}})
                AzureMetric=@();SessionEntitySet=@();CommandEntitySet=@();LockAndWait=@();XEvent=@()
            }
            $processing = @([pscustomobject]@{
                ProcessingId='p';ServerId='SYN-X';JobAlias='job-0001';StartedAtUtc='2026-01-01T00:00:00Z'
                EndedAtUtc='2026-01-01T00:00:10Z';Outcome='Succeeded';TimestampStatus='Converted';EvidenceIds=@('ev-p')
            })
            $report = ConvertTo-SsasHealthDiagnosticServerReport -Server $server -EntitySet $set -ProcessingHistory $processing
            $report.LikelyBottleneck.Classification | Should -BeExactly 'NoneObserved'
            foreach ($exception in @(
                    [OperationCanceledException]::new(),
                    [UnauthorizedAccessException]::new('denied'),
                    [NotSupportedException]::new(),
                    [IO.InvalidDataException]::new(),
                    [IO.IOException]::new(),
                    [InvalidOperationException]::new())) {
                $record = [Management.Automation.ErrorRecord]::new($exception, 'Synthetic', [Management.Automation.ErrorCategory]::OperationStopped, $null)
                Get-SsasHealthWorkflowFailureClass -ErrorRecord $record | Should -Not -BeNullOrEmpty
            }
            $cancelSource = [Threading.CancellationTokenSource]::new()
            $cancelSource.Cancel()
            { Assert-SsasHealthWorkflowCancellation -JobDirectory $TestDrive -CancellationSource $cancelSource } |
                Should -Throw -ExceptionType ([OperationCanceledException])
        }
    }

    It 'covers executive job linkage, diagnostic generation and WhatIf without side effects' {
        $package = Join-Path $TestDrive 'release-report-package'
        $operations = Join-Path $TestDrive 'release-report-jobs'
        $null = & (Join-Path $script:root 'tools/New-SyntheticEvidence.ps1') -OutputRoot $package
        Invoke-SsasHealthBaseline -PackageRoot $package -RulesPath $script:rules | Out-Null
        Invoke-SsasHealthDiagnosticCorrelation -PackageRoot $package -Confirm:$false | Out-Null
        $job = New-SsasHealthJob -WorkflowName BaselineAssessment.Offline -PackageRoot $package `
            -RulesPath $script:rules -OperationalOutputRoot $operations -Confirm:$false
        $published = Publish-SsasHealthExecutiveSummary -PackageRoot $package -OperationalOutputRoot $operations `
            -JobId $job.JobId -Confirm:$false
        $executive = Get-Content -Raw $published.ExecutivePath | ConvertFrom-Json
        $executive.ExecutionStatus | Should -BeExactly 'Queued'
        $executive.Classification.DiagnosticInference | Should -BeTrue
        $preview = Invoke-SsasHealthDiagnosticCorrelation -PackageRoot $package -WhatIf
        $preview | Should -BeNullOrEmpty
        Publish-SsasHealthExecutiveSummary -PackageRoot $package -WhatIf | Should -BeNullOrEmpty
    }

    It 'covers offline exporter validation, missing job requests and invalid request identity' {
        { Export-SsasHealthOfflineEvidence -Server synthetic -ComputerName synthetic -ServerId SYN-EXPORT -InstanceId instance-0001 `
            -Platform AzureVM -RunId release-export -PackageRoot (Join-Path $TestDrive 'export-missing') `
            -ApproveAzureEvidence -Confirm:$false } | Should -Throw '*requires AzureResourceId*'
        $nonempty = Join-Path $TestDrive 'export-nonempty'
        $null = New-Item -ItemType Directory -Path $nonempty -Force
        'x' | Set-Content (Join-Path $nonempty 'existing.txt')
        { Export-SsasHealthOfflineEvidence -Server synthetic -ComputerName synthetic -ServerId SYN-EXPORT -InstanceId instance-0001 `
            -Platform OnPremises -RunId release-export -PackageRoot $nonempty -Confirm:$false } | Should -Throw '*new or empty*'
        $preview = Export-SsasHealthOfflineEvidence -Server synthetic -ComputerName synthetic -ServerId SYN-EXPORT `
            -InstanceId instance-0001 -Platform OnPremises -RunId release-export -PackageRoot (Join-Path $TestDrive 'export-preview') -WhatIf
        $preview.Status | Should -BeExactly 'NotExported'

        $jobRoot = Join-Path $TestDrive 'request-errors'
        $package = Join-Path $TestDrive 'request-package'
        $null = & (Join-Path $script:root 'tools/New-SyntheticEvidence.ps1') -OutputRoot $package
        $job = New-SsasHealthJob -WorkflowName BaselineAssessment.Offline -PackageRoot $package `
            -RulesPath $script:rules -OperationalOutputRoot $jobRoot -Confirm:$false
        $request = Join-Path $jobRoot "jobs/$($job.JobId)/request.json"
        Remove-Item -LiteralPath $request
        { & $script:module { param($r,$id) Read-SsasHealthJobRequest -OperationalOutputRoot $r -JobId $id } $jobRoot $job.JobId } |
            Should -Throw '*no configuration request*'
    }
}
