function Get-SsasHealthSqlServerXEventEvidence {
    <#
    .SYNOPSIS
    Collects bounded, metadata-only SQL Server Extended Events evidence.

    .DESCRIPTION
    Requires explicit approval and ShouldProcess confirmation. Creates a
    uniquely named temporary ring-buffer session for long sqlos.wait_info
    events, writes only wait metadata, and stops and drops only the session
    created by this invocation.

    .OUTPUTS
    PSCustomObject describing the metadata-only capture result.

    .NOTES
    Creates temporary instrumentation on an explicit Database Engine target.
    Separate approval/privileges are required; cleanup failures prevent output.

    .EXAMPLE
    Get-SsasHealthSqlServerXEventEvidence -SqlServerInstance synthetic.example.invalid -ServerId SYN-01 -InstanceId instance-0001 -RunId pilot-001 -OutputRoot .\EvidencePack -ApproveXEventCapture -WhatIf

    .PARAMETER ApproveXEventCapture
    Explicitly approves temporary SQL Server XEvents capture.

    .PARAMETER DurationSeconds
    Capture duration from 1 through 300 seconds.

    .PARAMETER CancellationToken
    Optional token observed during the capture wait.

    .PARAMETER OperationalOutputRoot
    Optional access-controlled directory outside the evidence package that receives execution tracking.

    .PARAMETER TrackingScope
    Execution scope supplied by a parent operation; omit when invoking the command directly.
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string] $SqlServerInstance,
        [Parameter(Mandatory)]
        [ValidatePattern('^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$')]
        [string] $ServerId,
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string] $InstanceId,
        [Parameter(Mandatory)]
        [ValidatePattern('^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$')]
        [string] $RunId,
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string] $OutputRoot,
        [System.Management.Automation.PSCredential] $Credential,
        [switch] $ApproveXEventCapture,
        [ValidateRange(1, 300)]
        [int] $DurationSeconds = 30,
        [System.Threading.CancellationToken] $CancellationToken = [System.Threading.CancellationToken]::None,
        [string] $OperationalOutputRoot,
        [object] $TrackingScope
    )

    $tracked = Invoke-SsasHealthTrackedCommand -Command $MyInvocation.MyCommand -BoundParameters $PSBoundParameters -Specification @{
        OperationCode = 'Collect.SqlXEvents'
        Name = 'SQL Server XEvents capture'
        Placement = 'ServerCollection'
        Mandatory = $false
        ServerIdParameter = 'ServerId'
        InstanceIdParameter = 'InstanceId'
        RunIdParameter = 'RunId'
        EvidenceRootParameter = 'OutputRoot'
        TargetParameters = @{ SqlInstance = 'SqlServerInstance' }
    }
    if ($tracked.Handled) { return $tracked.Output }
    $operation = Get-SsasHealthExecutionSelf -Scope $TrackingScope -Command $MyInvocation.MyCommand

    $InstanceId = ConvertTo-SsasHealthOpaqueInstanceId -InstanceId $InstanceId
    if ([string]$SqlServerInstance -match '[\r\n]') {
        throw [System.ArgumentException]::new('SqlServerInstance cannot contain line breaks.')
    }
    $paths = Get-SsasHealthXEventCapturePath `
        -OutputRoot $OutputRoot `
        -RunId $RunId `
        -ServerId $ServerId `
        -InstanceId $InstanceId `
        -Engine SqlServer
    if (-not $ApproveXEventCapture -and -not $WhatIfPreference) {
        throw [System.InvalidOperationException]::new('Pass -ApproveXEventCapture to authorize temporary SQL Server XEvents capture.')
    }
    if (-not $PSCmdlet.ShouldProcess($SqlServerInstance, "Capture bounded metadata-only SQL Server XEvents for $ServerId")) {
        return [pscustomobject]@{
            Status = 'NotCollected'
            RunId = $RunId
            ServerId = $ServerId
            InstanceId = $InstanceId
            OutputPath = $paths.OutputPath
            EventCount = 0
        }
    }

    if ($CancellationToken.IsCancellationRequested) {
        throw [System.OperationCanceledException]::new('SQL Server XEvents capture was cancelled before session creation.')
    }
    if (-not (Get-Command -Name Invoke-Sqlcmd -ErrorAction SilentlyContinue)) {
        throw [System.InvalidOperationException]::new('Invoke-Sqlcmd is unavailable. Install an approved Microsoft SqlServer module version before collection.')
    }

    $captureId = [guid]::NewGuid().ToString('N')
    $sessionName = 'SsasHealth_XE_' + $captureId.ToUpperInvariant()
    $invokeParameters = @{
        ServerInstance = $SqlServerInstance
        Database = 'master'
        QueryTimeout = 30
        ErrorAction = 'Stop'
    }
    if ($PSBoundParameters.ContainsKey('Credential')) {
        $invokeParameters.Credential = $Credential
    }

    $createSessionQuery = @"
IF EXISTS (SELECT 1 FROM sys.server_event_sessions WHERE name = N'$sessionName')
    THROW 51000, 'Generated XEvents session name already exists.', 1;
CREATE EVENT SESSION [$sessionName] ON SERVER
ADD EVENT sqlos.wait_info
(
    WHERE ([duration] >= 1000)
)
ADD TARGET package0.ring_buffer
(
    SET max_memory = (1024)
)
WITH
(
    MAX_MEMORY = 1024 KB,
    EVENT_RETENTION_MODE = ALLOW_SINGLE_EVENT_LOSS,
    MAX_DISPATCH_LATENCY = 1 SECONDS,
    MEMORY_PARTITION_MODE = NONE,
    TRACK_CAUSALITY = OFF,
    STARTUP_STATE = OFF
);
"@
    $startSessionQuery = "ALTER EVENT SESSION [$sessionName] ON SERVER STATE = START;"
    $readTargetQuery = @"
SELECT CAST(targets.target_data AS nvarchar(max)) AS TargetData
FROM sys.dm_xe_session_targets AS targets
INNER JOIN sys.dm_xe_sessions AS sessions
    ON sessions.address = targets.event_session_address
WHERE sessions.name = N'$sessionName'
    AND targets.target_name = N'ring_buffer';
"@
    $stopSessionQuery = @"
IF EXISTS (SELECT 1 FROM sys.dm_xe_sessions WHERE name = N'$sessionName')
    ALTER EVENT SESSION [$sessionName] ON SERVER STATE = STOP;
"@
    $dropSessionQuery = @"
IF EXISTS (SELECT 1 FROM sys.server_event_sessions WHERE name = N'$sessionName')
    DROP EVENT SESSION [$sessionName] ON SERVER;
"@

    $created = $false
    $started = $false
    $operationError = $null
    $stopError = $null
    $dropError = $null
    $startedAtUtc = $null
    $endedAtUtc = $null
    $parsedCapture = $null
    $activeStep = Enter-SsasHealthExecutionOperation -TrackingScope $operation -OperationCode 'Collect.SqlXEvents.CreateSession' -Name 'Create and start owned session'
    try {
        $null = Invoke-Sqlcmd @invokeParameters -Query $createSessionQuery
        $created = $true
        $null = Invoke-Sqlcmd @invokeParameters -Query $startSessionQuery
        $started = $true
        Complete-SsasHealthExecutionOperation -Operation $activeStep -Status Succeeded
        $activeStep = Enter-SsasHealthExecutionOperation -TrackingScope $operation -OperationCode 'Collect.SqlXEvents.Capture' -Name 'Capture events'
        $startedAtUtc = [DateTime]::UtcNow.ToString('o')
        Write-SsasHealthExecutionProgress -Operation $activeStep -Completed 0 -Total $DurationSeconds -Unit Seconds -Force
        Wait-SsasHealthXEventCaptureDuration -DurationSeconds $DurationSeconds -CancellationToken $CancellationToken
        Write-SsasHealthExecutionProgress -Operation $activeStep -Completed $DurationSeconds -Total $DurationSeconds -Unit Seconds -Force
        Complete-SsasHealthExecutionOperation -Operation $activeStep -Status Succeeded
        $activeStep = Enter-SsasHealthExecutionOperation -TrackingScope $operation -OperationCode 'Collect.SqlXEvents.ReadTarget' -Name 'Read and parse ring buffer'

        $targetRows = @(Invoke-Sqlcmd @invokeParameters -Query $readTargetQuery)
        if ($targetRows.Count -ne 1 -or
            $null -eq $targetRows[0].TargetData -or
            $targetRows[0].TargetData -is [System.DBNull]) {
            throw [System.IO.InvalidDataException]::new('SQL Server XEvents ring-buffer target was missing or ambiguous.')
        }
        $parsedCapture = ConvertFrom-SsasHealthSqlXEventTarget -TargetData ([string]$targetRows[0].TargetData)
        Complete-SsasHealthExecutionOperation -Operation $activeStep -Status Succeeded
        $activeStep = $null
    }
    catch {
        $operationError = $_
        Write-SsasHealthExecutionFailure -Operation $activeStep -ErrorRecord $_
    }
    finally {
        if ($created) {
            $cleanupStep = Enter-SsasHealthExecutionOperation -TrackingScope $operation -OperationCode 'Collect.SqlXEvents.Cleanup' -Name 'Stop and drop owned session'
            if ($started) {
                try {
                    $null = Invoke-Sqlcmd @invokeParameters -Query $stopSessionQuery
                }
                catch {
                    $stopError = $_
                }
            }
            try {
                $null = Invoke-Sqlcmd @invokeParameters -Query $dropSessionQuery
            }
            catch {
                $dropError = $_
            }
            if ($null -eq $dropError) {
                $endedAtUtc = [DateTime]::UtcNow.ToString('o')
            }
            $cleanupFailure = if ($null -ne $dropError) { $dropError } else { $stopError }
            if ($null -ne $cleanupFailure) {
                Write-SsasHealthExecutionFailure -Operation $cleanupStep -ErrorRecord $cleanupFailure
            }
            else {
                Complete-SsasHealthExecutionOperation -Operation $cleanupStep -Status Succeeded
            }
        }
    }

    if ($null -ne $stopError -or $null -ne $dropError) {
        $cleanupTypes = @()
        if ($null -ne $stopError) {
            $cleanupTypes += "stop=$($stopError.Exception.GetType().FullName)"
        }
        if ($null -ne $dropError) {
            $cleanupTypes += "drop=$($dropError.Exception.GetType().FullName)"
        }
        $cleanupSummary = $cleanupTypes -join ', '
        if ($null -ne $operationError) {
            $operationType = $operationError.Exception.GetType().FullName
            throw [System.InvalidOperationException]::new("SQL Server XEvents capture failed ($operationType) and owned session cleanup failed ($cleanupSummary).")
        }
        throw [System.InvalidOperationException]::new("SQL Server XEvents owned session cleanup failed ($cleanupSummary).")
    }
    if ($null -ne $operationError) {
        if ($operationError.Exception -is [System.OperationCanceledException]) {
            throw [System.OperationCanceledException]::new('SQL Server XEvents capture was cancelled; the owned session was stopped and dropped.')
        }
        $operationType = $operationError.Exception.GetType().FullName
        throw [System.InvalidOperationException]::new("SQL Server XEvents capture failed ($operationType); the owned session was stopped and dropped.")
    }

    $isPartial = $parsedCapture.RejectedEventCount -gt 0 -or
        $parsedCapture.Truncated -or
        $parsedCapture.BufferTruncated -eq $true -or
        ($null -ne $parsedCapture.BufferDroppedEventCount -and $parsedCapture.BufferDroppedEventCount -gt 0)
    $evidence = [ordered]@{
        SchemaVersion = '1.0.0'
        RunId = $RunId
        ServerId = $ServerId
        InstanceId = $InstanceId
        CollectionMode = 'Direct'
        Engine = 'SqlServer'
        PayloadPolicy = 'MetadataOnly'
        CaptureId = $captureId
        CollectorName = 'Get-SsasHealthSqlServerXEventEvidence'
        StartedAtUtc = $startedAtUtc
        EndedAtUtc = $endedAtUtc
        RequestedDurationSeconds = $DurationSeconds
        Status = if ($isPartial) { 'Partial' } else { 'Succeeded' }
        EventCount = @($parsedCapture.Events).Count
        RejectedEventCount = $parsedCapture.RejectedEventCount
        Truncated = $parsedCapture.Truncated
        BufferDroppedEventCount = $parsedCapture.BufferDroppedEventCount
        BufferTruncated = $parsedCapture.BufferTruncated
        Events = @($parsedCapture.Events)
    }
    Write-SsasHealthXEventEvidence -Evidence $evidence -OutputPath $paths.OutputPath

    [pscustomobject]@{
        CollectorName = 'Get-SsasHealthSqlServerXEventEvidence'
        CollectorVersion = '0.1.0'
        SchemaVersion = '1.0.0'
        RunId = $RunId
        ServerId = $ServerId
        InstanceId = $InstanceId
        Status = [string]$evidence.Status
        EventCount = [int]$evidence.EventCount
        OutputPath = $paths.OutputPath
    }
}
