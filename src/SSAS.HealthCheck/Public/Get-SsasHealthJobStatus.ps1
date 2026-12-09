function Get-SsasHealthJobStatus {
    <#
    .SYNOPSIS
    Returns the durable status and identity fields for one job.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $OperationalOutputRoot,
        [Parameter(Mandatory, ValueFromPipelineByPropertyName)]
        [ValidatePattern('^SSASHC-[0-9]{8}-[0-9]{4,}$')] [string] $JobId
    )

    process {
        $job = Get-SsasHealthJob -OperationalOutputRoot $OperationalOutputRoot -JobId $JobId
        $job | Select-Object JobId, JobGuid, JobName, JobType, JobDefinitionVersion, JobStatus, State,
            CreatedAtUtc, StartedAtUtc, CompletedAtUtc, RequestedBy, ExecutionContext,
            ConfigurationReference, WorkflowReferences, CorrelationId, ParentJobId, WorkflowId
    }
}
