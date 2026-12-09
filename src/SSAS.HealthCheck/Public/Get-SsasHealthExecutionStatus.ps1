function Get-SsasHealthExecutionStatus {
    <#
    .SYNOPSIS
    Reads the execution tracking state of one workflow without modifying it.

    .DESCRIPTION
    Rebuilds the state from the append-only journal, which is authoritative, and
    reports whether execution.json is current, stale, missing or invalid. When no
    process owns the workflow any unfinished attempt is shown as Interrupted.
    No end time is invented for an interrupted node. Corruption anywhere except an
    unterminated final journal record throws.

    .OUTPUTS
    PSCustomObject with the Execution document and Journal diagnostics.

    .NOTES
    The default output contains real server names and must stay in the operational
    output root. Use -Shareable for a copy with opaque aliases and no endpoints.

    .PARAMETER OperationalOutputRoot
    The operational output root that holds the workflow directory.

    .PARAMETER WorkflowId
    Workflow directory name, for example estate-assessment-001.

    .PARAMETER Shareable
    Replaces server identifiers, target endpoints and the execution host with opaque aliases.

    .EXAMPLE
    Get-SsasHealthExecutionStatus -OperationalOutputRoot D:\ssas-operations -WorkflowId estate-assessment-001

    .EXAMPLE
    (Get-SsasHealthExecutionStatus -OperationalOutputRoot D:\ssas-operations -WorkflowId estate-assessment-001 -Shareable).Execution | ConvertTo-Json -Depth 100
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string] $OperationalOutputRoot,
        [Parameter(Mandatory)]
        [ValidatePattern('^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$')]
        [string] $WorkflowId,
        [switch] $Shareable
    )

    $paths = Resolve-SsasHealthExecutionStorePath -OperationalOutputRoot $OperationalOutputRoot -WorkflowId $WorkflowId -ReadOnly
    if (-not (Test-Path -LiteralPath $paths.JournalPath -PathType Leaf)) {
        throw [System.IO.FileNotFoundException]::new('No execution journal exists for the requested workflow.')
    }
    $journal = Read-SsasHealthExecutionJournal -Path $paths.JournalPath -WorkflowId $WorkflowId
    $state = Initialize-SsasHealthExecutionState -WorkflowId $WorkflowId
    foreach ($record in $journal.Records) {
        Invoke-SsasHealthExecutionReducer -State $state -Record $record
    }
    $journalSequence = [long]$state.LastSequence

    $ownerActive = $false
    if (Test-Path -LiteralPath $paths.LockPath -PathType Leaf) {
        try {
            $probe = [System.IO.File]::Open($paths.LockPath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
            $probe.Dispose()
        }
        catch [System.IO.IOException] {
            $ownerActive = $true
        }
    }
    $unfinished = @($state.Attempts | Where-Object Status -eq 'Running')
    if (-not $ownerActive) {
        foreach ($attempt in $unfinished) {
            # Presentation only: the journal is left untouched and the node end times stay unknown.
            Invoke-SsasHealthExecutionReducer -State $state -Record ([ordered]@{
                    Sequence = [long]$state.LastSequence + 1
                    TimestampUtc = $attempt.LastEventAtUtc
                    AttemptId = $attempt.AttemptId
                    EventType = 'AttemptInterrupted'
                    NodeId = $null
                    Data = @{}
                })
        }
    }

    $snapshotState = 'Missing'
    if (Test-Path -LiteralPath $paths.SnapshotPath -PathType Leaf) {
        $schemaPath = Join-Path $PSScriptRoot '../../../schemas/raw/execution.schema.json'
        $snapshotState = 'Invalid'
        try {
            if (Test-Json -LiteralPath $paths.SnapshotPath -SchemaFile $schemaPath -ErrorAction Stop) {
                $header = Read-SsasHealthJson -Path $paths.SnapshotPath
                $snapshotState = if ([long]$header.LastEventSequence -eq $journalSequence) { 'Current' } else { 'Stale' }
            }
        }
        catch {
            $snapshotState = 'Invalid'
        }
    }

    $document = ConvertTo-SsasHealthExecutionSnapshot -State $state
    $document.LastEventSequence = $journalSequence
    if ($Shareable) {
        $document = ConvertTo-SsasHealthExecutionShareable -Document $document
    }
    [pscustomobject]@{
        Execution = (ConvertTo-Json -InputObject $document -Depth 100 | ConvertFrom-Json -Depth 100)
        Journal = [pscustomobject]@{
            EventCount = [long]$journal.Records.Count
            LastSequence = $journalSequence
            IncompleteFinalRecord = $null -ne $journal.TailBytes
            SnapshotState = $snapshotState
            OwnerActive = $ownerActive
            UnfinishedAttemptShownAsInterrupted = (-not $ownerActive) -and $unfinished.Count -gt 0
        }
    }
}
