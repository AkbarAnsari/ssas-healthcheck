function Get-SsasHealthSSASDmvSnapshotEvidence {
    <#
    .SYNOPSIS
    Captures bounded, minimized SSAS activity snapshots for an approved exception investigation.

    .DESCRIPTION
    Queries six fixed DMV projections only, on a monotonic interval without catch-up rounds.
    Writes one JSON artifact to unsealed Direct staging. Captured identifiers are opaque
    within this artifact only. Unsupported and incomplete rowsets are explicitly reported.
    Cancellation is cooperative: an in-flight provider call may outlast the window but
    its late response is discarded. Byte-limit or cancellation failures publish nothing.

    .PARAMETER Server
    SSAS endpoint used in memory only.

    .PARAMETER ApproveDeepDive
    Explicitly approves this exception-driven sampling in addition to ShouldProcess.

    .PARAMETER ParentCaptureId
    Optional orchestrator CaptureId for the same run and server aliases.

    .PARAMETER CancellationToken
    Optional token checked before and after provider calls, during waits and before publication.

    .OUTPUTS
    PSCustomObject describing capture status, linkage, and artifact path.

    .EXAMPLE
    Get-SsasHealthSSASDmvSnapshotEvidence -Server synthetic.example.invalid -ServerId SYN-01 -InstanceId instance-0001 -RunId pilot-001 -OutputRoot .\EvidencePack -ApproveDeepDive -WhatIf
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
    param(
        [Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string] $Server,
        [Parameter(Mandatory)] [ValidatePattern('^[A-Za-z0-9][A-Za-z0-9._-]{0,63}\z')] [string] $ServerId,
        [Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string] $InstanceId,
        [Parameter(Mandatory)] [ValidatePattern('^[A-Za-z0-9][A-Za-z0-9._-]{0,63}\z')] [string] $RunId,
        [Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string] $OutputRoot,
        [switch] $ApproveDeepDive,
        [ValidateNotNullOrEmpty()] [string] $ParentCaptureId,
        [PSCredential] $Credential,
        [ValidateRange(2, 300)] [int] $DurationSeconds = 30,
        [ValidateRange(1, 60)] [int] $SampleIntervalSeconds = 5,
        [ValidateRange(1, 60)] [int] $MaximumSamples = 12,
        [ValidateRange(1, 500)] [int] $MaximumRowsPerRowset = 100,
        [ValidateRange(1024, 8388608)] [int] $MaximumOutputBytes = 1048576,
        [System.Threading.CancellationToken] $CancellationToken = [System.Threading.CancellationToken]::None,
        [string] $OperationalOutputRoot,
        [object] $TrackingScope
    )

    foreach ($alias in @($RunId, $ServerId)) {
        if ($alias.EndsWith('.') -or $alias -match '^(?:CON|PRN|AUX|NUL|COM[0-9]|LPT[0-9])(?:\.|$)') {
            throw [System.ArgumentException]::new('DMV snapshot run and server aliases must be safe directory names.')
        }
    }
    if ($ParentCaptureId -and -not (Test-SsasHealthDmvSnapshotParentId -ParentCaptureId $ParentCaptureId -RunId $RunId -ServerId $ServerId)) {
        throw [System.ArgumentException]::new('ParentCaptureId must match the run and server aliases and a UTC timestamp.')
    }
    if (-not $ApproveDeepDive -and -not $WhatIfPreference) {
        throw [System.InvalidOperationException]::new('Pass -ApproveDeepDive to authorize bounded SSAS DMV sampling.')
    }
    $InstanceId = (ConvertTo-SsasHealthOpaqueInstanceId -InstanceId $InstanceId).ToLowerInvariant()
    $PSBoundParameters['InstanceId'] = $InstanceId
    $tracked = Invoke-SsasHealthTrackedCommand -Command $MyInvocation.MyCommand -BoundParameters $PSBoundParameters -Specification @{
        OperationCode = 'Collect.DeepDiveDmvSnapshots'
        Name = 'Deep Dive SSAS DMV snapshots'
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

    $root = Get-SsasHealthFullPath -Path $OutputRoot
    $captureId = [guid]::NewGuid().ToString('N')
    $filename = "dmv-snapshots-$captureId.json"
    $relativePath = "runs/$RunId/$ServerId/deepdive/$filename"
    $summary = [ordered]@{
        Status = 'NotCollected'
        RunId = $RunId
        ServerId = $ServerId
        InstanceId = $InstanceId
        CaptureId = $captureId
        ParentCaptureId = $(if ($ParentCaptureId) { $ParentCaptureId })
        OutputPath = Join-Path $root $relativePath
        RelativePath = $relativePath
        SampleCount = 0
        OutputBytes = 0
    }
    if (-not $PSCmdlet.ShouldProcess($ServerId, 'Sample bounded SSAS DMV metadata and write to Direct staging')) {
        return [pscustomobject]$summary
    }
    $CancellationToken.ThrowIfCancellationRequested()
    $scope = @{ Root = $root; RunId = $RunId; ServerId = $ServerId }
    Assert-SsasHealthDmvSnapshotStaging @scope -InstanceId $InstanceId
    $null = Get-SsasHealthDmvSnapshotDirectory @scope
    if (-not (Get-Command -Name Invoke-ASCmd -ErrorAction SilentlyContinue)) {
        throw [System.InvalidOperationException]::new('Invoke-ASCmd is unavailable. Install an approved Microsoft SqlServer module before collection.')
    }

    $projections = Get-SsasHealthDmvSnapshotProjection
    $rowsets = @($projections.Keys)
    $capabilities = @{}
    $connection = @{ Server = $Server }
    if ($PSBoundParameters.ContainsKey('Credential')) { $connection.Credential = $Credential }
    $planned = [int][Math]::Min($MaximumSamples, [Math]::Ceiling($DurationSeconds / $SampleIntervalSeconds))
    $discoveryOperation = Enter-SsasHealthExecutionOperation -TrackingScope $operation `
        -OperationCode 'Collect.DeepDiveDmvSnapshots.Discovery' -Name 'Discover projected SSAS DMV capabilities' -Mandatory $false
    $startedAt = [DateTime]::UtcNow
    $clock = [System.Diagnostics.Stopwatch]::StartNew()
    $queryContext = @{
        Connection = $connection
        Clock = $clock
        DurationSeconds = $DurationSeconds
        CancellationToken = $CancellationToken
    }
    # The DMV-visible list is DBSCHEMA_TABLES, not the list of all XMLA Discover requests.
    $discovery = Invoke-SsasHealthDmvSnapshotQuery @queryContext `
        -Query 'SELECT TOP 257 TABLE_NAME FROM $SYSTEM.DBSCHEMA_TABLES WHERE TABLE_TYPE = ''SCHEMA'''
    $discoveryStatus = 'Unavailable'
    if (-not $discovery.Reason -and $discovery.Rows.Count -gt 0 -and $discovery.Rows.Count -le 256) {
        $advertised = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
        $completeList = $true
        foreach ($row in $discovery.Rows) {
            $names = $row.SelectNodes("*[local-name()='TABLE_NAME' and namespace-uri()='urn:schemas-microsoft-com:xml-analysis:rowset']")
            if ($names.Count -ne 1 -or $names[0].InnerText -notmatch '^(?:\$SYSTEM\.)?[A-Z0-9_]{1,100}\z') {
                $completeList = $false
                break
            }
            $null = $advertised.Add(($names[0].InnerText -replace '^\$SYSTEM\.', ''))
        }
        # An empty/malformed/truncated discovery result does not prove rowsets are unsupported.
        if ($completeList -and ($advertised.Contains('DBSCHEMA_TABLES') -or
                @($rowsets | Where-Object { $advertised.Contains($_) }).Count -gt 0)) {
            $discoveryStatus = 'Available'
            foreach ($rowset in $rowsets) {
                if (-not $advertised.Contains($rowset)) { $capabilities[$rowset] = 'RowsetNotAdvertised' }
            }
        }
    }
    $discovery = $null
    $discoveryOutcome = if ($discoveryStatus -eq 'Available') { 'Succeeded' } else { 'Partial' }
    Complete-SsasHealthExecutionOperation -Operation $discoveryOperation -Status $discoveryOutcome

    $samplingOperation = Enter-SsasHealthExecutionOperation -TrackingScope $operation `
        -OperationCode 'Collect.DeepDiveDmvSnapshots.Sampling' -Name 'Sample allowlisted DMV metadata'
    $key = [System.Security.Cryptography.RandomNumberGenerator]::GetBytes(32)
    $samples = [System.Collections.Generic.List[object]]::new()
    $payloadBytes = 0
    $nextDue = 0L
    $intervalMs = $SampleIntervalSeconds * 1000
    $durationMs = $DurationSeconds * 1000
    $stopReason = 'SampleLimit'
    try {
        while ($samples.Count -lt $planned) {
            $CancellationToken.ThrowIfCancellationRequested()
            $remainingMs = [Math]::Min($nextDue, $durationMs) - $clock.ElapsedMilliseconds
            while ($remainingMs -gt 0) {
                Wait-SsasHealthDeepDiveInterval -Milliseconds $remainingMs -CancellationToken $CancellationToken
                $remainingMs = [Math]::Min($nextDue, $durationMs) - $clock.ElapsedMilliseconds
            }
            $sampleElapsed = $clock.ElapsedMilliseconds
            if ($sampleElapsed -ge $durationMs) { $stopReason = 'WindowElapsed'; break }
            $nextDue = $sampleElapsed + $intervalMs
            $sample = [ordered]@{
                SampleIndex = $samples.Count
                TimestampUtc = $startedAt.AddMilliseconds($sampleElapsed).ToString('o')
                ElapsedMilliseconds = $sampleElapsed
                Rowsets = [ordered]@{}
            }
            foreach ($rowset in $rowsets) {
                $CancellationToken.ThrowIfCancellationRequested()
                $sample.Rowsets[$rowset] = Get-SsasHealthDmvSnapshotRowset -Rowset $rowset `
                    -Projection $projections[$rowset] -Capabilities $capabilities -QueryContext $queryContext `
                    -StartedAtUtc $startedAt -MaximumRowsPerRowset $MaximumRowsPerRowset -Key $key
            }
            $sampleJson = ConvertTo-Json -InputObject $sample -Depth 8 -Compress -ErrorAction Stop
            $payloadBytes += [System.Text.Encoding]::UTF8.GetByteCount($sampleJson) + 1
            if ($payloadBytes -ge $MaximumOutputBytes) {
                throw [System.IO.InvalidDataException]::new('DMV snapshot evidence exceeds MaximumOutputBytes.')
            }
            $samples.Add($sample)
            Write-SsasHealthExecutionProgress -Operation $samplingOperation -Completed $samples.Count -Total $planned -Unit 'Sample rounds'
            if (@($sample.Rowsets.Values | Where-Object Status -ne 'NotSupported').Count -eq 0) {
                $stopReason = 'NoSupportedRowsets'
                break
            }
            if (@($sample.Rowsets.Values | Where-Object { 'WindowElapsed' -in $_.ReasonCodes }).Count -gt 0) {
                $stopReason = 'WindowElapsed'
                break
            }
        }
    }
    finally {
        [Array]::Clear($key)
    }
    $clock.Stop()
    $status = Get-SsasHealthDmvSnapshotStatus -Samples $samples -RowsetNames $rowsets -PlannedSampleCount $planned
    Complete-SsasHealthExecutionOperation -Operation $samplingOperation -Status $status
    $evidence = [ordered]@{
        SchemaVersion = '1.0.0'
        CollectorName = 'Get-SsasHealthSSASDmvSnapshotEvidence'
        CollectionMode = 'Direct'
        RunId = $RunId
        ServerId = $ServerId
        InstanceId = $InstanceId
        CaptureId = $captureId
        ParentCaptureId = $summary.ParentCaptureId
        Status = $status
        DiscoveryStatus = $discoveryStatus
        StopReason = $stopReason
        StartedAtUtc = $startedAt.ToString('o')
        EndedAtUtc = ($startedAt + $clock.Elapsed).ToString('o')
        DurationMilliseconds = $clock.ElapsedMilliseconds
        RequestedDurationSeconds = $DurationSeconds
        SampleIntervalSeconds = $SampleIntervalSeconds
        MaximumSamples = $MaximumSamples
        PlannedSampleCount = $planned
        MaximumRowsPerRowset = $MaximumRowsPerRowset
        MaximumOutputBytes = $MaximumOutputBytes
        SampleCount = $samples.Count
        Samples = $samples.ToArray()
    }
    $CancellationToken.ThrowIfCancellationRequested()
    $json = ConvertTo-Json -InputObject $evidence -Depth 8 -Compress -ErrorAction Stop
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($json)
    if ($bytes.Length -gt $MaximumOutputBytes) {
        throw [System.IO.InvalidDataException]::new('DMV snapshot evidence exceeds MaximumOutputBytes.')
    }
    $schemaPath = Join-Path $PSScriptRoot '..\..\..\schemas\raw\ssas-dmv-snapshots.schema.json'
    if (-not (Test-Json -Json $json -SchemaFile $schemaPath -ErrorAction Stop)) {
        throw [System.IO.InvalidDataException]::new('DMV snapshot evidence does not match its schema.')
    }
    Assert-SsasHealthDmvSnapshotEvidence -Evidence $evidence -RelativePath $relativePath `
        -RunId $RunId -ServerId $ServerId -InstanceId $InstanceId

    $publishOperation = Enter-SsasHealthExecutionOperation -TrackingScope $operation `
        -OperationCode 'Collect.DeepDiveDmvSnapshots.Publish' -Name 'Stage schema-validated DMV snapshot'
    $CancellationToken.ThrowIfCancellationRequested()
    Assert-SsasHealthDmvSnapshotStaging @scope -InstanceId $InstanceId
    $directory = Get-SsasHealthDmvSnapshotDirectory @scope -Create
    $outputPath = Join-Path $directory $filename
    $temporaryPath = Join-Path $directory ".$([guid]::NewGuid().ToString('N')).tmp"
    $ownsTemporaryFile = $false
    try {
        $stream = [System.IO.File]::Open($temporaryPath, [System.IO.FileMode]::CreateNew, `
                [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
        $ownsTemporaryFile = $true
        try { $stream.Write($bytes, 0, $bytes.Length) }
        finally { $stream.Dispose() }
        $CancellationToken.ThrowIfCancellationRequested()
        Assert-SsasHealthDmvSnapshotUnsealed -Root $root
        $null = Get-SsasHealthDmvSnapshotDirectory @scope
        [System.IO.File]::Move($temporaryPath, $outputPath)
        $ownsTemporaryFile = $false
    }
    finally {
        if ($ownsTemporaryFile) { [System.IO.File]::Delete($temporaryPath) }
    }
    Complete-SsasHealthExecutionOperation -Operation $publishOperation -Status Succeeded
    $summary.Status = $status
    $summary.SampleCount = $samples.Count
    $summary.OutputBytes = $bytes.Length
    [pscustomobject]$summary
}
