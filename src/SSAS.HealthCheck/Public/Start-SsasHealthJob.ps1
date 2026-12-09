function Start-SsasHealthJob {
    <#
    .SYNOPSIS
    Executes one queued job and records a new attempt.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string] $OperationalOutputRoot,
        [Parameter(Mandatory, ValueFromPipelineByPropertyName)]
        [ValidatePattern('^SSASHC-[0-9]{8}-[0-9]{4,}$')] [string] $JobId
    )

    process {
        if (-not $PSCmdlet.ShouldProcess($JobId, 'Start job')) { return }
        Invoke-SsasHealthJobDefinition -OperationalOutputRoot $OperationalOutputRoot -JobId $JobId
    }
}
