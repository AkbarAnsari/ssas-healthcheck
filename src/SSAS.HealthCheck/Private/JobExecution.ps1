function Read-SsasHealthJobRequest {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $OperationalOutputRoot,
        [Parameter(Mandatory)] [string] $JobId
    )

    $job = Read-SsasHealthJob -OperationalOutputRoot $OperationalOutputRoot -JobId $JobId
    $path = Join-Path (Join-Path $OperationalOutputRoot "jobs/$JobId") 'request.json'
    Assert-SsasHealthJobPath -Path $path
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
        throw [IO.FileNotFoundException]::new("Job '$JobId' has no configuration request.")
    }
    $schema = Join-Path $PSScriptRoot '../../../schemas/raw/job-request.schema.json'
    if (-not (Test-Json -LiteralPath $path -SchemaFile $schema -ErrorAction Stop)) {
        throw [IO.InvalidDataException]::new("Job '$JobId' request is invalid.")
    }
    $request = Read-SsasHealthJson -Path $path
    if ([string]$request.JobId -cne $job.JobId) {
        throw [IO.InvalidDataException]::new('Job request identity does not match the journal.')
    }
    $request
}

function Invoke-SsasHealthJobDefinition {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $OperationalOutputRoot,
        [Parameter(Mandatory)] [string] $JobId,
        [switch] $Resume
    )

    $job = Read-SsasHealthJob -OperationalOutputRoot $OperationalOutputRoot -JobId $JobId
    $allowed = if ($Resume) { @('Interrupted', 'Paused', 'Failed') } else { @('Queued') }
    if ($job.JobStatus -cnotin $allowed) {
        throw [InvalidOperationException]::new("Job '$JobId' cannot $($Resume ? 'resume' : 'start') from '$($job.JobStatus)'.")
    }
    $request = Read-SsasHealthJobRequest -OperationalOutputRoot $OperationalOutputRoot -JobId $JobId
    $jobDirectory = Join-Path $OperationalOutputRoot "jobs/$JobId"
    $cancelPath = Join-Path $jobDirectory 'cancel.request'
    if (Test-Path -LiteralPath $cancelPath) {
        throw [OperationCanceledException]::new("Job '$JobId' has a cancellation request.")
    }
    $planRoot = Join-Path $PSScriptRoot '../../..'
    $workflowNames = if ($request.WorkflowNames) { @($request.WorkflowNames) } else { @($request.WorkflowName) }
    $plans = @(foreach ($workflowName in $workflowNames) {
        Read-SsasHealthWorkflowPlan -Path (Join-Path $planRoot "workflows/$workflowName.workflow.json") `
            -CatalogPath (Join-Path $planRoot 'activities/catalog.json')
    })
    $plans = @(Resolve-SsasHealthWorkflowSet -Plans $plans)
    $context = Open-SsasHealthExecutionContext -OperationalOutputRoot $jobDirectory -WorkflowId $job.WorkflowId `
        -WorkflowType $request.JobType -RunId $request.RunId -EvidenceRoot @($request.PackageRoot) -Resume:$Resume
    try {
        $attempt = Get-SsasHealthExecutionCurrentAttempt -Context $context
        if ($null -eq $context.State.Job) { throw [IO.InvalidDataException]::new('Job identity was not replayed.') }
        Write-SsasHealthJobTransition -Context $context -State Running -Recovery:$Resume
        try {
            $workflowResults = @(Invoke-SsasHealthWorkflowPlanEngine -Context $context -Request $request -Plans $plans `
                    -JobDirectory $jobDirectory -Resume:$Resume)
            $result = @($workflowResults | Where-Object { $null -ne $_.Result })[-1]
            if ($workflowNames.Count -gt 1 -or $workflowResults.Count -gt 1) {
                $result = [pscustomobject]@{
                    Status = if (@($workflowResults | Where-Object Status -eq 'Failed').Count -gt 0) { 'Failed' }
                        elseif (@($workflowResults | Where-Object Status -eq 'Partial').Count -gt 0) { 'Partial' } else { 'Succeeded' }
                    Workflows = $workflowResults
                }
            }
            else { $result = $result.Result }
            if (Test-Path -LiteralPath $cancelPath) {
                throw [OperationCanceledException]::new("Job '$JobId' was cancelled.")
            }
        }
        catch {
            $failure = $_
            if ($context.State.Job.JobStatus -eq 'Running') {
                $state = if ($failure.Exception -is [OperationCanceledException]) {
                    Write-SsasHealthJobTransition -Context $context -State Cancelling
                    'Cancelled'
                } else { 'Failed' }
                Write-SsasHealthJobTransition -Context $context -State $state
            }
            throw
        }
        $status = if ($result.Status -ceq 'Succeeded') { 'Succeeded' } elseif ($result.Status -ceq 'Partial') { 'Partial' }
            else { throw [InvalidOperationException]::new("Unsupported workflow status '$($result.Status)'.") }
        Write-SsasHealthJobTransition -Context $context -State $(if ($status -ceq 'Succeeded') { 'Completed' } else { 'CompletedWithWarnings' })
        [pscustomobject]@{
            JobId = $job.JobId; JobGuid = $job.JobGuid; JobStatus = $context.State.Job.JobStatus
            State = $context.State.Job.State; AttemptId = $attempt.AttemptId; Result = $result
        }
    }
    finally { Close-SsasHealthExecutionContext -Context $context }
}

function Write-SsasHealthJobRequest {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $Path,
        [Parameter(Mandatory)] [System.Collections.IDictionary] $Request
    )

    $temporary = "$Path.$([guid]::NewGuid().ToString('N')).tmp"
    try {
        Write-SsasHealthJson -InputObject $Request -Path $temporary
        $schema = Join-Path $PSScriptRoot '../../../schemas/raw/job-request.schema.json'
        if (-not (Test-Json -LiteralPath $temporary -SchemaFile $schema -ErrorAction Stop)) {
            throw [IO.InvalidDataException]::new('Job request does not match its schema.')
        }

        [IO.File]::Move($temporary, $Path, $true)
    }
    finally {
        if (Test-Path -LiteralPath $temporary) { Remove-Item -LiteralPath $temporary -Force -ErrorAction Stop }
    }
}

function Assert-SsasHealthJobSafeData {
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string] $Text, [Parameter(Mandatory)] [string] $Field)

    if ($Text -cmatch '(?i)(password|secret|token|authorization|api[-_]?key)\s*[=:]') {
        throw [ArgumentException]::new("$Field cannot contain credential or secret material.")
    }
}
