BeforeAll {
    $script:root = (Resolve-Path (Join-Path $PSScriptRoot '../..')).Path
    Import-Module (Join-Path $script:root 'src/SSAS.HealthCheck/SSAS.HealthCheck.psd1') -Force
    $script:module = Get-Module SSAS.HealthCheck
    $script:rules = Join-Path $script:root 'config/rules/baseline.json'
    function New-EnginePackage {
        $path = Join-Path $TestDrive "engine-package-$([guid]::NewGuid().ToString('N'))"
        $null = & (Join-Path $script:root 'tools/New-SyntheticEvidence.ps1') -OutputRoot $path
        $path
    }
    function New-EnginePlan {
        $plan = & $script:module {
            param($root)
            Read-SsasHealthWorkflowPlan -Path (Join-Path $root 'workflows/BaselineAssessment.Offline.workflow.json') `
                -CatalogPath (Join-Path $root 'activities/catalog.json')
        } $script:root
        $plan
    }
    function Invoke-TestEngine {
        param($Root, $Job, $Plan, [switch] $Resume)
        & $script:module {
            param($root, $job, $plan, $resume)
            $context = Open-SsasHealthExecutionContext -OperationalOutputRoot (Join-Path $root "jobs/$($job.JobId)") `
                -WorkflowId $job.WorkflowReferences[0] -WorkflowType Offline -Resume
            try {
                Write-SsasHealthJobTransition -Context $context -State Running -Recovery:$resume
                try {
                    Invoke-SsasHealthWorkflowPlanEngine -Context $context `
                        -Request (Read-SsasHealthJobRequest -OperationalOutputRoot $root -JobId $job.JobId) `
                        -Plans @($plan) -JobDirectory (Join-Path $root "jobs/$($job.JobId)") -Resume:$resume
                    Write-SsasHealthJobTransition -Context $context -State Completed
                }
                catch {
                    if ($context.State.Job.JobStatus -ceq 'Running') {
                        Write-SsasHealthJobTransition -Context $context -State Failed
                    }
                    throw
                }
            }
            finally { Close-SsasHealthExecutionContext -Context $context }
        } $Root $Job $Plan $Resume
    }
    function Install-SyntheticEngineHandler {
        & $script:module {
            $body = [scriptblock]::Create(@'
param([string] $PackageRoot, [string] $RulesPath, [object] $TrackingScope)
if (-not $script:SyntheticAttempts) { $script:SyntheticAttempts = @{} }
$script:SyntheticAttempts[$RulesPath] = [int]$script:SyntheticAttempts[$RulesPath] + 1
if ($script:SyntheticFailures -and $script:SyntheticFailures[$RulesPath]) {
    throw [IO.IOException]::new('synthetic persistent transient failure')
}
if ([int]$script:SyntheticAttempts[$RulesPath] -le 1 -and $RulesPath -ceq 'retry-path') {
    throw [IO.IOException]::new('synthetic transient failure')
}
if ($RulesPath -ceq 'permission-path') { throw [UnauthorizedAccessException]::new('permission denied') }
if ($RulesPath -ceq 'cancel-path') { [IO.File]::WriteAllText($script:SyntheticCancelPath, 'cancel') }
[pscustomobject]@{ Status = 'Succeeded'; RunId = 'synthetic' }
'@)
            Set-Item -Path function:script:Invoke-SsasHealthSyntheticActivity -Value $body
            $script:SsasHealthWorkflowHandlers['Activity.AssessOffline'] = 'Invoke-SsasHealthSyntheticActivity'
            $script:SyntheticAttempts = @{}
            $script:SyntheticFailures = @{}
        }
    }
}

Describe 'Workflow activity engine' {
    BeforeEach {
    }

    It 'executes a DAG sequentially in dependency order and retains activity attempts' {
        $root = Join-Path $TestDrive 'dag-operations'
        $package = New-EnginePackage
        $job = New-SsasHealthJob -WorkflowName BaselineAssessment.Offline -PackageRoot $package `
            -RulesPath $script:rules -OperationalOutputRoot $root -Confirm:$false
        $plan = New-EnginePlan
        $template = $plan.Activities[0]
        $plan.Activities = @(
            [pscustomobject]@{ Id = 'A'; Uses = 'Activity.WaitForPath'; DependsOn = @(); DependencyMode = 'AllSucceeded'; Parameters = @{ Path = $package }; Mandatory = $true; MaxAttempts = 1 }
            [pscustomobject]@{ Id = 'B'; Uses = 'Activity.WaitForPath'; DependsOn = @('A'); DependencyMode = 'AllSucceeded'; Parameters = @{ Path = $package }; Mandatory = $true; MaxAttempts = 1 }
            [pscustomobject]@{ Id = 'C'; Uses = 'Activity.WaitForPath'; DependsOn = @('A', 'B'); DependencyMode = 'AllSucceeded'; Parameters = @{ Path = $package }; Mandatory = $true; MaxAttempts = 1 }
        )
        Invoke-TestEngine -Root $root -Job $job -Plan $plan
        $history = Get-SsasHealthJobHistory -OperationalOutputRoot $root -JobId $job.JobId
        ($history.Attempts[-1].Root.Children.Association.ActivityId -join ',') | Should -BeExactly 'A,B,C'
        @($history.Events | Where-Object EventType -eq WorkflowStarted).Count | Should -Be 1
        @($history.Events | Where-Object EventType -eq WorkflowEnded).Count | Should -Be 1
        @($history.Events | Where-Object { $_.EventId }).Count | Should -Be $history.Events.Count
    }

    It 'retries only transient failures and preserves the failed attempt' {
        $root = Join-Path $TestDrive 'retry'
        $package = New-EnginePackage
        $job = New-SsasHealthJob -WorkflowName BaselineAssessment.Offline -PackageRoot $package `
            -RulesPath $script:rules -OperationalOutputRoot $root -Confirm:$false
        Install-SyntheticEngineHandler
        $plan = New-EnginePlan
        $plan.Activities[0].Parameters = @{ RulesPath = 'retry-path' }
        Invoke-TestEngine -Root $root -Job $job -Plan $plan
        & $script:module { $script:SyntheticAttempts['retry-path'] } | Should -Be 2
        $history = Get-SsasHealthJobHistory -OperationalOutputRoot $root -JobId $job.JobId
        @($history.Events | Where-Object EventType -eq ActivityRetry).Count | Should -Be 1
        @($history.Attempts[-1].Root.Children | Where-Object OperationCode -eq Activity.Execute).Count | Should -Be 2
        @($history.Attempts[-1].Root.Children | Where-Object Status -eq Failed).Count | Should -Be 1
    }

    It 'does not retry permission failures' {
        $root = Join-Path $TestDrive 'permission'
        Install-SyntheticEngineHandler
        $package = New-EnginePackage
        $job = New-SsasHealthJob -WorkflowName BaselineAssessment.Offline -PackageRoot $package `
            -RulesPath permission-path -OperationalOutputRoot $root -Confirm:$false
        { Invoke-TestEngine -Root $root -Job $job -Plan (New-EnginePlan) } | Should -Throw
        & $script:module { $script:SyntheticAttempts['permission-path'] } | Should -Be 1
        $classification = & $script:module {
            try { throw [UnauthorizedAccessException]::new('permission denied') }
            catch { Get-SsasHealthWorkflowFailureClass -ErrorRecord $_ }
        }
        $classification | Should -BeExactly 'Permission'
    }

    It 'marks a cooperative timeout as failed without retrying a non-permitted activity' {
        $root = Join-Path $TestDrive 'timeout'
        $package = New-EnginePackage
        $job = New-SsasHealthJob -WorkflowName BaselineAssessment.Offline -PackageRoot $package `
            -RulesPath $script:rules -OperationalOutputRoot $root -Confirm:$false
        $plan = New-EnginePlan
        $plan.Activities[0].Uses = 'Activity.Delay'
        $plan.Activities[0].Parameters = @{ Milliseconds = 1200 }
        $plan.Activities[0].TimeoutSeconds = 1
        $plan.RetryPolicy.MaxAttempts = 1
        {
            & $script:module {
                param($root, $job, $plan)
                $context = Open-SsasHealthExecutionContext -OperationalOutputRoot (Join-Path $root "jobs/$($job.JobId)") `
                    -WorkflowId $job.WorkflowReferences[0] -WorkflowType Offline -Resume
                try {
                    Write-SsasHealthJobTransition -Context $context -State Running
                    Invoke-SsasHealthWorkflowPlanEngine -Context $context -Request (Read-SsasHealthJobRequest -OperationalOutputRoot $root -JobId $job.JobId) `
                        -Plans @($plan) -JobDirectory (Join-Path $root "jobs/$($job.JobId)")
                }
                finally { Close-SsasHealthExecutionContext -Context $context }
            } $root $job $plan
        } | Should -Throw
    }

    It 'executes multiple workflows in one job and records stable workflow events' {
        $root = Join-Path $TestDrive 'multiple'
        $package = New-EnginePackage
        $job = New-SsasHealthJob -WorkflowName @('BaselineAssessment.Offline', 'BaselineAssessment.Offline.Verify') `
            -PackageRoot $package -RulesPath $script:rules -OperationalOutputRoot $root -Confirm:$false
        $result = Start-SsasHealthJob -OperationalOutputRoot $root -JobId $job.JobId -Confirm:$false
        $result.JobStatus | Should -BeExactly 'Completed'
        $status = Get-SsasHealthJobStatus -OperationalOutputRoot $root -JobId $job.JobId
        $status.WorkflowReferences.Count | Should -Be 2
        $history = Get-SsasHealthJobHistory -OperationalOutputRoot $root -JobId $job.JobId
        @($history.Events | Where-Object EventType -eq WorkflowStarted).Count | Should -Be 2
        @($history.Events | Where-Object EventType -eq WorkflowEnded).Count | Should -Be 2
    }

    It 'resumes failed idempotent activity recovery without repeating completed dependencies' {
        $root = Join-Path $TestDrive 'failed-recovery'
        $package = New-EnginePackage
        $job = New-SsasHealthJob -WorkflowName BaselineAssessment.Offline -PackageRoot $package `
            -RulesPath $script:rules -OperationalOutputRoot $root -Confirm:$false
        Install-SyntheticEngineHandler
        $plan = New-EnginePlan
        $plan.RetryPolicy.MaxAttempts = 1
        $template = $plan.Activities[0]
        $plan.Activities = @(
            [pscustomobject]@{ Id = 'A'; Uses = $template.Uses; DependsOn = @(); DependencyMode = 'AllSucceeded'; Parameters = @{ RulesPath = 'A' }; Mandatory = $true; MaxAttempts = 1 }
            [pscustomobject]@{ Id = 'B'; Uses = $template.Uses; DependsOn = @('A'); DependencyMode = 'AllSucceeded'; Parameters = @{ RulesPath = 'B' }; Mandatory = $true; MaxAttempts = 1 }
        )
        & $script:module { $script:SyntheticFailures['B'] = $true }
        { Invoke-TestEngine -Root $root -Job $job -Plan $plan } | Should -Throw
        & $script:module { $script:SyntheticFailures.Remove('B') }
        $resumePlan = $plan
        Invoke-TestEngine -Root $root -Job $job -Plan $resumePlan -Resume
        $attempts = & $script:module { [pscustomobject]@{ A = $script:SyntheticAttempts['A']; B = $script:SyntheticAttempts['B'] } }
        $attempts.A | Should -Be 1
        $attempts.B | Should -Be 2
    }

    It 'observes durable cancellation at an activity boundary' {
        $root = Join-Path $TestDrive 'cancel'
        $package = New-EnginePackage
        $job = New-SsasHealthJob -WorkflowName BaselineAssessment.Offline -PackageRoot $package `
            -RulesPath cancel-path -OperationalOutputRoot $root -Confirm:$false
        Install-SyntheticEngineHandler
        & $script:module {
            param($root, $job)
            $script:SyntheticCancelPath = Join-Path $root "jobs/$($job.JobId)/cancel.request"
        } $root $job
        { Invoke-TestEngine -Root $root -Job $job -Plan (New-EnginePlan) } | Should -Throw '*cancellation*'
    }

    It 'never blindly repeats a failed non-idempotent activity on recovery' {
        $root = Join-Path $TestDrive 'non-idempotent'
        $package = New-EnginePackage
        $job = New-SsasHealthJob -WorkflowName BaselineAssessment.Offline -PackageRoot $package `
            -RulesPath 'always-transient' -OperationalOutputRoot $root -Confirm:$false
        Install-SyntheticEngineHandler
        $plan = New-EnginePlan
        $plan.Registry['Activity.AssessOffline'].Idempotency = 'NonIdempotent'
        $plan.RetryPolicy.MaxAttempts = 1
        $plan.Activities[0].MaxAttempts = 1
        & $script:module { $script:SyntheticFailures['always-transient'] = $true }
        { Invoke-TestEngine -Root $root -Job $job -Plan $plan } | Should -Throw
        & $script:module { $script:SyntheticFailures.Remove('always-transient') }
        { Invoke-TestEngine -Root $root -Job $job -Plan $plan -Resume } | Should -Throw '*not safely repeatable*'
    }

    It 'deduplicates durable event-handler acknowledgements' {
        $root = Join-Path $TestDrive 'events'
        $package = New-EnginePackage
        $job = New-SsasHealthJob -WorkflowName BaselineAssessment.Offline -PackageRoot $package `
            -RulesPath $script:rules -OperationalOutputRoot $root -Confirm:$false
        $values = & $script:module {
            param($root, $job)
            $context = Open-SsasHealthExecutionContext -OperationalOutputRoot (Join-Path $root "jobs/$($job.JobId)") `
                -WorkflowId $job.WorkflowReferences[0] -WorkflowType Offline -Resume
            try {
                $first = Write-SsasHealthWorkflowEventOnce -Context $context -SourceEventId "$($job.JobId)-E1" -Handler 'Synthetic'
                $second = Write-SsasHealthWorkflowEventOnce -Context $context -SourceEventId "$($job.JobId)-E1" -Handler 'Synthetic'
                $count = @($context.State.ProcessedEventIds).Count
                [pscustomobject]@{ First = $first; Second = $second; Count = $count }
            }
            finally { Close-SsasHealthExecutionContext -Context $context }
        } $root $job
        $values.First | Should -BeTrue
        $values.Second | Should -BeFalse
        $values.Count | Should -Be 1
        $history = Get-SsasHealthJobHistory -OperationalOutputRoot $root -JobId $job.JobId
        @($history.Events | Where-Object EventType -eq EventProcessed).Count | Should -Be 1
    }
}
