function Resume-SsasHealthJob {
    <#
    .SYNOPSIS
    Resumes an interrupted, paused, or failed job as a new attempt.
    .DESCRIPTION
    Successful or terminally cancelled jobs are not rerun. Estate workflows pass
    resume through to the existing artifact-verifying estate runner.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string] $OperationalOutputRoot,
        [Parameter(Mandatory, ValueFromPipelineByPropertyName)]
        [ValidatePattern('^SSASHC-[0-9]{8}-[0-9]{4,}$')] [string] $JobId
    )

    process {
        if (-not $PSCmdlet.ShouldProcess($JobId, 'Resume job')) { return }
        Invoke-SsasHealthJobDefinition -OperationalOutputRoot $OperationalOutputRoot -JobId $JobId -Resume
    }
}
