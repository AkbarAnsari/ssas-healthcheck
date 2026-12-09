function Get-SsasHealthSSASXEventEvidence {
    <#
    .SYNOPSIS
    Collects bounded, metadata-only SSAS Extended Events evidence.

    .DESCRIPTION
    Requires explicit approval and ShouldProcess confirmation. Creates a
    uniquely named temporary ring-buffer trace, captures only a fixed event
    allowlist, writes event names and UTC timestamps, and deletes only the
    trace created by this invocation.

    .OUTPUTS
    PSCustomObject describing the metadata-only capture result.

    .NOTES
    This is mutating instrumentation, not read-only collection. Separate
    customer/DBA approval is required; owned-trace cleanup failures block output.

    .EXAMPLE
    Get-SsasHealthSSASXEventEvidence -Server synthetic.example.invalid -ServerId SYN-01 -InstanceId instance-0001 -RunId pilot-001 -OutputRoot .\EvidencePack -ApproveXEventCapture -WhatIf

    .PARAMETER ApproveXEventCapture
    Explicitly approves temporary SSAS XEvents capture.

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
        [string] $Server,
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
        OperationCode = 'Collect.SsasXEvents'
        Name = 'SSAS XEvents capture'
        Placement = 'ServerCollection'
        Mandatory = $false
        ServerIdParameter = 'ServerId'
        InstanceIdParameter = 'InstanceId'
        RunIdParameter = 'RunId'
        EvidenceRootParameter = 'OutputRoot'
        TargetParameters = @{ SsasInstance = 'Server' }
    }
    if ($tracked.Handled) { return $tracked.Output }
    $operation = Get-SsasHealthExecutionSelf -Scope $TrackingScope -Command $MyInvocation.MyCommand

    $InstanceId = ConvertTo-SsasHealthOpaqueInstanceId -InstanceId $InstanceId
    $paths = Get-SsasHealthXEventCapturePath `
        -OutputRoot $OutputRoot `
        -RunId $RunId `
        -ServerId $ServerId `
        -InstanceId $InstanceId `
        -Engine SSAS
    if (-not $ApproveXEventCapture -and -not $WhatIfPreference) {
        throw [System.InvalidOperationException]::new('Pass -ApproveXEventCapture to authorize temporary SSAS XEvents capture.')
    }
    if (-not $PSCmdlet.ShouldProcess($Server, "Capture bounded metadata-only SSAS XEvents for $ServerId")) {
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
        throw [System.OperationCanceledException]::new('SSAS XEvents capture was cancelled before session creation.')
    }
    if (-not (Get-Command -Name Invoke-ASCmd -ErrorAction SilentlyContinue)) {
        throw [System.InvalidOperationException]::new('Invoke-ASCmd is unavailable. Install an approved Microsoft SqlServer module version before collection.')
    }

    $captureId = [guid]::NewGuid().ToString('N')
    $sessionName = 'SsasHealth_XE_' + $captureId.ToUpperInvariant()
    $invokeParameters = @{
        Server = $Server
        QueryTimeout = 30
        ErrorAction = 'Stop'
    }
    if ($PSBoundParameters.ContainsKey('Credential')) {
        $invokeParameters.Credential = $Credential
    }

    $createXmla = @"
<Execute xmlns="urn:schemas-microsoft-com:xml-analysis">
  <Command>
    <Batch xmlns="http://schemas.microsoft.com/analysisservices/2003/engine">
      <Create AllowOverwrite="false">
        <ObjectDefinition>
          <Trace>
            <ID>$sessionName</ID>
            <Name>$sessionName</Name>
            <ddl300_300:XEvent xmlns:ddl300_300="http://schemas.microsoft.com/analysisservices/2011/engine/300/300">
              <event_session name="$sessionName">
                <event package="AS" name="AuditServerStartsAndStops" />
                <target package="PACKAGE0" name="ring_buffer">
                  <parameter name="max_memory" value="1024" />
                </target>
              </event_session>
            </ddl300_300:XEvent>
          </Trace>
        </ObjectDefinition>
      </Create>
    </Batch>
  </Command>
</Execute>
"@
    $deleteXmla = @"
<Execute xmlns="urn:schemas-microsoft-com:xml-analysis">
  <Command>
    <Batch xmlns="http://schemas.microsoft.com/analysisservices/2003/engine">
      <Delete>
        <Object>
          <TraceID>$sessionName</TraceID>
        </Object>
      </Delete>
    </Batch>
  </Command>
</Execute>
"@

    $created = $false
    $operationError = $null
    $cleanupError = $null
    $startedAtUtc = $null
    $endedAtUtc = $null
    $parsedCapture = $null
    $activeStep = Enter-SsasHealthExecutionOperation -TrackingScope $operation -OperationCode 'Collect.SsasXEvents.CreateTrace' -Name 'Create owned trace'
    try {
        $null = Invoke-ASCmd @invokeParameters -Query $createXmla
        $created = $true
        Complete-SsasHealthExecutionOperation -Operation $activeStep -Status Succeeded
        $activeStep = Enter-SsasHealthExecutionOperation -TrackingScope $operation -OperationCode 'Collect.SsasXEvents.Capture' -Name 'Capture events'
        $startedAtUtc = [DateTime]::UtcNow.ToString('o')
        Write-SsasHealthExecutionProgress -Operation $activeStep -Completed 0 -Total $DurationSeconds -Unit Seconds -Force
        Wait-SsasHealthXEventCaptureDuration -DurationSeconds $DurationSeconds -CancellationToken $CancellationToken
        Write-SsasHealthExecutionProgress -Operation $activeStep -Completed $DurationSeconds -Total $DurationSeconds -Unit Seconds -Force
        Complete-SsasHealthExecutionOperation -Operation $activeStep -Status Succeeded
        $activeStep = Enter-SsasHealthExecutionOperation -TrackingScope $operation -OperationCode 'Collect.SsasXEvents.ReadBuffer' -Name 'Read and parse ring buffer'

        $ringBufferQuery = "SELECT SESSION_NAME, EVENT_NAME, EVENT_CREATION_TIME FROM `$SYSTEM.DISCOVER_RING_BUFFERS WHERE SESSION_NAME = '$sessionName'"
        $response = Invoke-ASCmd @invokeParameters -Query $ringBufferQuery
        if ($response -isnot [string]) {
            $response = @($response) -join [Environment]::NewLine
        }
        $parsedCapture = ConvertFrom-SsasHealthSSASXEventRow -Xml ([string]$response) -SessionName $sessionName
        Complete-SsasHealthExecutionOperation -Operation $activeStep -Status Succeeded
        $activeStep = $null
    }
    catch {
        $operationError = $_
        Write-SsasHealthExecutionFailure -Operation $activeStep -ErrorRecord $_
    }
    finally {
        if ($created) {
            $cleanupStep = Enter-SsasHealthExecutionOperation -TrackingScope $operation -OperationCode 'Collect.SsasXEvents.DeleteTrace' -Name 'Delete owned trace'
            try {
                $null = Invoke-ASCmd @invokeParameters -Query $deleteXmla
                $endedAtUtc = [DateTime]::UtcNow.ToString('o')
                Complete-SsasHealthExecutionOperation -Operation $cleanupStep -Status Succeeded
            }
            catch {
                $cleanupError = $_
                Write-SsasHealthExecutionFailure -Operation $cleanupStep -ErrorRecord $_
            }
        }
    }

    if ($null -ne $cleanupError) {
        $cleanupType = $cleanupError.Exception.GetType().FullName
        if ($null -ne $operationError) {
            $operationType = $operationError.Exception.GetType().FullName
            throw [System.InvalidOperationException]::new("SSAS XEvents capture failed ($operationType) and owned trace cleanup failed ($cleanupType).")
        }
        throw [System.InvalidOperationException]::new("SSAS XEvents owned trace cleanup failed ($cleanupType).")
    }
    if ($null -ne $operationError) {
        if ($operationError.Exception -is [System.OperationCanceledException]) {
            throw [System.OperationCanceledException]::new('SSAS XEvents capture was cancelled; the owned trace was deleted.')
        }
        $operationType = $operationError.Exception.GetType().FullName
        throw [System.InvalidOperationException]::new("SSAS XEvents capture failed ($operationType); the owned trace was deleted.")
    }

    $evidence = [ordered]@{
        SchemaVersion = '1.0.0'
        RunId = $RunId
        ServerId = $ServerId
        InstanceId = $InstanceId
        CollectionMode = 'Direct'
        Engine = 'SSAS'
        PayloadPolicy = 'MetadataOnly'
        CaptureId = $captureId
        CollectorName = 'Get-SsasHealthSSASXEventEvidence'
        StartedAtUtc = $startedAtUtc
        EndedAtUtc = $endedAtUtc
        RequestedDurationSeconds = $DurationSeconds
        Status = if ($parsedCapture.RejectedEventCount -gt 0 -or $parsedCapture.Truncated) { 'Partial' } else { 'Succeeded' }
        EventCount = @($parsedCapture.Events).Count
        RejectedEventCount = $parsedCapture.RejectedEventCount
        Truncated = $parsedCapture.Truncated
        BufferDroppedEventCount = $parsedCapture.BufferDroppedEventCount
        BufferTruncated = $parsedCapture.BufferTruncated
        Events = @($parsedCapture.Events)
    }
    Write-SsasHealthXEventEvidence -Evidence $evidence -OutputPath $paths.OutputPath

    [pscustomobject]@{
        CollectorName = 'Get-SsasHealthSSASXEventEvidence'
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
