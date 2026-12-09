BeforeAll {
    $script:root = (Resolve-Path (Join-Path $PSScriptRoot '../..')).Path
    Import-Module (Join-Path $script:root 'src/SSAS.HealthCheck/SSAS.HealthCheck.psd1') -Force
    $script:module = Get-Module SSAS.HealthCheck
    $script:rules = Join-Path $script:root 'config/rules/baseline.json'

    function New-TestPackage {
        $path = Join-Path $TestDrive "evidence-$([guid]::NewGuid().ToString('N'))"
        $null = & (Join-Path $script:root 'tools/New-SyntheticEvidence.ps1') -OutputRoot $path
        $path
    }
}

Describe 'First-class job lifecycle' {
    It 'creates a queued job with stable identity and no secret-bearing request fields' {
        $root = Join-Path $TestDrive 'create'
        $package = New-TestPackage
        $job = New-SsasHealthJob -WorkflowName BaselineAssessment.Offline -JobName 'Synthetic offline' `
            -PackageRoot $package -RulesPath $script:rules -OperationalOutputRoot $root `
            -RequestedBy 'synthetic-operator' -Confirm:$false
        $job.JobId | Should -Match '^SSASHC-\d{8}-\d{4,}$'
        [guid]::Parse($job.CorrelationId) | Should -Not -Be ([guid]::Empty)
        $job.JobStatus | Should -BeExactly 'Queued'
        $status = Get-SsasHealthJobStatus -OperationalOutputRoot $root -JobId $job.JobId
        $status.JobName | Should -BeExactly 'Synthetic offline'
        $status.StartedAtUtc | Should -BeNullOrEmpty
        $status.WorkflowReferences | Should -Contain $status.WorkflowId
        $request = Get-Content -LiteralPath (Join-Path $root "jobs/$($job.JobId)/request.json") -Raw
        $request | Should -Not -Match '(?i)(password|clientsecret|authorization|api.?key)\s*[=:]'
        $request | Should -Not -Match 'SecureString'
    }

    It 'starts once, exposes history, and rejects an invalid second start' {
        $root = Join-Path $TestDrive 'start'
        $package = New-TestPackage
        $job = New-SsasHealthJob -WorkflowName BaselineAssessment.Offline -PackageRoot $package `
            -RulesPath $script:rules -OperationalOutputRoot $root -Confirm:$false
        $result = Start-SsasHealthJob -OperationalOutputRoot $root -JobId $job.JobId -Confirm:$false
        $result.JobStatus | Should -BeIn @('Completed', 'CompletedWithWarnings')
        $status = Get-SsasHealthJobStatus -OperationalOutputRoot $root -JobId $job.JobId
        $status.StartedAtUtc | Should -Not -BeNullOrEmpty
        $status.CompletedAtUtc | Should -Not -BeNullOrEmpty
        $history = Get-SsasHealthJobHistory -OperationalOutputRoot $root -JobId $job.JobId
        @($history.Attempts).Count | Should -Be 2
        @($history.Events | Where-Object EventType -eq JobStateChanged | ForEach-Object JobStatus) |
            Should -Contain 'Running'
        $history.Events.EventId | Select-Object -Unique | Should -HaveCount $history.Events.Count
        { Start-SsasHealthJob -OperationalOutputRoot $root -JobId $job.JobId -Confirm:$false } | Should -Throw
    }

    It 'stops a queued job durably and rejects start afterward' {
        $root = Join-Path $TestDrive 'stop'
        $package = New-TestPackage
        $job = New-SsasHealthJob -WorkflowName BaselineAssessment.Offline -PackageRoot $package `
            -RulesPath $script:rules -OperationalOutputRoot $root -Confirm:$false
        $stopped = Stop-SsasHealthJob -OperationalOutputRoot $root -JobId $job.JobId -Confirm:$false
        $stopped.JobStatus | Should -BeExactly 'Cancelled'
        Test-Path -LiteralPath (Join-Path $root "jobs/$($job.JobId)/cancel.request") -PathType Leaf | Should -BeTrue
        { Start-SsasHealthJob -OperationalOutputRoot $root -JobId $job.JobId -Confirm:$false } | Should -Throw
    }

    It 'keeps independent jobs isolated when another job journal is corrupted' {
        $root = Join-Path $TestDrive 'isolation'
        $package = New-TestPackage
        $one = New-SsasHealthJob -WorkflowName BaselineAssessment.Offline -PackageRoot $package -RulesPath $script:rules -OperationalOutputRoot $root -Confirm:$false
        $two = New-SsasHealthJob -WorkflowName BaselineAssessment.Offline -PackageRoot $package -RulesPath $script:rules -OperationalOutputRoot $root -Confirm:$false
        $journal = Join-Path $root "jobs/$($one.JobId)/$($one.WorkflowReferences[0])/execution-events.jsonl"
        Add-Content -LiteralPath $journal -NoNewline -Value '{"SchemaVersion":"1.0.0"'
        { Get-SsasHealthJob -OperationalOutputRoot $root -JobId $one.JobId } | Should -Throw '*incomplete final*'
        (Get-SsasHealthJob -OperationalOutputRoot $root -JobId $two.JobId).JobStatus | Should -BeExactly 'Queued'
    }

    It 'identifies an orphaned running job as Interrupted and resumes in a new attempt' {
        $root = Join-Path $TestDrive 'recovery'
        $package = New-TestPackage
        $job = New-SsasHealthJob -WorkflowName BaselineAssessment.Offline -PackageRoot $package -RulesPath $script:rules -OperationalOutputRoot $root -Confirm:$false
        & $script:module {
            param($root, $job)
            $context = Open-SsasHealthExecutionContext -OperationalOutputRoot (Join-Path $root "jobs/$($job.JobId)") `
                -WorkflowId $job.WorkflowReferences[0] -WorkflowType Offline -Resume
            Write-SsasHealthJobTransition -Context $context -State Running
            $null = Add-SsasHealthExecutionNode -Context $context -NodeType Workflow -OperationCode 'Workflow.Baseline' -Name BaselineAssessment.Offline
            $context.JournalStream.Dispose()
            $context.LockStream.Dispose()
        } $root $job
        (Get-SsasHealthJobStatus -OperationalOutputRoot $root -JobId $job.JobId).JobStatus | Should -BeExactly 'Interrupted'
        $result = Resume-SsasHealthJob -OperationalOutputRoot $root -JobId $job.JobId -Confirm:$false
        $result.JobStatus | Should -BeIn @('Completed', 'CompletedWithWarnings')
        $history = Get-SsasHealthJobHistory -OperationalOutputRoot $root -JobId $job.JobId
        @($history.Attempts | Where-Object Status -eq Interrupted).Count | Should -BeGreaterThan 0
        @($history.Attempts).Count | Should -BeGreaterThan 2
    }

    It 'rejects credential-shaped metadata before allocating a job' {
        $root = Join-Path $TestDrive 'secrets'
        $package = New-TestPackage
        { New-SsasHealthJob -WorkflowName BaselineAssessment.Offline -PackageRoot $package -RulesPath $script:rules `
                -OperationalOutputRoot $root -JobName 'password=hunter2' -Confirm:$false } | Should -Throw '*cannot contain credential*'
        Test-Path -LiteralPath (Join-Path $root 'jobs') | Should -BeFalse
    }

    It 'serializes concurrent New requests' {
        $root = Join-Path $TestDrive 'parallel-new'
        $package = New-TestPackage
        $manifest = (Resolve-Path (Join-Path $script:root 'src/SSAS.HealthCheck/SSAS.HealthCheck.psd1')).Path
        $jobs = @(1..12 | ForEach-Object -Parallel {
            Import-Module $using:manifest -Force
            New-SsasHealthJob -WorkflowName BaselineAssessment.Offline -PackageRoot $using:package `
                -RulesPath $using:rules -OperationalOutputRoot $using:root -Confirm:$false
        } -ThrottleLimit 6)
        @($jobs.JobId | Select-Object -Unique).Count | Should -Be 12
        @(Get-SsasHealthJob -OperationalOutputRoot $root -List).Count | Should -Be 12
    }
}
