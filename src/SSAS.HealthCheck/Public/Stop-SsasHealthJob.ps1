function Stop-SsasHealthJob {
    <#
    .SYNOPSIS
    Requests cooperative cancellation of one queued or running job.
    .DESCRIPTION
    The request is durable and secret-free. A running worker transitions through
    Cancelling at its next safe checkpoint; a queued job is cancelled immediately.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string] $OperationalOutputRoot,
        [Parameter(Mandatory)]
        [ValidatePattern('^SSASHC-[0-9]{8}-[0-9]{4,}$')] [string] $JobId
    )

    $job = Get-SsasHealthJobStatus -OperationalOutputRoot $OperationalOutputRoot -JobId $JobId
    if ($job.JobStatus -notin @('Created', 'Validating', 'Queued', 'Running', 'Pausing', 'Paused', 'Interrupted')) {
        throw [InvalidOperationException]::new("Job '$JobId' cannot stop from '$($job.JobStatus)'.")
    }
    if (-not $PSCmdlet.ShouldProcess($JobId, 'Request job cancellation')) { return }
    $directory = Join-Path $OperationalOutputRoot "jobs/$JobId"
    Assert-SsasHealthJobPath -Path $directory
    $requestPath = Join-Path $directory 'cancel.request'
    $temporary = "$requestPath.$([guid]::NewGuid().ToString('N')).tmp"
    try {
        Write-SsasHealthJson -InputObject ([ordered]@{
            SchemaVersion = '1.0.0'; JobId = $JobId; RequestedAtUtc = [DateTime]::UtcNow.ToString('o')
            RequestedBy = "$env:USERDOMAIN\$env:USERNAME"
        }) -Path $temporary
        [IO.File]::Move($temporary, $requestPath, $true)
    }
    finally {
        if (Test-Path -LiteralPath $temporary) { Remove-Item -LiteralPath $temporary -Force }
    }

    if ($job.JobStatus -ne 'Running') {
        $context = Open-SsasHealthExecutionContext -OperationalOutputRoot $directory -WorkflowId $job.WorkflowId `
            -WorkflowType $job.JobType -Resume
        try {
            $current = (Read-SsasHealthJob -OperationalOutputRoot $OperationalOutputRoot -JobId $JobId).JobStatus
            if ($current -cin @('Created', 'Validating', 'Queued')) {
                Write-SsasHealthJobTransition -Context $context -State Cancelling
            }
            elseif ($current -cin @('Paused', 'Interrupted')) {
                Write-SsasHealthJobTransition -Context $context -State Cancelling
            }
            Write-SsasHealthJobTransition -Context $context -State Cancelled
        }
        finally {
            $attempt = Get-SsasHealthExecutionCurrentAttempt -Context $context
            if ($attempt.Status -eq 'Running') {
                Write-SsasHealthExecutionEvent -Context $context -EventType AttemptEnded -AttemptId $attempt.AttemptId `
                    -NodeId $null -Data @{ Status = 'Skipped' } -Snapshot Always -Durable
            }
            Close-SsasHealthExecutionContext -Context $context
        }
        $job = Read-SsasHealthJob -OperationalOutputRoot $OperationalOutputRoot -JobId $JobId
    }
    else { $job.JobStatus = 'Cancelling'; $job.State = 'Cancelling' }
    $job
}
