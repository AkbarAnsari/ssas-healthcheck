function ConvertTo-SsasHealthDiagnosticTimestamp {
    [CmdletBinding()]
    param([AllowNull()] [object] $Value)

    if ($null -eq $Value -or [string]::IsNullOrWhiteSpace([string]$Value)) { return $null }
    $parsed = [DateTimeOffset]::MinValue
    if (-not [DateTimeOffset]::TryParse(
        [string]$Value, [Globalization.CultureInfo]::InvariantCulture,
        [Globalization.DateTimeStyles]::RoundtripKind, [ref]$parsed)) {
        throw [IO.InvalidDataException]::new('Diagnostic evidence contains an invalid UTC timestamp.')
    }
    $parsed.ToUniversalTime()
}

function Get-SsasHealthIntervalOverlap {
    [CmdletBinding()]
    param(
        [DateTimeOffset] $LeftStart, [DateTimeOffset] $LeftEnd,
        [DateTimeOffset] $RightStart, [DateTimeOffset] $RightEnd,
        [int] $ClockSkewSeconds
    )
    $start = if ($LeftStart -gt $RightStart) { $LeftStart } else { $RightStart }
    $end = if ($LeftEnd -lt $RightEnd) { $LeftEnd } else { $RightEnd }
    $expandedStart = $start.AddSeconds(-$ClockSkewSeconds)
    $expandedEnd = $end.AddSeconds($ClockSkewSeconds)
    if ($expandedStart -gt $expandedEnd -or $start -gt $end.AddSeconds($ClockSkewSeconds * 2)) { return $null }
    [ordered]@{ Start = $start; End = $end; StartWithUncertainty = $expandedStart; EndWithUncertainty = $expandedEnd }
}

function Get-SsasHealthDiagnosticCounterSummary {
    [CmdletBinding()]
    param([Parameter(Mandatory)] [AllowEmptyCollection()] [object[]] $Samples, [int] $ClockSkewSeconds)

    $summary = [ordered]@{}
    foreach ($group in @($Samples | Group-Object { [string]$_.Attributes.CounterId })) {
        if (-not $group.Name) { continue }
        $values = @($group.Group | ForEach-Object { [double]$_.Attributes.Value } | Where-Object { [double]::IsFinite($_) } | Sort-Object)
        if ($values.Count -eq 0) { continue }
        $middle = [int][Math]::Floor($values.Count / 2)
        $summary[$group.Name] = [ordered]@{
            Count = $values.Count
            Minimum = $values[0]
            Median = if ($values.Count % 2) { $values[$middle] } else { ($values[$middle - 1] + $values[$middle]) / 2 }
            Maximum = $values[-1]
            EvidenceIds = @($group.Group.EvidenceIds | Sort-Object -Unique)
            ClockSkewSeconds = $ClockSkewSeconds
        }
    }
    $summary
}

function ConvertTo-SsasHealthDiagnosticServerReport {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [object] $Server,
        [Parameter(Mandatory)] [object] $EntitySet,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]] $ProcessingHistory,
        [int] $ClockSkewSeconds = 15
    )

    $null = $EntitySet
    $id = [string]$Server.ServerId
    $forServer = {
        param($Name)
        @($EntitySet.$Name | Where-Object { $_.ServerId -ceq $id -or $_.Attributes.ServerId -ceq $id })
    }
    $processing = @($ProcessingHistory | Where-Object ServerId -ceq $id | ForEach-Object {
        if ($_.TimestampStatus -ne 'Converted' -or -not $_.StartedAtUtc) { return }
        $start = ConvertTo-SsasHealthDiagnosticTimestamp $_.StartedAtUtc
        $end = if ($_.EndedAtUtc) { ConvertTo-SsasHealthDiagnosticTimestamp $_.EndedAtUtc } else { $start }
        [pscustomobject]@{ ProcessingId = $_.ProcessingId; JobAlias = $_.JobAlias; Start = $start; End = $end; Outcome = $_.Outcome; EvidenceIds = @($_.EvidenceIds) }
    })
    $sessions = @(& $forServer SessionEntitySet)
    $commands = @(& $forServer CommandEntitySet)
    $waits = @(& $forServer LockAndWait)
    $perf = @(& $forServer PerformanceSample)
    $azure = @(& $forServer AzureMetric)
    $xevents = @(& $forServer XEvent)
    $allEvidenceIds = @($processing.EvidenceIds + $sessions.EvidenceIds + $commands.EvidenceIds + $waits.EvidenceIds +
        $perf.EvidenceIds + $azure.EvidenceIds + $xevents.EvidenceIds | Sort-Object -Unique)
    $timestamps = @(
        $processing | ForEach-Object { $_.Start; $_.End }
        $commands | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_.ObservedAtUtc) } | ForEach-Object { ConvertTo-SsasHealthDiagnosticTimestamp $_.ObservedAtUtc }
        $perf | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_.ObservedAtUtc) } | ForEach-Object { ConvertTo-SsasHealthDiagnosticTimestamp $_.ObservedAtUtc }
        $azure | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_.ObservedAtUtc) } | ForEach-Object { ConvertTo-SsasHealthDiagnosticTimestamp $_.ObservedAtUtc }
        $xevents | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_.ObservedAtUtc) } | ForEach-Object { ConvertTo-SsasHealthDiagnosticTimestamp $_.ObservedAtUtc }
    ) | Where-Object { $null -ne $_ } | Sort-Object UtcDateTime
    $overlaps = [Collections.Generic.List[object]]::new()
    foreach ($operation in $processing) {
        foreach ($other in $processing) {
            if ($operation.ProcessingId -ge $other.ProcessingId) { continue }
            $intersection = Get-SsasHealthIntervalOverlap -LeftStart $operation.Start -LeftEnd $operation.End `
                -RightStart $other.Start -RightEnd $other.End -ClockSkewSeconds $ClockSkewSeconds
            if ($null -ne $intersection) {
                $overlaps.Add([ordered]@{
                    Type = 'ProcessingProcessing'; Confidence = if ($ClockSkewSeconds -eq 0) { 'Medium' } else { 'Low' }
                    CausalConclusion = 'Temporal overlap only; no causal conclusion is made.'
                    StartUtc = $intersection.Start.UtcDateTime.ToString('o'); EndUtc = $intersection.End.UtcDateTime.ToString('o')
                    EvidenceIds = @($operation.EvidenceIds + $other.EvidenceIds | Sort-Object -Unique)
                    Uncertainty = @('Different source clocks may shift boundaries', 'Processing may be waiting rather than consuming resources')
                })
            }
        }
        foreach ($eventRecord in @($xevents)) {
            $timestamp = ConvertTo-SsasHealthDiagnosticTimestamp $eventRecord.ObservedAtUtc
            if ($timestamp -ge $operation.Start.AddSeconds(-$ClockSkewSeconds) -and $timestamp -le $operation.End.AddSeconds($ClockSkewSeconds)) {
                $overlaps.Add([ordered]@{
                    Type = 'ProcessingQuery'; Confidence = 'Medium'
                    CausalConclusion = 'The event occurred in the processing window; attribution to processing contention is unproven.'
                    StartUtc = $timestamp.UtcDateTime.ToString('o'); EndUtc = $timestamp.UtcDateTime.ToString('o')
                    EvidenceIds = @($operation.EvidenceIds + $eventRecord.EvidenceIds | Sort-Object -Unique)
                    Uncertainty = @('XEvent timestamp and processing clock skew', 'Missing event payload or collection gaps')
                })
            }
        }
        $waitEvidence = @($waits | Where-Object {
            $timestamp = ConvertTo-SsasHealthDiagnosticTimestamp $_.ObservedAtUtc
            $timestamp -ge $operation.Start.AddSeconds(-$ClockSkewSeconds) -and $timestamp -le $operation.End.AddSeconds($ClockSkewSeconds)
        })
        if ($waitEvidence.Count -gt 0) {
            $overlaps.Add([ordered]@{
                Type = 'ProcessingWait'; Confidence = 'Medium'
                CausalConclusion = 'A lock/wait observation coincided with processing; blocking direction is not inferred.'
                StartUtc = $operation.Start.UtcDateTime.ToString('o'); EndUtc = $operation.End.UtcDateTime.ToString('o')
                EvidenceIds = @($operation.EvidenceIds + $waitEvidence.EvidenceIds | Sort-Object -Unique)
                Uncertainty = @('Snapshots are point observations', 'Lock owner and victim metadata may be incomplete')
            })
        }
    }
    $resource = Get-SsasHealthDiagnosticCounterSummary -Samples $perf -ClockSkewSeconds $ClockSkewSeconds
    foreach ($name in @('processor-total', 'physical-disk-read-latency', 'physical-disk-write-latency')) {
        if (-not $resource.Contains($name)) { continue }
        foreach ($operation in $processing) {
            $samples = @($perf | Where-Object { $_.Attributes.CounterId -ceq $name -and
                (ConvertTo-SsasHealthDiagnosticTimestamp $_.ObservedAtUtc) -ge $operation.Start.AddSeconds(-$ClockSkewSeconds) -and
                (ConvertTo-SsasHealthDiagnosticTimestamp $_.ObservedAtUtc) -le $operation.End.AddSeconds($ClockSkewSeconds) })
            if ($samples.Count -gt 0) {
                $overlaps.Add([ordered]@{
                    Type = 'ProcessingResource'; Confidence = if ($samples.Count -ge 3) { 'Medium' } else { 'Low' }
                    CausalConclusion = "Counter '$name' changed during processing; no threshold or causal diagnosis is asserted."
                    StartUtc = $operation.Start.UtcDateTime.ToString('o'); EndUtc = $operation.End.UtcDateTime.ToString('o')
                    EvidenceIds = @($operation.EvidenceIds + $samples.EvidenceIds | Sort-Object -Unique)
                    Uncertainty = @("Only $($samples.Count) samples overlap", 'Counter value is host-wide unless correlated with approved instance context')
                })
            }
        }
    }
    $gaps = [Collections.Generic.List[string]]::new()
    if ($processing.Count -eq 0) { $gaps.Add('No converted processing history in the requested scope.') }
    if ($sessions.Count -eq 0) { $gaps.Add('No session snapshot evidence.') }
    if ($commands.Count -eq 0) { $gaps.Add('No command snapshot evidence.') }
    if ($waits.Count -eq 0) { $gaps.Add('No lock/wait snapshot evidence.') }
    if ($perf.Count -eq 0 -and $azure.Count -eq 0) { $gaps.Add('No performance or Azure metric samples.') }
    if ($xevents.Count -eq 0) { $gaps.Add('No SSAS XEvent file evidence; ring-buffer smoke evidence may be the only available source.') }

    $classification = 'InsufficientEvidence'
    $confidence = 'Low'
    $explanation = 'Available evidence is insufficient for a bottleneck classification.'
    if (@($waits).Count -gt 0 -and $overlaps.Type -contains 'ProcessingWait') {
        $classification = 'LockWait'; $confidence = 'Medium'
        $explanation = 'Lock/wait evidence overlaps a processing interval; direction and causality remain unproven.'
    }
    elseif ($resource.Contains('physical-disk-read-latency') -or $resource.Contains('physical-disk-write-latency')) {
        $classification = 'NoneObserved'; $explanation = 'Disk latency samples are available but no reviewed threshold is applied.'
    }
    elseif ($processing.Count -gt 0 -and $resource.Count -gt 0) {
        $classification = 'ProcessingContention'; $explanation = 'Processing overlaps resource observations; evidence does not isolate a bottleneck.'
    }
    [pscustomobject]@{
        ServerId = $id; InstanceId = [string]$Server.InstanceId
        WindowStartUtc = if ($timestamps.Count) { $timestamps[0].UtcDateTime.ToString('o') } else { $null }
        WindowEndUtc = if ($timestamps.Count) { $timestamps[-1].UtcDateTime.ToString('o') } else { $null }
        ProcessingOperations = @($processing | ForEach-Object {
            [ordered]@{ ProcessingId = $_.ProcessingId; JobAlias = $_.JobAlias; StartedAtUtc = $_.Start.UtcDateTime.ToString('o'); EndedAtUtc = $_.End.UtcDateTime.ToString('o'); Outcome = $_.Outcome; EvidenceIds = $_.EvidenceIds }
        })
        ActiveSessions = @($sessions | ForEach-Object { [ordered]@{ ObservedAtUtc = $_.ObservedAtUtc; EvidenceIds = $_.EvidenceIds; Attributes = $_.Attributes } })
        ActiveCommands = @($commands | ForEach-Object { [ordered]@{ ObservedAtUtc = $_.ObservedAtUtc; EvidenceIds = $_.EvidenceIds; Attributes = $_.Attributes } })
        WaitsAndLocks = @($waits | ForEach-Object { [ordered]@{ ObservedAtUtc = $_.ObservedAtUtc; EvidenceIds = $_.EvidenceIds; Attributes = $_.Attributes } })
        ResourceSummary = [pscustomobject]$resource
        Overlaps = @($overlaps.ToArray())
        EvidenceGaps = @($gaps.ToArray() | Sort-Object -Unique)
        LikelyBottleneck = [ordered]@{ Classification = $classification; Confidence = $confidence; Explanation = $explanation; EvidenceIds = $allEvidenceIds }
        AdditionalCollection = @(
            if ($perf.Count -eq 0) { 'Collect an approved PerfMon profile around the processing window.' }
            if ($waits.Count -eq 0) { 'Collect bounded DMV sessions/commands/locks snapshots during recurrence.' }
            if ($xevents.Count -eq 0) { 'Validate and collect an owned SSAS event_file workload capture.' }
            if ($processing.Count -eq 0) { 'Collect SQL Agent processing history with a verified source time zone.' }
        )
    }
}
