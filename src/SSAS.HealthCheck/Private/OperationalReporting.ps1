function ConvertTo-SsasHealthJobNodeVisibility {
    [CmdletBinding()]
    param([Parameter(Mandatory)] [object] $Node)

    [ordered]@{
        NodeId = $Node.NodeId; NodeType = $Node.NodeType; OperationCode = $Node.OperationCode
        ActivityName = $Node.ActivityName; Status = $Node.Status
        StartedAtUtc = $Node.StartedAtUtc; EndedAtUtc = $Node.EndedAtUtc; DurationMs = $Node.DurationMs
        Progress = $Node.Progress; Failure = $Node.Failure; StatusReasonCode = $Node.StatusReasonCode
        Association = $Node.Association
        Children = @($Node.Children | ForEach-Object { ConvertTo-SsasHealthJobNodeVisibility -Node $_ })
    }
}

function ConvertTo-SsasHealthJobVisibility {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [object] $History,
        [Parameter(Mandatory)] [object] $Job
    )

    $nodes = @($History.Attempts | Where-Object Root | ForEach-Object Root | ForEach-Object { ConvertTo-SsasHealthJobNodeVisibility -Node $_ })
    $events = @($History.Events)
    [ordered]@{
        ReportSchemaVersion = '1.0.0'; GeneratedAtUtc = [DateTime]::UtcNow.ToString('o')
        JobId = $Job.JobId; CorrelationId = $Job.CorrelationId; JobStatus = $Job.JobStatus
        AssessmentOutcome = $null; JobName = $Job.JobName; JobType = $Job.JobType
        Workflows = $nodes
        RetryHistory = @($events | Where-Object EventType -eq 'ActivityRetry')
        Failures = @($events | Where-Object { $_.EventType -eq 'NodeEnded' -and $_.Data.Status -eq 'Failed' })
        Warnings = @($events | Where-Object EventType -eq 'ActivityWarning')
        Recovery = @($Job.Recovery + @($events | Where-Object EventType -in @('AttemptInterrupted', 'JournalTailDiscarded', 'SnapshotRebuilt')))
    }
}
