function Get-SsasHealthJobHistory {
    <#
    .SYNOPSIS
    Returns immutable journal events and durable attempts for one job.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $OperationalOutputRoot,
        [Parameter(Mandatory, ValueFromPipelineByPropertyName)]
        [ValidatePattern('^SSASHC-[0-9]{8}-[0-9]{4,}$')] [string] $JobId
    )

    process {
        $job = Get-SsasHealthJob -OperationalOutputRoot $OperationalOutputRoot -JobId $JobId
        $directory = Join-Path $OperationalOutputRoot "jobs/$JobId/$($job.WorkflowId)"
        $journal = Read-SsasHealthExecutionJournal -Path (Join-Path $directory 'execution-events.jsonl') -WorkflowId $job.WorkflowId
        if ($null -ne $journal.TailBytes) { throw [IO.InvalidDataException]::new('Job history has an incomplete final journal record.') }
        [pscustomobject]@{
            JobId = $job.JobId; CorrelationId = $job.CorrelationId
            Attempts = @($job.Workflows[0].Attempts)
            Events = @($journal.Records | ForEach-Object {
                [pscustomobject]@{
                    Sequence = $_.Sequence; EventId = "$JobId-E$($_.Sequence)"; TimestampUtc = $_.TimestampUtc
                    EventType = $_.EventType; AttemptId = $_.AttemptId; NodeId = $_.NodeId
                    JobStatus = if ($_.EventType -eq 'JobStateChanged') { $_.Data.State } else { $null }
                    Data = $_.Data
                }
            })
        }
    }
}
