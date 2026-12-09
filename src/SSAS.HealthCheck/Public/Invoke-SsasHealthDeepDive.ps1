function Invoke-SsasHealthDeepDive {
    <#
    .SYNOPSIS
    Orchestrates bounded, approved Deep Dive captures for one SSAS server.

    .DESCRIPTION
    Runs the reviewed PerfMon capture and, when separately approved, the
    metadata-only SSAS XEvents capture. Optionally samples read-only SSAS DMV
    metadata. The captures run sequentially against unsealed Direct staging.
    A parent CaptureId correlates the child artifacts without changing existing schemas.

    .OUTPUTS
    PSCustomObject describing the parent capture and its child artifact captures.

    .NOTES
    Cancellation is cooperative and cannot interrupt an in-flight remote call.
    A Deep Dive is not read-only; separate explicit approval is required.

    .PARAMETER ApproveDeepDive
    Explicitly approves bounded PerfMon collection and DMV sampling when requested.

    .PARAMETER ApproveXEventCapture
    Separately approves temporary SSAS XEvents instrumentation.

    .PARAMETER IncludeDmvSnapshots
    Adds bounded DMV sampling after the other captures. Uses the same duration,
    interval and independent JSON byte limit as PerfMon; the DMV sampler also
    applies its own sample and per-rowset limits.

    .PARAMETER CancellationToken
    Optional token passed to each collector and observed between synchronous operations.

    .PARAMETER OperationalOutputRoot
    Optional access-controlled directory outside the evidence package for execution tracking.

    .PARAMETER TrackingScope
    Execution scope supplied by a parent operation; omit when invoking directly.

    .EXAMPLE
    Invoke-SsasHealthDeepDive -Server synthetic.example.invalid -ComputerName synthetic.example.invalid -ServerId SYN-01 -InstanceId instance-0001 -RunId pilot-001 -OutputRoot .\EvidencePack -ApproveDeepDive -DurationSeconds 30 -WhatIf
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string] $Server,
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string] $ComputerName,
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
        [Parameter(DontShow)]
        [string] $CaptureId,
        [System.Management.Automation.PSCredential] $Credential,
        [switch] $ApproveDeepDive,
        [switch] $ApproveXEventCapture,
        [switch] $IncludeDmvSnapshots,
        [switch] $IncludeSSASCounters,
        [ValidateSet('Get-Counter', 'Logman')]
        [string] $CaptureMethod = 'Get-Counter',
        [ValidatePattern('^[A-Za-z0-9][A-Za-z0-9._$-]{0,62}$')]
        [string] $PerfMonInstanceName,
        [ValidateRange(2, 300)]
        [int] $DurationSeconds = 30,
        [ValidateRange(1, 60)]
        [int] $SampleIntervalSeconds = 1,
        [ValidateRange(65536, 8388608)]
        [int] $MaximumOutputBytes = 1048576,
        [System.Threading.CancellationToken] $CancellationToken = [System.Threading.CancellationToken]::None,
        [string] $OperationalOutputRoot,
        [object] $TrackingScope
    )

    if ([string]::IsNullOrWhiteSpace($CaptureId)) {
        $stamp = [DateTime]::UtcNow.ToString(
            'yyyyMMddTHHmmss.fffffffZ',
            [System.Globalization.CultureInfo]::InvariantCulture
        )
        $CaptureId = "$RunId-$ServerId-$stamp"
    }
    else {
        $prefix = "$RunId-$ServerId-"
        $stamp = $CaptureId.Substring([Math]::Min($prefix.Length, $CaptureId.Length))
        $parsedStamp = [DateTimeOffset]::MinValue
        if (-not $CaptureId.StartsWith($prefix, [System.StringComparison]::Ordinal) -or
            -not [DateTimeOffset]::TryParseExact(
                $stamp,
                'yyyyMMddTHHmmss.fffffffZ',
                [System.Globalization.CultureInfo]::InvariantCulture,
                [System.Globalization.DateTimeStyles]::AssumeUniversal,
                [ref]$parsedStamp
            )) {
            throw [System.ArgumentException]::new('CaptureId must match this run, server, and a UTC timestamp.')
        }
    }
    $PSBoundParameters['CaptureId'] = $CaptureId
    $tracked = Invoke-SsasHealthTrackedCommand -Command $MyInvocation.MyCommand -BoundParameters $PSBoundParameters -Specification @{
        OperationCode = 'Collect.DeepDive'
        Name = "Deep Dive $CaptureId"
        Placement = 'ServerCollection'
        NodeType = $(if ($null -eq $TrackingScope) { 'Action' } else { 'Auto' })
        Mandatory = $false
        ServerIdParameter = 'ServerId'
        InstanceIdParameter = 'InstanceId'
        RunIdParameter = 'RunId'
        EvidenceRootParameter = 'OutputRoot'
        TargetParameters = @{ HostName = 'ComputerName'; SsasInstance = 'Server' }
    }
    if ($tracked.Handled) { return $tracked.Output }
    $operation = Get-SsasHealthExecutionSelf -Scope $TrackingScope -Command $MyInvocation.MyCommand

    if (-not $ApproveDeepDive -and -not $WhatIfPreference) {
        throw [System.InvalidOperationException]::new('Pass -ApproveDeepDive to authorize Deep Dive sampling.')
    }
    if (-not $PSCmdlet.ShouldProcess($Server, "Run bounded Deep Dive captures for $ServerId")) {
        return [pscustomobject]@{
            CaptureId = $CaptureId
            Status = 'NotCollected'
            RunId = $RunId
            ServerId = $ServerId
            InstanceId = ConvertTo-SsasHealthOpaqueInstanceId -InstanceId $InstanceId
            Captures = @()
        }
    }

    $startedAtUtc = [DateTime]::UtcNow
    $clock = [System.Diagnostics.Stopwatch]::StartNew()
    $captures = [System.Collections.Generic.List[object]]::new()
    $perfMonParameters = @{
        ComputerName = $ComputerName
        ServerId = $ServerId
        InstanceId = $InstanceId
        RunId = $RunId
        OutputRoot = $OutputRoot
        ApproveDeepDive = $ApproveDeepDive
        CaptureMethod = $CaptureMethod
        IncludeSSASCounters = $IncludeSSASCounters
        DurationSeconds = $DurationSeconds
        SampleIntervalSeconds = $SampleIntervalSeconds
        MaximumOutputBytes = $MaximumOutputBytes
        CancellationToken = $CancellationToken
        Confirm = $false
    }
    if ($null -ne $operation) {
        $perfMonParameters.TrackingScope = $operation
    }
    if ($PSBoundParameters.ContainsKey('PerfMonInstanceName')) {
        $perfMonParameters.PerfMonInstanceName = $PerfMonInstanceName
    }

    $perfMon = Get-SsasHealthWindowsDeepDivePerfMonEvidence @perfMonParameters
    $captures.Add([pscustomobject]@{
        Kind = 'WindowsDeepDivePerfMon'
        CaptureId = $perfMon.CaptureId
        Status = [string]$perfMon.Status
        OutputPath = $perfMon.OutputPath
    })

    if ($ApproveXEventCapture) {
        $CancellationToken.ThrowIfCancellationRequested()
        $xeventParameters = @{
            Server = $Server
            ServerId = $ServerId
            InstanceId = $InstanceId
            RunId = $RunId
            OutputRoot = $OutputRoot
            ApproveXEventCapture = $true
            DurationSeconds = $DurationSeconds
            CancellationToken = $CancellationToken
            Confirm = $false
        }
        if ($null -ne $operation) {
            $xeventParameters.TrackingScope = $operation
        }
        if ($PSBoundParameters.ContainsKey('Credential')) {
            $xeventParameters.Credential = $Credential
        }
        $xevents = Get-SsasHealthSSASXEventEvidence @xeventParameters
        $captures.Add([pscustomobject]@{
            Kind = 'SSASXEvents'
            CaptureId = $null
            Status = [string]$xevents.Status
            OutputPath = $xevents.OutputPath
        })
        if (-not [string]::IsNullOrWhiteSpace([string]$xevents.OutputPath) -and
            (Test-Path -LiteralPath $xevents.OutputPath -PathType Leaf)) {
            $xeventEvidence = Read-SsasHealthJson -Path $xevents.OutputPath
            $captures[$captures.Count - 1].CaptureId = [string]$xeventEvidence.CaptureId
        }
    }

    if ($IncludeDmvSnapshots) {
        $CancellationToken.ThrowIfCancellationRequested()
        $dmvParameters = @{
            Server = $Server
            ServerId = $ServerId
            InstanceId = $InstanceId
            RunId = $RunId
            OutputRoot = $OutputRoot
            ParentCaptureId = $CaptureId
            ApproveDeepDive = $true
            DurationSeconds = $DurationSeconds
            SampleIntervalSeconds = $SampleIntervalSeconds
            MaximumOutputBytes = $MaximumOutputBytes
            CancellationToken = $CancellationToken
            Confirm = $false
        }
        if ($null -ne $operation) {
            $dmvParameters.TrackingScope = $operation
        }
        if ($PSBoundParameters.ContainsKey('Credential')) {
            $dmvParameters.Credential = $Credential
        }
        $dmv = Get-SsasHealthSSASDmvSnapshotEvidence @dmvParameters
        $captures.Add([pscustomobject]@{
            Kind = 'SSASDmvSnapshots'
            CaptureId = $dmv.CaptureId
            Status = [string]$dmv.Status
            OutputPath = $dmv.OutputPath
        })
    }

    $clock.Stop()
    $endedAtUtc = [DateTime]::UtcNow
    $status = if (@($captures | Where-Object Status -ne 'Succeeded').Count -eq 0) { 'Succeeded' } else { 'Partial' }
    [pscustomobject]@{
        CaptureId = $CaptureId
        Status = $status
        RunId = $RunId
        ServerId = $ServerId
        InstanceId = ConvertTo-SsasHealthOpaqueInstanceId -InstanceId $InstanceId
        StartedAtUtc = $startedAtUtc.ToString('o')
        EndedAtUtc = $endedAtUtc.ToString('o')
        DurationMs = [long][Math]::Max(0, [Math]::Round($clock.Elapsed.TotalMilliseconds))
        Captures = @($captures.ToArray())
    }
}
