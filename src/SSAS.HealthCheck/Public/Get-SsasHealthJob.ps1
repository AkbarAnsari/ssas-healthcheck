function Get-SsasHealthJob {
    <#
    .SYNOPSIS
    Reads a job and its workflow history, or lists jobs in an operational root.
    .DESCRIPTION
    Reads the authoritative journals, not job snapshots. List uses an index that
    can be rebuilt from those journals. Treat output as operational data.
    .EXAMPLE
    Get-SsasHealthJob -OperationalOutputRoot D:\ssas-operations -JobId SSASHC-20261207-0001
    .EXAMPLE
    Get-SsasHealthJob -OperationalOutputRoot D:\ssas-operations -List -Rebuild
    #>
    [CmdletBinding(DefaultParameterSetName = 'ById', SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string] $OperationalOutputRoot,
        [Parameter(Mandatory, ParameterSetName = 'ById')]
        [ValidateScript({ $_ -cmatch '\ASSASHC-[0-9]{8}-[0-9]{4,}\z' })]
        [string] $JobId,
        [Parameter(Mandatory, ParameterSetName = 'List')]
        [switch] $List,
        [Parameter(ParameterSetName = 'List')]
        [switch] $Rebuild,
        [ValidateSet('Created', 'Validating', 'Queued', 'Running', 'Pausing', 'Paused', 'Cancelling', 'Completed', 'CompletedWithWarnings', 'Failed', 'Cancelled', 'Interrupted', 'Initializing', 'CancelRequested')]
        [string] $State
    )

    if ($PSCmdlet.ParameterSetName -eq 'ById') {
        $job = Read-SsasHealthJob -OperationalOutputRoot $OperationalOutputRoot -JobId $JobId -IncludeWorkflow
        if (-not $State -or $job.State -eq $State) { $job }
        return
    }
    if (-not $List) { throw [System.ArgumentException]::new('Specify -List to list jobs.') }
    if ($Rebuild -and -not $PSCmdlet.ShouldProcess($OperationalOutputRoot, 'Rebuild the job index')) { return }
    Read-SsasHealthJobIndex -OperationalOutputRoot $OperationalOutputRoot -Rebuild:$Rebuild |
        Where-Object { -not $State -or $_.State -eq $State }
}
