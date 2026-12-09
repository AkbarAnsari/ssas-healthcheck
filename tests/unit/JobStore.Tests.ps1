BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '../../src/SSAS.HealthCheck/SSAS.HealthCheck.psd1') -Force
    $script:module = Get-Module SSAS.HealthCheck
    $script:jobSchema = Join-Path $PSScriptRoot '../../schemas/raw/job.schema.json'
    $script:eventSchema = Join-Path $PSScriptRoot '../../schemas/raw/execution-event.schema.json'
}

Describe 'Job state transitions' {
    It 'enforces every documented state pair in the journal reducer' {
        & $script:module {
            $allowed = @{
                Created = @('Validating', 'Cancelling', 'Cancelled')
                Validating = @('Queued', 'Failed', 'Cancelling', 'Cancelled', 'Interrupted')
                Queued = @('Initializing', 'Running', 'Cancelling', 'Cancelled', 'Interrupted')
                Running = @('Pausing', 'Cancelling', 'Completed', 'CompletedWithWarnings', 'Failed', 'Interrupted')
                Pausing = @('Paused', 'Cancelling', 'Failed', 'Interrupted')
                Paused = @('Running', 'Cancelling', 'Cancelled', 'Interrupted')
                Cancelling = @('Cancelled', 'Completed', 'CompletedWithWarnings', 'Failed', 'Interrupted')
                Interrupted = @('Running', 'Failed', 'Cancelling', 'Cancelled')
                Initializing = @('Queued', 'Running', 'Failed', 'CancelRequested', 'Interrupted')
                CancelRequested = @('Cancelling', 'Cancelled', 'Completed', 'CompletedWithWarnings', 'Failed', 'Interrupted')
                Failed = @('Running')
            }
            $states = @($allowed.Keys) + @('Completed', 'CompletedWithWarnings', 'Failed', 'Cancelled')
            foreach ($from in $states) {
                foreach ($to in $states) {
                    $state = Initialize-SsasHealthExecutionState -WorkflowId 'SSASHC-20261207-0001.Baseline'
                    $state.Job = @{ State = $from }
                    $state.Attempts.Add(@{ AttemptId = 'at-000000000001'; Status = 'Interrupted' })
                    $nodes = [System.Collections.Generic.Dictionary[string, hashtable]]::new()
                    $nodes['n-00001'] = @{ Status = 'Succeeded'; Mandatory = $true }
                    $state.Attempts.Add(@{
                            AttemptId = 'at-000000000002'; Status = 'Running'
                            RootNodeId = if ($to -ceq 'Interrupted') { $null } else { 'n-00001' }
                            Nodes = $nodes
                        })
                    $event = [ordered]@{
                        Sequence = 1; TimestampUtc = '2026-12-07T00:00:00Z'; AttemptId = 'at-000000000002'
                        NodeId = $null; EventType = 'JobStateChanged'; Data = @{
                            State = $to
                            Recovery = ($to -ceq 'Interrupted' -or ($to -ceq 'Running' -and $from -cin @('Interrupted', 'Failed')))
                        }
                    }
                    $expected = $allowed.ContainsKey($from) -and $to -cin $allowed[$from]
                    if ($expected) {
                        Invoke-SsasHealthExecutionReducer -State $state -Record $event
                        $state.Job.State | Should -BeExactly $to -Because "$from to $to is allowed"
                    }
                    else {
                        { Invoke-SsasHealthExecutionReducer -State $state -Record $event } | Should -Throw -Because "$from to $to is invalid"
                        $state.Job.State | Should -BeExactly $from
                        $state.LastSequence | Should -Be 0
                    }
                }
            }
        }
    }

    It 'rejects success with unfinished mandatory work and interruption without recovery' {
        & $script:module {
            $state = Initialize-SsasHealthExecutionState -WorkflowId 'SSASHC-20261207-0001.Baseline'
            $state.Job = @{ State = 'Running' }
            $nodes = [System.Collections.Generic.Dictionary[string, hashtable]]::new()
            $nodes['n-00001'] = @{ Status = 'Succeeded'; Mandatory = $true }
            $nodes['n-00002'] = @{ Status = 'Running'; Mandatory = $true }
            $state.Attempts.Add(@{ AttemptId = 'at-000000000001'; Status = 'Running'; RootNodeId = 'n-00001'; Nodes = $nodes })
            $event = [ordered]@{ Sequence = 1; TimestampUtc = '2026-12-07T00:00:00Z'; AttemptId = 'at-000000000001'; NodeId = $null; EventType = 'JobStateChanged'; Data = @{ State = 'Completed'; Recovery = $false } }
            { Invoke-SsasHealthExecutionReducer -State $state -Record $event } | Should -Throw
            $event.Data = @{ State = 'Interrupted'; Recovery = $true }
            { Invoke-SsasHealthExecutionReducer -State $state -Record $event } | Should -Throw
            $state.Job.State | Should -BeExactly 'Running'
        }
    }
}

Describe 'Job allocation and journal' {
    It 'persists a validated job, rejects illegal changes before writing, and replays without the snapshot' {
        $root = Join-Path $TestDrive 'operations'
        $result = & $script:module {
            param($root)
            $context = Initialize-SsasHealthJob -OperationalOutputRoot $root -WorkflowName Baseline -WorkflowType Operation
            try {
                function Read-SharedJournalBytes([string] $path) {
                    $stream = [System.IO.File]::Open($path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
                    try {
                        $memory = [System.IO.MemoryStream]::new()
                        try { $stream.CopyTo($memory); [Convert]::ToBase64String($memory.ToArray()) }
                        finally { $memory.Dispose() }
                    }

                    finally { $stream.Dispose() }
                }
                $job = $context.State.Job
                $snapshotPath = Join-Path $context.Paths.Root 'job.json'
                $initial = [System.IO.File]::ReadAllText($snapshotPath)
                $before = Read-SharedJournalBytes $context.Paths.JournalPath
                $rejected = $false
                try { Write-SsasHealthJobTransition -Context $context -State Completed } catch [System.InvalidOperationException] { $rejected = $true }
                $after = Read-SharedJournalBytes $context.Paths.JournalPath
                Write-SsasHealthJobTransition -Context $context -State Initializing
                Write-SsasHealthJobTransition -Context $context -State Running
                $rootNode = Add-SsasHealthExecutionNode -Context $context -NodeType Workflow -OperationCode 'Workflow.Baseline' -Name 'Baseline'
                $null = Complete-SsasHealthExecutionNode -Context $context -NodeId $rootNode -Status Succeeded
                Write-SsasHealthJobTransition -Context $context -State Completed
                $snapshot = [System.IO.File]::ReadAllText($snapshotPath)
                Remove-Item -LiteralPath $snapshotPath
                $replayed = Read-SsasHealthJob -OperationalOutputRoot $root -JobId $job.JobId -WorkflowName Baseline
                [pscustomobject]@{
                    Initial = $initial; Snapshot = $snapshot; Job = $replayed; Rejected = $rejected
                    Before = $before; After = $after
                    Lines = @(Get-Content -LiteralPath $context.Paths.JournalPath)
                }
            }
            finally { Close-SsasHealthExecutionContext -Context $context }
        } $root
        $result.Job.JobId | Should -Match '^SSASHC-\d{8}-\d{4,}$'
        ([guid]::Parse($result.Job.JobGuid)) | Should -Not -Be ([guid]::Empty)
        $result.Job.State | Should -BeExactly 'Completed'
        $result.Rejected | Should -BeTrue
        $result.Before | Should -BeExactly $result.After
        Test-Json -Json $result.Initial -SchemaFile $script:jobSchema | Should -BeTrue
        Test-Json -Json $result.Snapshot -SchemaFile $script:jobSchema | Should -BeTrue
        foreach ($line in $result.Lines) { Test-Json -Json $line -SchemaFile $script:eventSchema | Should -BeTrue }
    }

    It 'rejects invalid counters and evidence roots without changing evidence' {
        $root = Join-Path $TestDrive 'invalid-counter'
        $null = New-Item -ItemType Directory -Path (Join-Path $root 'jobs') -Force
        $day = [DateTime]::UtcNow.ToString('yyyyMMdd')
        $counter = Join-Path $root "jobs/counter-$day.txt"
        [System.IO.File]::WriteAllText($counter, 'invalid')
        { & $script:module { param($path) Initialize-SsasHealthJob -OperationalOutputRoot $path -WorkflowName Baseline -WorkflowType Operation } $root } | Should -Throw
        [System.IO.File]::ReadAllText($counter) | Should -BeExactly 'invalid'
        $evidence = Join-Path $TestDrive 'evidence'
        $null = New-Item -ItemType Directory -Path $evidence
        { & $script:module { param($path) Initialize-SsasHealthJob -OperationalOutputRoot (Join-Path $path 'operations') -EvidenceRoot @($path) -WorkflowName Baseline -WorkflowType Operation } $evidence } | Should -Throw
        @(Get-ChildItem -LiteralPath $evidence -Force).Count | Should -Be 0
    }

    It 'records an interruption only after an unfinished attempt is recovered' {
        $root = Join-Path $TestDrive 'recovery'
        $result = & $script:module {
            param($root)
            $context = Initialize-SsasHealthJob -OperationalOutputRoot $root -WorkflowName Baseline -WorkflowType Operation
            $jobId = $context.State.Job.JobId
            $jobDirectory = $context.Paths.Root
            $workflowId = $context.WorkflowId
            Write-SsasHealthJobTransition -Context $context -State Initializing
            Close-SsasHealthExecutionContext -Context $context
            $context = Open-SsasHealthExecutionContext -OperationalOutputRoot $jobDirectory -WorkflowId $workflowId -WorkflowType Operation -Resume
            try {
                $context.State.Job.JobStatus | Should -BeExactly 'Interrupted'
                Read-SsasHealthJob -OperationalOutputRoot $root -JobId $jobId -WorkflowName Baseline
            }
            finally { Close-SsasHealthExecutionContext -Context $context }
        } $root
        $result.State | Should -BeExactly 'Interrupted'
    }

    It 'allocates distinct identifiers across concurrent writers' {
        $root = Join-Path $TestDrive 'parallel'
        $manifest = (Resolve-Path (Join-Path $PSScriptRoot '../../src/SSAS.HealthCheck/SSAS.HealthCheck.psd1')).Path
        $jobs = @(1..32 | ForEach-Object -Parallel {
            $ErrorActionPreference = 'Stop'
            Import-Module $using:manifest -Force
            & (Get-Module SSAS.HealthCheck) {
                param($path)
                $context = Initialize-SsasHealthJob -OperationalOutputRoot $path -WorkflowName Baseline -WorkflowType Operation
                try { [pscustomobject]@{ Id = $context.State.Job.JobId; Guid = $context.State.Job.JobGuid } }
                finally { Close-SsasHealthExecutionContext -Context $context }
            } $using:root
        } -ThrottleLimit 8)
        $jobs.Count | Should -Be 32
        @($jobs.Id | Select-Object -Unique).Count | Should -Be 32
        @($jobs.Guid | Select-Object -Unique).Count | Should -Be 32
    }
}

Describe 'Public job queries' {
    It 'reads the journal by ID and rebuilds the identical index after deletion' {
        $root = Join-Path $TestDrive 'public-jobs'
        $ids = @(& $script:module {
            param($root)
            foreach ($name in @('First', 'Second')) {
                $context = Initialize-SsasHealthJob -OperationalOutputRoot $root -WorkflowName $name -WorkflowType Operation
                try {
                    if ($name -eq 'Second') {
                        Write-SsasHealthJobTransition -Context $context -State Initializing
                        Write-SsasHealthJobTransition -Context $context -State Failed
                    }
                    $context.State.Job.JobId
                }
                finally { Close-SsasHealthExecutionContext -Context $context }
            }
        } $root)
        $index = Join-Path $root 'jobs/index.jsonl'
        $snapshot = Join-Path $root "jobs/$($ids[0])/job.json"
        Remove-Item -LiteralPath $snapshot
        $job = Get-SsasHealthJob -OperationalOutputRoot $root -JobId $ids[0]
        $job.JobStatus | Should -BeExactly 'Interrupted'
        $job.Workflows[0].WorkflowId | Should -BeExactly "$($ids[0]).First"
        Test-Path -LiteralPath $snapshot | Should -BeFalse
        { Get-SsasHealthJob -OperationalOutputRoot $root -JobId 'SSASHC-20000101-0001' } |
            Should -Throw -ExceptionType ([System.IO.FileNotFoundException])
        (Get-SsasHealthJob -OperationalOutputRoot $root -List -State Failed).JobId | Should -BeExactly $ids[1]
        $before = @(Get-SsasHealthJob -OperationalOutputRoot $root -List) | ConvertTo-Json -Depth 8
        $indexText = [System.IO.File]::ReadAllText($index)
        Remove-Item -LiteralPath $index
        Get-SsasHealthJob -OperationalOutputRoot $root -List -Rebuild -WhatIf
        Test-Path -LiteralPath $index | Should -BeFalse
        $after = @(Get-SsasHealthJob -OperationalOutputRoot $root -List -Rebuild) | ConvertTo-Json -Depth 8
        $after | Should -BeExactly $before
        [System.IO.File]::ReadAllText($index) | Should -BeExactly $indexText
        (@(Get-SsasHealthJob -OperationalOutputRoot $root -List) | ConvertTo-Json -Depth 8) | Should -BeExactly $before
    }

    It 'returns activities, subactivities, and durations for a 17-server job in under one second' {
        $root = Join-Path $TestDrive 'estate-job'
        $id = & $script:module {
            param($root)
            $context = Initialize-SsasHealthJob -OperationalOutputRoot $root -WorkflowName Baseline -WorkflowType Estate
            try {
                $workflow = Add-SsasHealthExecutionNode -Context $context -NodeType Workflow -OperationCode 'Workflow.Baseline' -Name Baseline
                foreach ($number in 1..17) {
                    $server = Add-SsasHealthExecutionNode -Context $context -ParentNodeId $workflow -NodeType ServerScope -OperationCode 'Server.Assess' -Name 'Synthetic server' -ServerId "SYN-$number"
                    $action = Add-SsasHealthExecutionNode -Context $context -ParentNodeId $server -NodeType Action -OperationCode 'Action.Collect' -Name Collect
                    $activity = Add-SsasHealthExecutionNode -Context $context -ParentNodeId $action -NodeType Activity -OperationCode 'Collect.Dmv' -Name DMV
                    $subactivity = Add-SsasHealthExecutionNode -Context $context -ParentNodeId $activity -NodeType Subactivity -OperationCode 'Dmv.Rowset' -Name Rowset
                    foreach ($node in @($subactivity, $activity, $action, $server)) {
                        $null = Complete-SsasHealthExecutionNode -Context $context -NodeId $node -Status Succeeded
                    }
                }
                $context.State.Job.JobId
            }
            finally { Close-SsasHealthExecutionContext -Context $context }
        } $root
        $timer = [System.Diagnostics.Stopwatch]::StartNew()
        $job = Get-SsasHealthJob -OperationalOutputRoot $root -JobId $id
        $timer.Stop()
        $timer.Elapsed.TotalSeconds | Should -BeLessThan 1
        $servers = $job.Workflows[0].Attempts[0].Root.Children
        $servers.Count | Should -Be 17
        $subactivity = $servers[0].Children[0].Children[0].Children[0]
        $subactivity.NodeType | Should -BeExactly 'Subactivity'
        $subactivity.DurationMs | Should -Not -BeNullOrEmpty
    }
}
