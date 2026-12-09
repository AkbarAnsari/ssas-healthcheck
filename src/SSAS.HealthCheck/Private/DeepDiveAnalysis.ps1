function ConvertTo-SsasHealthDeepDiveTimestamp {
    # Parse a capture timestamp or fail explicitly; do not infer missing observation times.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Value,
        [Parameter(Mandatory)]
        [string] $FieldName
    )

    $timestamp = [DateTimeOffset]::MinValue
    if (-not [DateTimeOffset]::TryParse(
            $Value,
            [System.Globalization.CultureInfo]::InvariantCulture,
            [System.Globalization.DateTimeStyles]::RoundtripKind,
            [ref]$timestamp
        )) {
        throw [System.IO.InvalidDataException]::new("Deep Dive timestamp '$FieldName' is invalid.")
    }
    $timestamp
}

function Get-SsasHealthDeepDiveCounterSummary {
    <#
    .SYNOPSIS
    Computes descriptive statistics only after validating capture round accounting.
    .DESCRIPTION
    Capture and Counter are schema-checked data. Duplicate instances, invalid
    windows, units, or outcomes throw; no thresholds or health diagnosis apply.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [System.Collections.IDictionary] $Capture,
        [Parameter(Mandatory)]
        [System.Collections.IDictionary] $Counter,
        [Parameter(Mandatory)]
        [DateTimeOffset] $CaptureStartedAt,
        [Parameter(Mandatory)]
        [DateTimeOffset] $CaptureEndedAt
    )

    $counterId = [string]$Counter.CounterId
    $counterEvidence = @($Capture.Counters | Where-Object { [string]$_.CounterId -ceq $counterId })
    if ($counterEvidence.Count -ne 1 -or
        [string]$counterEvidence[0].CounterPath -cne [string]$Counter.CounterPath -or
        [string]$counterEvidence[0].Unit -cne [string]$Counter.Unit) {
        throw [System.IO.InvalidDataException]::new("Deep Dive counter does not match the reviewed catalog: $counterId")
    }
    $counterEvidence = $counterEvidence[0]
    $samples = @($Capture.Samples | Where-Object { [string]$_.CounterId -ceq $counterId })
    $failures = @($Capture.Failures | Where-Object { [string]$_.CounterId -ceq $counterId })
    $successfulIndices = [System.Collections.Generic.HashSet[int]]::new()
    $failedIndices = [System.Collections.Generic.HashSet[int]]::new()
    $instanceKeys = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    $sampleKeys = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    $values = [System.Collections.Generic.List[double]]::new()
    $timestamps = [System.Collections.Generic.List[DateTimeOffset]]::new()
    $lastIndexByInstance = [System.Collections.Generic.Dictionary[string, int]]::new([System.StringComparer]::Ordinal)
    $samplesByRound = [System.Collections.Generic.Dictionary[int, int]]::new()

    foreach ($sample in @($samples | Sort-Object SampleIndex)) {
        $sampleIndex = [int]$sample.SampleIndex
        if ($sampleIndex -ge [int]$Capture.SampleRoundCount -or
            [string]$sample.Unit -cne [string]$Counter.Unit) {
            throw [System.IO.InvalidDataException]::new("Deep Dive sample does not match its capture rounds or unit: $counterId")
        }
        $instanceName = if ($null -eq $sample.InstanceName) { $null } else { [string]$sample.InstanceName }
        $instanceKey = if ($null -eq $instanceName) { '-1:' } else { "$($instanceName.Length):$instanceName" }
        if (-not $sampleKeys.Add("$sampleIndex`:$instanceKey")) {
            throw [System.IO.InvalidDataException]::new("Deep Dive capture contains a duplicate sample instance: $counterId")
        }
        $sampleTimestamp = ConvertTo-SsasHealthDeepDiveTimestamp -Value ([string]$sample.TimestampUtc) -FieldName 'TimestampUtc'
        if ($sampleTimestamp -lt $CaptureStartedAt -or $sampleTimestamp -gt $CaptureEndedAt) {
            throw [System.IO.InvalidDataException]::new("Deep Dive sample timestamp is outside its capture window: $counterId")
        }
        $sampleCount = 0
        $null = $samplesByRound.TryGetValue($sampleIndex, [ref]$sampleCount)
        $sampleCount++
        if ($sampleCount -gt 16) {
            throw [System.IO.InvalidDataException]::new("Deep Dive sample round exceeds the reviewed instance limit: $counterId")
        }
        $samplesByRound[$sampleIndex] = $sampleCount
        $previousIndex = -1
        $hasPreviousSample = $lastIndexByInstance.TryGetValue($instanceKey, [ref]$previousIndex)
        if ($hasPreviousSample) {
            $windowSeconds = [double]$sample.SampleWindowSeconds
            if ($sampleIndex -le $previousIndex) {
                throw [System.IO.InvalidDataException]::new("Deep Dive sample indices are not increasing: $counterId")
            }
            if ($null -eq $sample.SampleWindowSeconds -or $windowSeconds -le 0) {
                throw [System.IO.InvalidDataException]::new("Deep Dive instance timestamps or sample windows are inconsistent: $counterId")
            }
        }
        elseif ($null -ne $sample.SampleWindowSeconds) {
            throw [System.IO.InvalidDataException]::new("First Deep Dive sample for an instance must not declare a prior sample window: $counterId")
        }
        $lastIndexByInstance[$instanceKey] = $sampleIndex
        $value = [double]$sample.Value
        if (-not [double]::IsFinite($value) -or $value -lt 0) {
            throw [System.IO.InvalidDataException]::new("Deep Dive sample value is invalid: $counterId")
        }
        $null = $successfulIndices.Add($sampleIndex)
        $null = $instanceKeys.Add($instanceKey)
        $values.Add($value)
        $timestamps.Add($sampleTimestamp)
    }
    foreach ($failure in $failures) {
        $sampleIndex = [int]$failure.SampleIndex
        if ($sampleIndex -ge [int]$Capture.SampleRoundCount -or
            -not $failedIndices.Add($sampleIndex) -or $successfulIndices.Contains($sampleIndex)) {
            throw [System.IO.InvalidDataException]::new("Deep Dive failure does not match a unique unsuccessful sample round: $counterId")
        }
    }

    $expectedRounds = [int]$counterEvidence.ExpectedSampleRounds
    $successfulRounds = [int]$counterEvidence.SuccessfulSampleRounds
    $errorCount = [int]$counterEvidence.ErrorCount
    if ($expectedRounds -ne [int]$Capture.MaximumSampleRounds -or
        $successfulRounds -ne $successfulIndices.Count -or
        $errorCount -ne $failures.Count -or
        $successfulRounds -gt $expectedRounds -or
        $successfulRounds + $errorCount -ne [int]$Capture.SampleRoundCount) {
        throw [System.IO.InvalidDataException]::new("Deep Dive counter round counts are inconsistent: $counterId")
    }
    $expectedStatus = if ($successfulRounds -eq 0) {
        'Failed'
    }
    elseif ($successfulRounds -eq $expectedRounds -and $errorCount -eq 0) {
        'Succeeded'
    }
    else {
        'Partial'
    }
    if ([string]$counterEvidence.Status -cne $expectedStatus) {
        throw [System.IO.InvalidDataException]::new("Deep Dive counter status conflicts with its sample counts: $counterId")
    }

    $minimum = $null
    $median = $null
    $mean = $null
    $maximum = $null
    $firstSampleUtc = $null
    $lastSampleUtc = $null
    if ($values.Count -gt 0) {
        $sortedValues = @($values.ToArray() | Sort-Object)
        $minimum = [Math]::Round($sortedValues[0], 6, [MidpointRounding]::AwayFromZero)
        $maximum = [Math]::Round($sortedValues[-1], 6, [MidpointRounding]::AwayFromZero)
        $middle = [int][Math]::Floor($sortedValues.Count / 2)
        $medianValue = if ($sortedValues.Count % 2 -eq 1) {
            $sortedValues[$middle]
        }
        else {
            ($sortedValues[$middle - 1] / 2) + ($sortedValues[$middle] / 2)
        }
        $median = [Math]::Round([double]$medianValue, 6, [MidpointRounding]::AwayFromZero)
        $runningMean = [double]0
        $valueCount = 0
        foreach ($value in $sortedValues) {
            $valueCount++
            $runningMean += ([double]$value - $runningMean) / $valueCount
        }
        $mean = [Math]::Round($runningMean, 6, [MidpointRounding]::AwayFromZero)
        $orderedTimestamps = @($timestamps.ToArray() | Sort-Object UtcDateTime)
        $firstSampleUtc = $orderedTimestamps[0].ToUniversalTime().ToString('o')
        $lastSampleUtc = $orderedTimestamps[-1].ToUniversalTime().ToString('o')
    }

    [ordered]@{
        CounterId = $counterId
        Unit = [string]$Counter.Unit
        Status = $expectedStatus
        ExpectedSampleRounds = $expectedRounds
        SuccessfulSampleRounds = $successfulRounds
        MissingSampleRounds = $expectedRounds - $successfulRounds
        ErrorCount = $errorCount
        ObservationCount = $values.Count
        DistinctInstanceCount = $instanceKeys.Count
        Minimum = $minimum
        Median = $median
        Mean = $mean
        Maximum = $maximum
        FirstSampleUtc = $firstSampleUtc
        LastSampleUtc = $lastSampleUtc
    }
}

function Get-SsasHealthDeepDiveXEventCapture {
    <#
    .SYNOPSIS
    Reads bounded, hash-verified XEvent metadata for offline capture association.
    .DESCRIPTION
    Enforces same-run/server identity and truthful event counts/loss indicators.
    Never contacts an engine or executes the imported event payload.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $PackageRoot,
        [Parameter(Mandatory)]
        [pscustomobject] $VerifiedCanonical
    )

    $manifestById = @{}
    foreach ($artifact in @($VerifiedCanonical.Manifest.Artifacts)) {
        $manifestById[[string]$artifact.EvidenceId] = $artifact
    }
    $captures = [System.Collections.Generic.List[object]]::new()
    foreach ($record in @($VerifiedCanonical.Canonical.Evidence | Where-Object {
                [string]$_.RelativePath -match '^runs/[^/]+/[^/]+/xevents/' -and
                [string]$_.Status -cin @('Succeeded', 'Partial')
            } | Sort-Object RelativePath)) {
        $relativePath = [string]$record.RelativePath
        if ($relativePath -cnotmatch '^runs/([^/]+)/([^/]+)/xevents/(ssas|sqlserver)-xevents\.json$') {
            throw [System.IO.InvalidDataException]::new("Invalid XEvents evidence path: $relativePath")
        }
        $runId, $serverId, $engineName = $Matches[1], $Matches[2], $Matches[3]
        $artifact = $manifestById[[string]$record.EvidenceId]
        if ($null -eq $artifact -or [string]$record.Status -cnotin @('Succeeded', 'Partial') -or
            [string]$artifact.Status -cne [string]$record.Status -or
            [string]$record.RunId -cne [string]$VerifiedCanonical.Canonical.RunId -or
            [string]$record.RunId -cne $runId -or [string]$record.ServerId -cne $serverId -or
            [string]$record.RelativePath -cne [string]$artifact.RelativePath -or
            [string]$record.SourceSha256 -cne [string]$artifact.Sha256 -or
            [string]$record.InstanceId -cne [string]$artifact.InstanceId) {
            throw [System.IO.InvalidDataException]::new("XEvents evidence provenance is invalid: $relativePath")
        }
        $path = Get-SsasHealthFullPath -Path (Join-Path $PackageRoot ($relativePath.Replace('/', [System.IO.Path]::DirectorySeparatorChar)))
        if ((Get-SsasHealthRelativePath -Root $PackageRoot -Path $path) -cne $relativePath -or
            -not (Test-Path -LiteralPath $path -PathType Leaf)) {
            throw [System.IO.InvalidDataException]::new("XEvents evidence path is missing or unsafe: $relativePath")
        }
        $file = Get-Item -LiteralPath $path -ErrorAction Stop
        if ($file.Attributes -band [System.IO.FileAttributes]::ReparsePoint -or $file.Length -gt 1048576 -or
            (Get-SsasHealthSha256 -Path $path) -cne [string]$record.SourceSha256) {
            throw [System.IO.InvalidDataException]::new("XEvents evidence failed its file safety, size, or SHA-256 check: $relativePath")
        }
        $schema = Join-Path $PSScriptRoot '../../../schemas/raw/xevent-evidence.schema.json'
        if (-not (Test-Json -LiteralPath $path -SchemaFile $schema -ErrorAction Stop)) {
            throw [System.IO.InvalidDataException]::new("XEvents evidence does not match its schema: $relativePath")
        }
        $capture = Read-SsasHealthJson -Path $path
        $expectedEngine = if ($engineName -ceq 'ssas') { 'SSAS' } else { 'SqlServer' }
        if ((Get-SsasHealthSha256 -Path $path) -cne [string]$record.SourceSha256 -or
            [string]$capture.RunId -cne $runId -or [string]$capture.ServerId -cne $serverId -or
            [string]$capture.InstanceId -cne [string]$record.InstanceId -or
            [string]$capture.CollectionMode -cne [string]$artifact.CollectionMode -or
            [string]$capture.Engine -cne $expectedEngine -or
            [int]$capture.EventCount -ne @($capture.Events).Count) {
            throw [System.IO.InvalidDataException]::new("XEvents capture identity or event count is invalid: $relativePath")
        }
        $isPartial = [int]$capture.RejectedEventCount -gt 0 -or $capture.Truncated -or
            $capture.BufferTruncated -eq $true -or
            ($null -ne $capture.BufferDroppedEventCount -and [long]$capture.BufferDroppedEventCount -gt 0)
        if (($isPartial -and [string]$capture.Status -cne 'Partial') -or
            (-not $isPartial -and [string]$capture.Status -cne 'Succeeded')) {
            throw [System.IO.InvalidDataException]::new("XEvents capture status conflicts with its loss indicators: $relativePath")
        }
        $timestampDocument = [System.Text.Json.JsonDocument]::Parse([System.IO.File]::ReadAllText($path))
        try {
            $startText = $timestampDocument.RootElement.GetProperty('StartedAtUtc').GetString()
            $endText = $timestampDocument.RootElement.GetProperty('EndedAtUtc').GetString()
            $eventTimes = @($timestampDocument.RootElement.GetProperty('Events').EnumerateArray() | ForEach-Object {
                    $_.GetProperty('EventTimeUtc').GetString()
                })
        }
        finally {
            $timestampDocument.Dispose()
        }
        if ((Get-SsasHealthSha256 -Path $path) -cne [string]$record.SourceSha256) {
            throw [System.IO.InvalidDataException]::new("XEvents evidence changed while it was being read: $relativePath")
        }
        foreach ($timestamp in @($startText, $endText) + $eventTimes) {
            if ([string]$timestamp -notmatch '(Z|[+-]\d{2}:\d{2})$') {
                throw [System.IO.InvalidDataException]::new("XEvents timestamp lacks an explicit UTC offset: $relativePath")
            }
        }
        $start = ConvertTo-SsasHealthDeepDiveTimestamp -Value $startText -FieldName 'StartedAtUtc'
        $end = ConvertTo-SsasHealthDeepDiveTimestamp -Value $endText -FieldName 'EndedAtUtc'
        if ($end -lt $start) {
            throw [System.IO.InvalidDataException]::new("XEvents capture window is reversed: $relativePath")
        }
        $events = @($eventTimes | ForEach-Object {
                ConvertTo-SsasHealthDeepDiveTimestamp -Value $_ -FieldName 'EventTimeUtc'
            })
        $captures.Add([pscustomobject]@{
                EvidenceId = [string]$record.EvidenceId
                SourceSha256 = [string]$record.SourceSha256
                ServerId = $serverId
                Engine = $expectedEngine
                Status = [string]$capture.Status
                Start = $start
                End = $end
                Events = $events
                RejectedEventCount = [int]$capture.RejectedEventCount
                Truncated = [bool]$capture.Truncated
                BufferDroppedEventCount = $capture.BufferDroppedEventCount
                BufferTruncated = $capture.BufferTruncated
            })
    }
    $captures.ToArray()
}

function New-SsasHealthDeepDiveAnalysisReport {
    <#
    .SYNOPSIS
    Publishes offline descriptive reports from verified captures and server decisions.
    .DESCRIPTION
    Rechecks raw provenance before statistics and same-server associations.
    Stages output for validation; absent/partial data is not proof of health.
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Low')]
    param(
        [Parameter(Mandatory)]
        [string] $PackageRoot,
        [Parameter(Mandatory)]
        [pscustomobject] $VerifiedCanonical,
        [Parameter(Mandatory)]
        [System.Collections.IDictionary] $Triage,
        [Parameter(Mandatory)]
        [System.Collections.IDictionary] $FindingDocument
    )

    $root = Get-SsasHealthFullPath -Path $PackageRoot
    if (-not $PSCmdlet.ShouldProcess($root, 'Write or remove descriptive Deep Dive reports')) {
        return [pscustomobject]@{
            Status = 'NotStarted'
            CaptureCount = 0
            ReportPaths = @()
        }
    }
    $reportsRoot = Join-Path $root 'reports'
    if (-not (Test-Path -LiteralPath $reportsRoot -PathType Container)) {
        $null = New-Item -ItemType Directory -Path $reportsRoot -Force -ErrorAction Stop
    }
    if ((Get-Item -LiteralPath $reportsRoot -ErrorAction Stop).Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
        throw [System.IO.InvalidDataException]::new('Deep Dive reports directory cannot be a symbolic link or reparse point.')
    }

    $reportNames = @(
        'deep-dive-perfmon-analysis.json',
        'deep-dive-perfmon-counters.csv',
        'deep-dive-perfmon-analysis.html'
    )
    $candidateRecords = @($VerifiedCanonical.Canonical.Evidence | Where-Object {
            [string]$_.RelativePath -match '^runs/[^/]+/[^/]+/perf/deep-dive/'
        } | Sort-Object RelativePath)
    if ($candidateRecords.Count -eq 0) {
        foreach ($reportName in $reportNames) {
            $stalePath = Join-Path $reportsRoot $reportName
            if (Test-Path -LiteralPath $stalePath -PathType Leaf) {
                if ((Get-Item -LiteralPath $stalePath -ErrorAction Stop).Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
                    throw [System.IO.InvalidDataException]::new("Deep Dive report cannot be a symbolic link: $reportName")
                }
                Remove-Item -LiteralPath $stalePath -Force -ErrorAction Stop
            }
        }
        return [pscustomobject]@{
            Status = 'NotApplicable'
            CaptureCount = 0
            ReportPaths = @()
        }
    }

    $catalogPath = Join-Path $PSScriptRoot '../../../queries/perf/windows-counters.json'
    $catalogSchemaPath = Join-Path $PSScriptRoot '../../../schemas/raw/windows-perf-counters.schema.json'
    if (-not (Test-Path -LiteralPath $catalogPath -PathType Leaf) -or
        (Get-Item -LiteralPath $catalogPath -ErrorAction Stop).Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
        throw [System.IO.FileNotFoundException]::new('Reviewed performance counter catalog is missing or unsafe.')
    }
    if (-not (Test-Json -LiteralPath $catalogPath -SchemaFile $catalogSchemaPath -ErrorAction Stop)) {
        throw [System.IO.InvalidDataException]::new('Reviewed performance counter catalog does not match its schema.')
    }
    $catalog = Read-SsasHealthJson -Path $catalogPath
    Assert-SsasHealthPerfCounterCatalog -Catalog $catalog
    $catalogById = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::Ordinal)
    foreach ($counter in @($catalog.Counters)) {
        $catalogById.Add([string]$counter.CounterId, $counter)
    }

    $manifestByEvidenceId = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::Ordinal)
    foreach ($artifact in @($VerifiedCanonical.Manifest.Artifacts)) {
        $manifestByEvidenceId.Add([string]$artifact.EvidenceId, $artifact)
    }
    $inventoryByServer = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($server in @($VerifiedCanonical.Inventory)) {
        $inventoryByServer.Add([string]$server.ServerId, $server)
    }
    $triageByServer = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($decision in @($Triage.Decisions)) {
        if (-not $triageByServer.TryAdd([string]$decision.ServerId, $decision)) {
            throw [System.IO.InvalidDataException]::new('Deep Dive analysis received duplicate triage decisions.')
        }
    }
    $findingIdsByServer = [System.Collections.Generic.Dictionary[string, System.Collections.Generic.List[string]]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($finding in @($FindingDocument.Findings)) {
        if (-not $findingIdsByServer.ContainsKey([string]$finding.ServerId)) {
            $findingIdsByServer.Add([string]$finding.ServerId, [System.Collections.Generic.List[string]]::new())
        }
        $findingIdsByServer[[string]$finding.ServerId].Add([string]$finding.FindingId)
    }
    $seenCaptureIds = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    $captures = [System.Collections.Generic.List[object]]::new()
    $xeventCaptures = @(Get-SsasHealthDeepDiveXEventCapture -PackageRoot $root -VerifiedCanonical $VerifiedCanonical)

    foreach ($record in $candidateRecords) {
        $relativePath = [string]$record.RelativePath
        if ($relativePath -notmatch '^runs/([^/]+)/([^/]+)/perf/deep-dive/deep-dive-perfmon-([0-9a-f]{32})\.json$') {
            throw [System.IO.InvalidDataException]::new("Deep Dive evidence path does not match the capture contract: $relativePath")
        }
        $pathRunId = [string]$Matches[1]
        $pathServerId = [string]$Matches[2]
        $pathCaptureId = [string]$Matches[3]
        $artifact = $null
        $server = $null
        $decision = $null
        if (-not $manifestByEvidenceId.TryGetValue([string]$record.EvidenceId, [ref]$artifact) -or
            [string]$record.RunId -cne [string]$VerifiedCanonical.Canonical.RunId -or
            [string]$record.RunId -cne $pathRunId -or
            [string]$record.ServerId -cne $pathServerId -or
            [string]$record.RelativePath -cne [string]$artifact.RelativePath -or
            [string]$record.SourceSha256 -cne [string]$artifact.Sha256 -or
            -not $inventoryByServer.TryGetValue($pathServerId, [ref]$server) -or
            [string]$record.InstanceId -cne [string]$server.InstanceId -or
            -not $triageByServer.TryGetValue($pathServerId, [ref]$decision)) {
            throw [System.IO.InvalidDataException]::new("Deep Dive evidence provenance or same-run assessment association is invalid: $relativePath")
        }
        if (-not $seenCaptureIds.Add($pathCaptureId)) {
            throw [System.IO.InvalidDataException]::new("Deep Dive capture ID is duplicated: $pathCaptureId")
        }

        $evidencePath = Get-SsasHealthFullPath -Path (Join-Path $root ($relativePath.Replace('/', [System.IO.Path]::DirectorySeparatorChar)))
        if ((Get-SsasHealthRelativePath -Root $root -Path $evidencePath) -cne $relativePath -or
            -not (Test-Path -LiteralPath $evidencePath -PathType Leaf)) {
            throw [System.IO.InvalidDataException]::new("Deep Dive evidence path is missing or unsafe: $relativePath")
        }
        $evidenceFile = Get-Item -LiteralPath $evidencePath -ErrorAction Stop
        if ($evidenceFile.Attributes -band [System.IO.FileAttributes]::ReparsePoint -or
            $evidenceFile.Length -gt 8388608 -or
            (Get-SsasHealthSha256 -Path $evidencePath) -cne [string]$record.SourceSha256) {
            throw [System.IO.InvalidDataException]::new("Deep Dive evidence failed its file safety, size, or SHA-256 check: $relativePath")
        }
        $rawSchemaPath = Join-Path $PSScriptRoot '../../../schemas/raw/windows-deep-dive-perfmon.schema.json'
        if (-not (Test-Json -LiteralPath $evidencePath -SchemaFile $rawSchemaPath -ErrorAction Stop)) {
            throw [System.IO.InvalidDataException]::new("Deep Dive evidence does not match its schema: $relativePath")
        }
        $capture = Read-SsasHealthJson -Path $evidencePath
        if ((Get-SsasHealthSha256 -Path $evidencePath) -cne [string]$record.SourceSha256) {
            throw [System.IO.InvalidDataException]::new("Deep Dive evidence changed while it was being read: $relativePath")
        }
        if ([string]$capture.RunId -cne $pathRunId -or
            [string]$capture.ServerId -cne $pathServerId -or
            [string]$capture.InstanceId -cne [string]$server.InstanceId -or
            [string]$capture.CaptureId -cne $pathCaptureId -or
            [string]$capture.CollectionMode -cne [string]$artifact.CollectionMode) {
            throw [System.IO.InvalidDataException]::new("Deep Dive capture identity conflicts with its verified package: $relativePath")
        }
        $captureStartedAt = ConvertTo-SsasHealthDeepDiveTimestamp -Value ([string]$capture.StartedAtUtc) -FieldName 'StartedAtUtc'
        $captureEndedAt = ConvertTo-SsasHealthDeepDiveTimestamp -Value ([string]$capture.EndedAtUtc) -FieldName 'EndedAtUtc'
        $collectionMethod = if ($capture.Contains('CollectionMethod') -and
            -not [string]::IsNullOrWhiteSpace([string]$capture.CollectionMethod)) {
            [string]$capture.CollectionMethod
        }
        else {
            'Get-Counter'
        }
        if ($collectionMethod -notin @('Get-Counter', 'Logman')) {
            throw [System.IO.InvalidDataException]::new("Deep Dive collection method is unsupported: $relativePath")
        }
        $expectedMaximumSampleRounds = if ($collectionMethod -ceq 'Logman') {
            [int]($capture.RequestedDurationSeconds / $capture.SampleIntervalSeconds)
        }
        else {
            [int]($capture.RequestedDurationSeconds / $capture.SampleIntervalSeconds) + 1
        }
        if ($captureEndedAt -lt $captureStartedAt -or
            [int]$capture.RequestedDurationSeconds % [int]$capture.SampleIntervalSeconds -ne 0 -or
            [int]$capture.MaximumSampleRounds -ne $expectedMaximumSampleRounds -or
            [int]$capture.SampleRoundCount -gt [int]$capture.MaximumSampleRounds) {
            throw [System.IO.InvalidDataException]::new("Deep Dive capture has invalid duration or sample-round metadata: $relativePath")
        }
        $counterIds = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
        $counterProfile = if ($capture.Contains('CounterProfile') -and
            -not [string]::IsNullOrWhiteSpace([string]$capture.CounterProfile)) {
            [string]$capture.CounterProfile
        }
        else {
            'WindowsBaseline'
        }
        $profileCounters = if ($counterProfile -ceq 'WindowsBaseline') {
            @($catalog.Counters | Where-Object { [string]$_.CounterGroup -ceq 'Windows' })
        }
        elseif ($counterProfile -ceq 'WindowsAndSSAS') {
            @($catalog.Counters)
        }
        else {
            throw [System.IO.InvalidDataException]::new("Deep Dive counter profile is unsupported: $relativePath")
        }
        foreach ($counterEvidence in @($capture.Counters)) {
            if (-not $counterIds.Add([string]$counterEvidence.CounterId) -or
                -not $catalogById.ContainsKey([string]$counterEvidence.CounterId) -or
                [string]$counterEvidence.CounterPath -cne [string]$catalogById[[string]$counterEvidence.CounterId].CounterPath -or
                [string]$counterEvidence.Unit -cne [string]$catalogById[[string]$counterEvidence.CounterId].Unit) {
                throw [System.IO.InvalidDataException]::new("Deep Dive capture contains an unknown or duplicate counter: $relativePath")
            }
        }
        if ($counterIds.Count -ne $profileCounters.Count -or
            @($profileCounters | Where-Object { -not $counterIds.Contains([string]$_.CounterId) }).Count -gt 0) {
            throw [System.IO.InvalidDataException]::new("Deep Dive capture does not contain the complete reviewed counter profile: $relativePath")
        }
        foreach ($sample in @($capture.Samples)) {
            if (-not $counterIds.Contains([string]$sample.CounterId)) {
                throw [System.IO.InvalidDataException]::new("Deep Dive sample references an unknown counter: $relativePath")
            }
        }
        foreach ($failure in @($capture.Failures)) {
            if (-not $counterIds.Contains([string]$failure.CounterId)) {
                throw [System.IO.InvalidDataException]::new("Deep Dive failure references an unknown counter: $relativePath")
            }
        }
        $counterSummaries = foreach ($counter in $profileCounters) {
            Get-SsasHealthDeepDiveCounterSummary `
                -Capture $capture `
                -Counter $counter `
                -CaptureStartedAt $captureStartedAt `
                -CaptureEndedAt $captureEndedAt
        }
        $successfulCounterCount = @($counterSummaries | Where-Object Status -eq 'Succeeded').Count
        $failedCounterCount = @($counterSummaries | Where-Object Status -eq 'Failed').Count
        $expectedCaptureStatus = if ($successfulCounterCount -eq $counterSummaries.Count) {
            'Succeeded'
        }
        elseif ($failedCounterCount -eq $counterSummaries.Count) {
            'Failed'
        }
        else {
            'Partial'
        }
        if ([string]$capture.Status -cne $expectedCaptureStatus) {
            throw [System.IO.InvalidDataException]::new("Deep Dive capture status conflicts with its counter results: $relativePath")
        }

        $relatedFindingIds = [System.Collections.Generic.List[string]]::new()
        if ($findingIdsByServer.ContainsKey($pathServerId)) {
            foreach ($findingId in @($findingIdsByServer[$pathServerId].ToArray() | Sort-Object -Unique)) {
                $relatedFindingIds.Add([string]$findingId)
            }
        }
        $relatedEvents = @(
            foreach ($xevent in $xeventCaptures) {
                if ([string]$xevent.ServerId -cne $pathServerId) { continue }
                $matchingEvents = @($xevent.Events | Where-Object { $_ -ge $captureStartedAt -and $_ -le $captureEndedAt })
                [ordered]@{
                    EvidenceId = $xevent.EvidenceId
                    SourceSha256 = $xevent.SourceSha256
                    Engine = $xevent.Engine
                    CaptureStatus = $xevent.Status
                    StartedAtUtc = $xevent.Start.ToUniversalTime().ToString('o')
                    EndedAtUtc = $xevent.End.ToUniversalTime().ToString('o')
                    CaptureWindowsOverlap = ($xevent.Start -le $captureEndedAt -and $xevent.End -ge $captureStartedAt)
                    ObservedEventCount = @($xevent.Events).Count
                    EventsInPerfMonWindow = $matchingEvents.Count
                    RejectedEventCount = $xevent.RejectedEventCount
                    Truncated = $xevent.Truncated
                    BufferDroppedEventCount = $xevent.BufferDroppedEventCount
                    BufferTruncated = $xevent.BufferTruncated
                }
            }
        )
        $captures.Add([ordered]@{
                EvidenceId = [string]$record.EvidenceId
                SourceSha256 = [string]$record.SourceSha256
                CaptureId = $pathCaptureId
                ServerId = $pathServerId
                StartedAtUtc = $captureStartedAt.ToUniversalTime().ToString('o')
                EndedAtUtc = $captureEndedAt.ToUniversalTime().ToString('o')
                RequestedDurationSeconds = [int]$capture.RequestedDurationSeconds
                SampleIntervalSeconds = [int]$capture.SampleIntervalSeconds
                SampleRoundCount = [int]$capture.SampleRoundCount
                CaptureStatus = [string]$capture.Status
                TriageStatus = [string]$decision.Status
                CorrelationType = 'SameServerSameRunNonCausal'
                RelatedFindingIds = @($relatedFindingIds.ToArray())
                XEventAssociations = $relatedEvents
                CounterSummaries = @($counterSummaries)
            })
    }

    $report = [ordered]@{
        ReportSchemaVersion = '1.0.0'
        RunId = [string]$VerifiedCanonical.Canonical.RunId
        Scope = 'DescriptiveOnly'
        Interpretation = 'Descriptive statistics only; no thresholds, diagnosis, or health conclusion are applied.'
        CorrelationPolicy = 'Same server and run association only; correlation is not causal.'
        EventCorrelationPolicy = 'Timestamp overlap is inclusive and non-causal; clocks may differ and missing or partial captures do not prove absence.'
        CaptureCount = $captures.Count
        Captures = @($captures.ToArray())
    }
    $reportPath = Join-Path $reportsRoot $reportNames[0]
    $csvPath = Join-Path $reportsRoot $reportNames[1]
    $htmlPath = Join-Path $reportsRoot $reportNames[2]
    $schemaPath = Join-Path $PSScriptRoot '../../../schemas/reports/deep-dive-perfmon-analysis.schema.json'
    $temporaryPaths = @(
        (Join-Path $reportsRoot ".$([guid]::NewGuid().ToString('N')).json.tmp"),
        (Join-Path $reportsRoot ".$([guid]::NewGuid().ToString('N')).csv.tmp"),
        (Join-Path $reportsRoot ".$([guid]::NewGuid().ToString('N')).html.tmp")
    )
    $outputPaths = @($reportPath, $csvPath, $htmlPath)
    try {
        $json = ConvertTo-Json -InputObject $report -Depth 100
        $jsonWithNewLine = $json + [Environment]::NewLine
        $jsonBytes = [System.Text.Encoding]::UTF8.GetByteCount($jsonWithNewLine)
        if ($jsonBytes -gt 8388608) {
            throw [System.IO.InvalidDataException]::new('Deep Dive analysis JSON exceeds the 8 MiB report limit.')
        }
        [System.IO.File]::WriteAllText($temporaryPaths[0], $jsonWithNewLine, [System.Text.UTF8Encoding]::new($false))
        if (-not (Test-Json -LiteralPath $temporaryPaths[0] -SchemaFile $schemaPath -ErrorAction Stop)) {
            throw [System.IO.InvalidDataException]::new('Generated Deep Dive analysis report does not match its schema.')
        }

        $csvRows = foreach ($captureSummary in $captures) {
            foreach ($counterSummary in $captureSummary.CounterSummaries) {
                [pscustomobject]@{
                    RunId = ConvertTo-SsasHealthSafeComparisonCsvText -Value $report.RunId
                    ServerId = ConvertTo-SsasHealthSafeComparisonCsvText -Value $captureSummary.ServerId
                    CaptureId = $captureSummary.CaptureId
                    EvidenceId = $captureSummary.EvidenceId
                    CounterId = $counterSummary.CounterId
                    Unit = $counterSummary.Unit
                    CaptureStatus = $captureSummary.CaptureStatus
                    CounterStatus = $counterSummary.Status
                    TriageStatus = $captureSummary.TriageStatus
                    RelatedFindingIds = @($captureSummary.RelatedFindingIds) -join ';'
                    ExpectedSampleRounds = $counterSummary.ExpectedSampleRounds
                    SuccessfulSampleRounds = $counterSummary.SuccessfulSampleRounds
                    MissingSampleRounds = $counterSummary.MissingSampleRounds
                    ErrorCount = $counterSummary.ErrorCount
                    ObservationCount = $counterSummary.ObservationCount
                    DistinctInstanceCount = $counterSummary.DistinctInstanceCount
                    Minimum = $counterSummary.Minimum
                    Median = $counterSummary.Median
                    Mean = $counterSummary.Mean
                    Maximum = $counterSummary.Maximum
                    FirstSampleUtc = $counterSummary.FirstSampleUtc
                    LastSampleUtc = $counterSummary.LastSampleUtc
                }
            }
        }
        $csvRows | Export-Csv -LiteralPath $temporaryPaths[1] -Encoding utf8 -ErrorAction Stop
        if ((Get-Item -LiteralPath $temporaryPaths[1] -ErrorAction Stop).Length -gt 8388608) {
            throw [System.IO.InvalidDataException]::new('Deep Dive analysis CSV exceeds the 8 MiB report limit.')
        }

        $htmlRows = foreach ($captureSummary in $captures) {
            foreach ($counterSummary in $captureSummary.CounterSummaries) {
                $cells = @(
                    $captureSummary.ServerId, $captureSummary.CaptureId, $counterSummary.CounterId,
                    $counterSummary.Unit, $counterSummary.Status, $captureSummary.TriageStatus,
                    (@($captureSummary.RelatedFindingIds) -join ', '), $counterSummary.ObservationCount,
                    $counterSummary.Minimum, $counterSummary.Median, $counterSummary.Mean, $counterSummary.Maximum,
                    $counterSummary.MissingSampleRounds, $counterSummary.ErrorCount
                ) | ForEach-Object { [System.Net.WebUtility]::HtmlEncode([string]$_) }
                "<tr><td>$($cells -join '</td><td>')</td></tr>"
            }
        }
        $encodedRunId = [System.Net.WebUtility]::HtmlEncode([string]$report.RunId)
        $html = @"
<!doctype html>
<html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
<title>Deep Dive PerfMon analysis $encodedRunId</title>
<style>body{font:15px system-ui,sans-serif;max-width:1400px;margin:2rem auto;padding:0 1rem;color:#17212b}table{border-collapse:collapse;width:100%}th,td{border:1px solid #ccd4dc;padding:.45rem;text-align:left}th{background:#edf2f7}.notice{padding:1rem;background:#fff4d6}</style></head>
<body><h1>Deep Dive PerfMon analysis</h1><p>Run: $encodedRunId; captures: $($captures.Count)</p>
<p class="notice">Descriptive statistics only. No thresholds, diagnosis, or health conclusion is applied; same-server references are non-causal. Instance names and raw error details are omitted. XEvents timestamp associations are available in JSON; clock skew and missing or partial captures limit interpretation.</p>
<table><thead><tr><th>Server</th><th>Capture</th><th>Counter</th><th>Unit</th><th>Counter status</th><th>Same-run triage</th><th>Related finding IDs</th><th>Observations</th><th>Minimum</th><th>Median</th><th>Mean</th><th>Maximum</th><th>Missing rounds</th><th>Errors</th></tr></thead><tbody>$($htmlRows -join "`n")</tbody></table>
</body></html>
"@
        if ([System.Text.Encoding]::UTF8.GetByteCount($html) -gt 8388608) {
            throw [System.IO.InvalidDataException]::new('Deep Dive analysis HTML exceeds the 8 MiB report limit.')
        }
        [System.IO.File]::WriteAllText($temporaryPaths[2], $html, [System.Text.UTF8Encoding]::new($false))
        foreach ($outputPath in $outputPaths) {
            if (Test-Path -LiteralPath $outputPath -PathType Leaf) {
                if ((Get-Item -LiteralPath $outputPath -ErrorAction Stop).Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
                    throw [System.IO.InvalidDataException]::new("Deep Dive report cannot be a symbolic link: $([System.IO.Path]::GetFileName($outputPath))")
                }
            }
        }
        for ($index = 0; $index -lt $outputPaths.Count; $index++) {
            [System.IO.File]::Move($temporaryPaths[$index], $outputPaths[$index], $true)
        }
    }
    finally {
        foreach ($temporaryPath in $temporaryPaths) {
            if (Test-Path -LiteralPath $temporaryPath -PathType Leaf) {
                Remove-Item -LiteralPath $temporaryPath -Force -ErrorAction Stop
            }
        }
    }

    [pscustomobject]@{
        Status = 'Succeeded'
        CaptureCount = $captures.Count
        ReportPaths = $outputPaths
    }
}
