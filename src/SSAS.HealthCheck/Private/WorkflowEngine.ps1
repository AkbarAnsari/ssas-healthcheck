function Write-SsasHealthWorkflowEvent {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [object] $Context,
        [Parameter(Mandatory)] [string] $EventType,
        [AllowNull()] [string] $NodeId,
        [System.Collections.IDictionary] $Data = @{}
    )

    $attempt = Get-SsasHealthExecutionCurrentAttempt -Context $Context
    Write-SsasHealthExecutionEvent -Context $Context -EventType $EventType -AttemptId $attempt.AttemptId `
        -NodeId $NodeId -Data $Data -Durable
}

function Write-SsasHealthWorkflowEventOnce {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [object] $Context,
        [Parameter(Mandatory)] [string] $SourceEventId,
        [Parameter(Mandatory)] [string] $Handler
    )

    if ($Context.State.ProcessedEventIds.ContainsKey($SourceEventId) -and
        $Context.State.ProcessedEventIds[$SourceEventId] -ceq $Handler) {
        return $false
    }
    Write-SsasHealthWorkflowEvent -Context $Context -EventType EventProcessed -NodeId $null `
        -Data ([ordered]@{ SourceEventId = $SourceEventId; Handler = $Handler }) | Out-Null
    $true
}

function Get-SsasHealthWorkflowFailureClass {
    [CmdletBinding()]
    param([Parameter(Mandatory)] [System.Management.Automation.ErrorRecord] $ErrorRecord)

    $exception = $ErrorRecord.Exception
    if ($exception -is [OperationCanceledException] -or $exception -is [TimeoutException]) { return 'Transient' }
    if ($exception -is [UnauthorizedAccessException] -or $exception.Message -cmatch '(?i)permission|denied|unauthorized|forbidden') { return 'Permission' }
    if ($exception -is [NotSupportedException] -or $exception.Message -cmatch '(?i)not supported|capability unavailable') { return 'Unsupported' }
    if ($exception -is [IO.InvalidDataException] -or $exception -is [ArgumentException] -or
        $exception.Message -cmatch '(?i)schema|invalid configuration|validation failed') { return 'Validation' }
    if ($exception -is [IO.IOException] -or $exception.Message -cmatch '(?i)timed? ?out|temporar|transient|throttl|connection reset') {
        return 'Transient'
    }
    'Permanent'
}

function Assert-SsasHealthWorkflowCancellation {
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string] $JobDirectory, [AllowNull()] [object] $CancellationSource)

    if ((Test-Path -LiteralPath (Join-Path $JobDirectory 'cancel.request') -PathType Leaf) -or
        ($null -ne $CancellationSource -and $CancellationSource.IsCancellationRequested)) {
        if ($null -ne $CancellationSource) { $CancellationSource.Cancel() }
        throw [OperationCanceledException]::new('Workflow cancellation was requested.')
    }
}

function Get-SsasHealthWorkflowActivityArgument {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [object] $Request,
        [Parameter(Mandatory)] [object] $Activity,
        [Parameter(Mandatory)] [object] $ActivityDefinition,
        [Parameter(Mandatory)] [object] $Scope,
        [switch] $Resume
    )

    $arguments = @{
        PackageRoot = [string]$Request.PackageRoot; RulesPath = [string]$Request.RulesPath
        ErrorAction = 'Stop'; TrackingScope = $Scope
    }
    foreach ($key in @($Activity.Parameters.Keys)) { $arguments[[string]$key] = $Activity.Parameters[$key] }
    if ($Request.JobType -ceq 'Estate') {
        $arguments.InventoryPath = [string]$Request.InventoryPath
        $arguments.RunId = [string]$Request.RunId
        $arguments.Resume = [bool]$Resume
        $arguments.Confirm = $false
    }
    elseif ($Request.AssessmentContextPath) {
        $arguments.AssessmentContextPath = [string]$Request.AssessmentContextPath
    }
    $handler = Get-Command -Name $script:SsasHealthWorkflowHandlers[[string]$Activity.Uses] -CommandType Function -ErrorAction Stop
    foreach ($key in @($arguments.Keys)) {
        if (-not $handler.Parameters.ContainsKey([string]$key) -and $key -cne 'ErrorAction') {
            $null = $arguments.Remove($key)
        }
    }
    if ($handler.Parameters.ContainsKey('CancellationToken')) {
        $arguments.CancellationToken = [System.Threading.CancellationToken]$ActivityDefinition.Token
    }
    $arguments
}

function Invoke-SsasHealthRegisteredActivity {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string] $HandlerName,
        [Parameter(Mandatory)] [System.Collections.IDictionary] $Arguments
    )

    & $HandlerName @Arguments
}

function Invoke-SsasHealthWorkflowPlanEngine {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [object] $Context,
        [Parameter(Mandatory)] [object] $Request,
        [Parameter(Mandatory)] [object[]] $Plans,
        [Parameter(Mandatory)] [string] $JobDirectory,
        [switch] $Resume
    )

    $attempt = Get-SsasHealthExecutionCurrentAttempt -Context $Context
    $multiple = $Plans.Count -gt 1
    $coordinatorId = if ($multiple) {
        Add-SsasHealthExecutionNode -Context $Context -NodeType Workflow -OperationCode 'Workflow.JobCoordinator' `
            -Name 'Job workflow coordinator' -RunId $Request.RunId
    } else { $null }
    $previous = @{}
    if ($Resume) {
        foreach ($oldAttempt in @($Context.State.Attempts | Where-Object { $_.AttemptId -cne $attempt.AttemptId })) {
            foreach ($node in @($oldAttempt.Nodes.Values | Where-Object { $_.NodeType -ceq 'Activity' -and $_.Association })) {
                $key = "$($node.Association.WorkflowId)|$($node.Association.ActivityId)"
                if (-not $previous.ContainsKey($key) -or $node.Status -in @('Succeeded', 'Partial', 'Skipped', 'NotApplicable')) {
                    $previous[$key] = $node
                }
            }
        }
    }

    $results = [System.Collections.Generic.List[object]]::new()
    foreach ($plan in $Plans) {
        $workflowId = "$($Context.State.Job.JobId).$($plan.WorkflowId)"
        Write-SsasHealthWorkflowEvent -Context $Context -EventType WorkflowStarted -NodeId $coordinatorId -Data ([ordered]@{
            WorkflowId = $workflowId; WorkflowVersion = $plan.WorkflowVersion
        }) | Out-Null
        $workflowNode = Add-SsasHealthExecutionNode -Context $Context `
            -ParentNodeId $coordinatorId -NodeType Workflow -OperationCode 'Workflow.Registered' `
            -Name $plan.WorkflowName -RunId $Request.RunId `
            -Association ([ordered]@{ Kind = 'Workflow'; WorkflowId = $workflowId; WorkflowVersion = $plan.WorkflowVersion })
        $activityStates = @{}
        foreach ($activity in @($plan.Activities)) {
            Assert-SsasHealthWorkflowCancellation -JobDirectory $JobDirectory
            $metadata = $plan.Registry[[string]$activity.Uses]
            $dependencies = @($activity.DependsOn)
            $blocked = @($dependencies | Where-Object { $activityStates[[string]$_] -notin @('Succeeded', 'Partial') })
            $terminalFailed = @($dependencies | Where-Object { $activityStates[[string]$_] -in @('Failed', 'Cancelled', 'Skipped', 'NotApplicable') })
            $priorKey = "$workflowId|$($activity.Id)"
            if ($Resume -and $previous.ContainsKey($priorKey) -and $previous[$priorKey].Status -notin @('Succeeded', 'Partial', 'Skipped', 'NotApplicable') -and
                ($metadata.Idempotency -ceq 'NonIdempotent' -or
                    ($metadata.Idempotency -ceq 'ResumeSkipOnly' -and $Request.JobType -cne 'Estate'))) {
                throw [InvalidOperationException]::new("Activity '$($activity.Id)' is not safely repeatable after '$($previous[$priorKey].Status)'.")
            }
            if ($previous.ContainsKey($priorKey) -and $previous[$priorKey].Status -in @('Succeeded', 'Partial', 'Skipped', 'NotApplicable')) {
                $activityStates[$activity.Id] = [string]$previous[$priorKey].Status
                $results.Add([pscustomobject]@{ WorkflowId = $workflowId; ActivityId = $activity.Id; Status = 'Skipped'; Recovered = $true })
                continue
            }
            if (($activity.DependencyMode -ceq 'AllSucceeded' -and $blocked.Count -gt 0) -or
                ($activity.DependencyMode -ceq 'AllTerminal' -and $terminalFailed.Count -gt 0 -and -not $activity.Mandatory)) {
                $node = Add-SsasHealthExecutionNode -Context $Context -ParentNodeId $workflowNode -NodeType Activity `
                    -OperationCode 'Activity.Dependency' -Name $activity.Id -Mandatory $activity.Mandatory `
                    -Association ([ordered]@{ Kind = 'Activity'; WorkflowId = $workflowId; ActivityId = $activity.Id; Attempt = 1 })
                Complete-SsasHealthExecutionNode -Context $Context -NodeId $node -Status Skipped -StatusReasonCode DependencyNotSatisfied
                $activityStates[$activity.Id] = 'Skipped'
                continue
            }

            $maxAttempts = [Math]::Min([int]$plan.RetryPolicy.MaxAttempts, [int]$activity.MaxAttempts)
            $attemptNumber = 0
            $completed = $false
            while (-not $completed -and $attemptNumber -lt $maxAttempts) {
                $attemptNumber++
                $association = [ordered]@{
                    Kind = 'Activity'; WorkflowId = $workflowId; ActivityId = $activity.Id; Attempt = $attemptNumber
                    Idempotency = $metadata.Idempotency
                }
                $activityNode = Add-SsasHealthExecutionNode -Context $Context -ParentNodeId $workflowNode `
                    -NodeType Activity -OperationCode 'Activity.Execute' -Name $activity.Id -Mandatory $activity.Mandatory `
                    -Association $association
                $activityScope = [pscustomobject]@{
                    PSTypeName = 'SsasHealth.ExecutionOperation'; Context = $Context; NodeId = $activityNode
                    Owned = $false; Ancestors = @(); Annotations = @{}; Completed = $false
                    SelfFor = if ($Request.JobType -ceq 'Estate') { $script:SsasHealthWorkflowHandlers[[string]$activity.Uses] } else { $null }
                }
                $source = [System.Threading.CancellationTokenSource]::new()
                $definition = [pscustomobject]@{ Token = $source.Token }
                $stopwatch = [Diagnostics.Stopwatch]::StartNew()
                try {
                    $timeout = if ($activity.TimeoutSeconds) { [int]$activity.TimeoutSeconds } elseif ($metadata.Timeout) { [int]$metadata.Timeout } else { [int]$plan.TimeoutPolicy.DefaultSeconds }
                    $source.CancelAfter([TimeSpan]::FromSeconds($timeout))
                    $arguments = Get-SsasHealthWorkflowActivityArgument -Request $Request -Activity $activity -ActivityDefinition $definition -Scope $activityScope -Resume:$Resume
                    $result = Invoke-SsasHealthRegisteredActivity `
                        -HandlerName $script:SsasHealthWorkflowHandlers[[string]$activity.Uses] -Arguments $arguments
                    Assert-SsasHealthWorkflowCancellation -JobDirectory $JobDirectory -CancellationSource $source
                    if ($null -ne $result -and $result.Status -cnotin @('Succeeded', 'Partial')) {
                        throw [InvalidOperationException]::new("Activity '$($activity.Id)' returned unsupported status '$($result.Status)'.")
                    }
                    $status = if ($result.Status -ceq 'Partial') { 'Partial' } else { 'Succeeded' }
                    Complete-SsasHealthExecutionOperation -Operation $activityScope -Status $status
                    $activityStates[$activity.Id] = $status
                    $results.Add([pscustomobject]@{
                        WorkflowId = $workflowId; ActivityId = $activity.Id; Status = $status; Attempt = $attemptNumber
                        Result = $result; DurationMs = [long]$stopwatch.ElapsedMilliseconds
                    })
                    $completed = $true
                }
                catch {
                    $failure = $_
                    $classification = if ($source.IsCancellationRequested -and -not (Test-Path -LiteralPath (Join-Path $JobDirectory 'cancel.request'))) { 'Transient' }
                        else { Get-SsasHealthWorkflowFailureClass -ErrorRecord $failure }
                    $retryable = $classification -ceq 'Transient' -and
                        $metadata.RetryClassification -cin @('TransientOnly', 'IdempotentTransient') -and
                        ($metadata.Idempotency -cne 'NonIdempotent') -and $attemptNumber -lt $maxAttempts
                    if ($retryable) {
                        Complete-SsasHealthExecutionOperation -Operation $activityScope -Status Failed `
                            -StatusReasonCode RetryScheduled
                        Write-SsasHealthWorkflowEvent -Context $Context -EventType ActivityRetry -NodeId $activityNode -Data ([ordered]@{
                            ActivityId = $activity.Id; FailedAttempt = $attemptNumber; NextAttempt = $attemptNumber + 1
                            Classification = $classification; ExceptionType = $failure.Exception.GetType().FullName
                        }) | Out-Null
                        if ($plan.RetryPolicy.BackoffSeconds -gt 0) {
                            Start-Sleep -Seconds ([int]$plan.RetryPolicy.BackoffSeconds)
                        }
                        continue
                    }
                    Write-SsasHealthExecutionFailure -Operation $activityScope -ErrorRecord $failure
                    $activityStates[$activity.Id] = 'Failed'
                    if ($failure.Exception -is [OperationCanceledException]) {
                        throw
                    }
                    if ($plan.FailurePolicy.Mode -ceq 'Stop' -and $activity.Mandatory) { throw }
                    Write-SsasHealthWorkflowEvent -Context $Context -EventType ActivityWarning -NodeId $activityNode -Data ([ordered]@{
                        ActivityId = $activity.Id; Classification = $classification; MessageCode = 'ActivityFailedContinued'
                    }) | Out-Null
                    $completed = $true
                }
                finally { $source.Dispose() }
            }
        }
        $failedMandatory = @($plan.Activities | Where-Object { $_.Mandatory -and $activityStates[$_.Id] -cnotin @('Succeeded', 'Partial', 'Skipped', 'NotApplicable') })
        $workflowStatus = if ($failedMandatory.Count -gt 0 -or @($activityStates.Values | Where-Object { $_ -eq 'Failed' }).Count -gt 0) { 'Failed' }
            elseif (@($activityStates.Values | Where-Object { $_ -eq 'Partial' }).Count -gt 0) { 'Partial' } else { 'Succeeded' }
        Complete-SsasHealthExecutionOperation -Operation ([pscustomobject]@{
            PSTypeName = 'SsasHealth.ExecutionOperation'; Context = $Context; NodeId = $workflowNode
            Owned = $false; Ancestors = @(); Annotations = @{}; Completed = $false; SelfFor = $null
        }) -Status $workflowStatus
        Write-SsasHealthWorkflowEvent -Context $Context -EventType WorkflowEnded -NodeId $workflowNode -Data ([ordered]@{
            WorkflowId = $workflowId; Status = $workflowStatus
        }) | Out-Null
    }
    if ($multiple) {
        Complete-SsasHealthExecutionOperation -Operation ([pscustomobject]@{
            PSTypeName = 'SsasHealth.ExecutionOperation'; Context = $Context; NodeId = $coordinatorId
            Owned = $false; Ancestors = @(); Annotations = @{}; Completed = $false; SelfFor = $null
        })
    }
    $results.ToArray()
}
