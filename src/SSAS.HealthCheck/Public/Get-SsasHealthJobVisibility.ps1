function Get-SsasHealthJobVisibility {
    <#
    .SYNOPSIS
    Returns an operational job report without conflating technical assessment outcome.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $OperationalOutputRoot,
        [Parameter(Mandatory)] [ValidatePattern('^SSASHC-[0-9]{8}-[0-9]{4,}$')] [string] $JobId
    )

    $job = Get-SsasHealthJob -OperationalOutputRoot $OperationalOutputRoot -JobId $JobId
    $history = Get-SsasHealthJobHistory -OperationalOutputRoot $OperationalOutputRoot -JobId $JobId
    $visibility = ConvertTo-SsasHealthJobVisibility -History $history -Job $job
    $schema = Join-Path $PSScriptRoot '../../../schemas/reports/job-visibility.schema.json'
    if (-not (Test-Json -Json (ConvertTo-Json $visibility -Depth 100) -SchemaFile $schema -ErrorAction Stop)) {
        throw [IO.InvalidDataException]::new('Job visibility report does not match its schema.')
    }
    [pscustomobject]$visibility
}
