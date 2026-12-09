function Get-SsasHealthWindowsDeepDivePerfMonEvidence {
    <#
    .SYNOPSIS
    Collects bounded, allowlisted Windows performance counter time-series evidence.

    .DESCRIPTION
    Requires explicit Deep Dive approval and ShouldProcess confirmation. Sampling
    is limited to the reviewed counter catalog, a maximum five-minute window, and
    a bounded output size. Cancellation is observed between synchronous counter
    reads and during sample interval waits. Logman mode is local-host-only and
    converts its temporary BLG through relog to CSV before publishing sanitized JSON.

    .OUTPUTS
    PSCustomObject describing bounded capture status and output path.

    .NOTES
    Separate lab approval is mandatory. Cancellation/size errors prevent
    publication; cancellation cannot interrupt a running Get-Counter request.

    .PARAMETER ApproveDeepDive
    Explicitly approves this bounded Deep Dive capture.

    .PARAMETER CaptureMethod
    Chooses Get-Counter sampling or a bounded local logman collector set.

    .PARAMETER IncludeSSASCounters
    Adds the fixed SSAS counter groups to Get-Counter collection.

    .PARAMETER PerfMonInstanceName
    Local SSAS instance name used only to build approved counter paths; it is not persisted.

    .PARAMETER CancellationToken
    Optional token checked between counter reads and during interval waits.

    .PARAMETER OperationalOutputRoot
    Optional access-controlled directory outside the evidence package that receives execution tracking.

    .PARAMETER TrackingScope
    Execution scope supplied by a parent operation; omit when invoking the command directly.

    .EXAMPLE
    Get-SsasHealthWindowsDeepDivePerfMonEvidence -ComputerName synthetic.example.invalid -ServerId SYN-01 -InstanceId instance-0001 -RunId pilot-001 -OutputRoot .\EvidencePack -ApproveDeepDive -DurationSeconds 30 -SampleIntervalSeconds 1 -WhatIf
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
    param(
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
        [switch] $ApproveDeepDive,
        [ValidateSet('DeepDive', 'ShortDiagnostic')]
        [string] $SamplingProfile = 'DeepDive',
        [ValidateSet('Get-Counter', 'Logman')]
        [string] $CaptureMethod = 'Get-Counter',
        [switch] $IncludeSSASCounters,
        [ValidatePattern('^[A-Za-z0-9][A-Za-z0-9._$-]{0,62}$')]
        [string] $PerfMonInstanceName,
        [ValidateRange(2, 3600)]
        [int] $DurationSeconds = 30,
        [ValidateRange(1, 60)]
        [int] $SampleIntervalSeconds = 1,
        [ValidateRange(65536, 8388608)]
        [int] $MaximumOutputBytes = 1048576,
        [System.Threading.CancellationToken] $CancellationToken = [System.Threading.CancellationToken]::None,
        [string] $OperationalOutputRoot,
        [object] $TrackingScope
    )

    $tracked = Invoke-SsasHealthTrackedCommand -Command $MyInvocation.MyCommand -BoundParameters $PSBoundParameters -Specification @{
        OperationCode = 'Collect.DeepDivePerfMon'
        Name = 'Deep Dive PerfMon capture'
        Placement = 'ServerCollection'
        Mandatory = $false
        ServerIdParameter = 'ServerId'
        InstanceIdParameter = 'InstanceId'
        RunIdParameter = 'RunId'
        EvidenceRootParameter = 'OutputRoot'
        TargetParameters = @{ HostName = 'ComputerName' }
    }
    if ($tracked.Handled) { return $tracked.Output }
    $operation = Get-SsasHealthExecutionSelf -Scope $TrackingScope -Command $MyInvocation.MyCommand

    $resolvedProfile = Read-SsasHealthPerformanceProfile -Name $SamplingProfile
    if (-not $PSBoundParameters.ContainsKey('DurationSeconds')) { $DurationSeconds = [int]$resolvedProfile.DurationSeconds }
    if (-not $PSBoundParameters.ContainsKey('SampleIntervalSeconds')) { $SampleIntervalSeconds = [int]$resolvedProfile.SampleIntervalSeconds }
    if (-not $PSBoundParameters.ContainsKey('MaximumOutputBytes')) { $MaximumOutputBytes = [int]$resolvedProfile.MaximumOutputBytes }
    $includeSsasCounters = $IncludeSSASCounters -or $CaptureMethod -ceq 'Logman'
    if ($includeSsasCounters -and [string]::IsNullOrWhiteSpace($PerfMonInstanceName)) {
        throw [System.ArgumentException]::new('PerfMonInstanceName is required when collecting SSAS counters.')
    }
    $InstanceId = ConvertTo-SsasHealthOpaqueInstanceId -InstanceId $InstanceId
    if ($DurationSeconds % $SampleIntervalSeconds -ne 0) {
        throw [System.ArgumentException]::new('DurationSeconds must be evenly divisible by SampleIntervalSeconds.')
    }

    $root = Get-SsasHealthFullPath -Path $OutputRoot
    if (-not (Test-Path -LiteralPath $root -PathType Container)) {
        throw [System.IO.DirectoryNotFoundException]::new("Evidence staging directory does not exist: $root")
    }
    if ((Get-Item -LiteralPath $root -ErrorAction Stop).Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
        throw [System.IO.InvalidDataException]::new('Evidence staging directory cannot be a symbolic link or reparse point.')
    }

    $packagePath = Join-Path $root 'package.json'
    $manifestPath = Join-Path $root 'manifest.json'
    $inventoryPath = Join-Path $root 'inventory.csv'
    foreach ($inputPath in @($packagePath, $inventoryPath)) {
        if (-not (Test-Path -LiteralPath $inputPath -PathType Leaf)) {
            throw [System.IO.FileNotFoundException]::new("Required direct package input is missing: $([System.IO.Path]::GetFileName($inputPath))")
        }
        if ((Get-Item -LiteralPath $inputPath -ErrorAction Stop).Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
            throw [System.IO.InvalidDataException]::new("Direct package input cannot be a symbolic link or reparse point: $([System.IO.Path]::GetFileName($inputPath))")
        }
    }
    if (Test-Path -LiteralPath $manifestPath) {
        throw [System.IO.InvalidDataException]::new('Deep Dive evidence must be added before the Direct package is sealed.')
    }

    $package = Read-SsasHealthJson -Path $packagePath
    if ([string]$package.PackageSchemaVersion -cne '1.0.0' -or
        [string]$package.RunId -cne $RunId -or
        [string]$package.CollectionMode -cne 'Direct') {
        throw [System.IO.InvalidDataException]::new('Deep Dive capture requires matching Direct package metadata.')
    }
    $inventory = Read-SsasHealthInventory -Path $inventoryPath
    $inventoryServer = @($inventory | Where-Object { [string]$_.ServerId -ceq $ServerId })
    if ($inventoryServer.Count -ne 1 -or [string]$inventoryServer[0].InstanceId -cne $InstanceId) {
        throw [System.IO.InvalidDataException]::new('Deep Dive server and instance identifiers must match one inventory row.')
    }

    $catalogPath = Join-Path $PSScriptRoot '../../../queries/perf/windows-counters.json'
    $catalogSchemaPath = Join-Path $PSScriptRoot '../../../schemas/raw/windows-perf-counters.schema.json'
    if (-not (Test-Path -LiteralPath $catalogPath -PathType Leaf) -or
        (Get-Item -LiteralPath $catalogPath -ErrorAction Stop).Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
        throw [System.IO.FileNotFoundException]::new("Reviewed performance counter catalog is missing or unsafe: $catalogPath")
    }
    if (-not (Test-Json -LiteralPath $catalogPath -SchemaFile $catalogSchemaPath -ErrorAction Stop)) {
        throw [System.IO.InvalidDataException]::new('Performance counter catalog does not match its schema.')
    }
    $catalog = Read-SsasHealthJson -Path $catalogPath
    Assert-SsasHealthPerfCounterCatalog -Catalog $catalog
    $counterProfile = if ($includeSsasCounters) { 'WindowsAndSSAS' } else { 'WindowsBaseline' }
    $counterDefinitions = if ($includeSsasCounters) {
        @($catalog.Counters)
    }
    else {
        @($catalog.Counters | Where-Object { [string]$_.CounterGroup -ceq 'Windows' })
    }

    $captureId = [guid]::NewGuid().ToString('N')
    $relativeDirectory = "runs/$RunId/$ServerId/perf/deep-dive"
    $outputDirectory = Join-Path $root $relativeDirectory
    $outputPath = Join-Path $outputDirectory "deep-dive-perfmon-$captureId.json"
    $temporaryPath = Join-Path $outputDirectory ".$captureId.tmp"
    $currentPath = $root
    foreach ($segment in @('runs', $RunId, $ServerId, 'perf', 'deep-dive')) {
        $currentPath = Join-Path $currentPath $segment
        if (Test-Path -LiteralPath $currentPath) {
            $item = Get-Item -LiteralPath $currentPath -ErrorAction Stop
            if ($item -isnot [System.IO.DirectoryInfo] -or $item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
                throw [System.IO.InvalidDataException]::new('Deep Dive output path contains a non-directory or reparse point.')
            }
        }
    }
    if (Test-Path -LiteralPath $outputPath) {
        throw [System.IO.IOException]::new('Deep Dive capture output already exists; refusing to overwrite it.')
    }

    if (-not $ApproveDeepDive -and -not $WhatIfPreference) {
        throw [System.InvalidOperationException]::new('Pass -ApproveDeepDive to authorize Deep Dive sampling.')
    }
    if (-not $PSCmdlet.ShouldProcess($ComputerName, "Collect bounded Deep Dive PerfMon evidence for $ServerId")) {
        return [pscustomobject]@{
            Status = 'NotCollected'
            RunId = $RunId
            ServerId = $ServerId
            InstanceId = $InstanceId
            CaptureId = $captureId
            OutputPath = $outputPath
            SampleCount = 0
            CollectionMethod = $CaptureMethod
            Profile = $SamplingProfile
            CounterProfile = $counterProfile
        }
    }

    if ($CaptureMethod -ceq 'Get-Counter' -and -not (Get-Command -Name Get-Counter -ErrorAction SilentlyContinue)) {
        throw [System.InvalidOperationException]::new('Get-Counter is unavailable on this system.')
    }

    $shortComputerName = ($ComputerName -split '\.', 2)[0]
    $isLocal = $ComputerName -in @('.', 'localhost', '127.0.0.1', $env:COMPUTERNAME) -or
        $shortComputerName -ieq $env:COMPUTERNAME
    if ($CaptureMethod -ceq 'Logman' -and -not $isLocal) {
        throw [System.ArgumentException]::new('Logman capture runs on the collector host; ComputerName must identify this host.')
    }
    $maximumSampleRounds = [int]($DurationSeconds / $SampleIntervalSeconds)
    if ($CaptureMethod -ceq 'Get-Counter') {
        $maximumSampleRounds++
    }
    $samples = [System.Collections.Generic.List[object]]::new()
    $failures = [System.Collections.Generic.List[object]]::new()
    $successRoundsByCounter = [System.Collections.Generic.Dictionary[string, int]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $failureCountByCounter = [System.Collections.Generic.Dictionary[string, int]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $lastTimestampByInstance = [System.Collections.Generic.Dictionary[string, DateTime]]::new([System.StringComparer]::Ordinal)
    foreach ($counter in $counterDefinitions) {
        $successRoundsByCounter.Add([string]$counter.CounterId, 0)
        $failureCountByCounter.Add([string]$counter.CounterId, 0)
    }

    $startedAtUtc = [DateTime]::UtcNow
    $clock = [System.Diagnostics.Stopwatch]::StartNew()
    $sampleRoundCount = 0
    if ($CaptureMethod -ceq 'Logman') {
        $logmanStep = Enter-SsasHealthExecutionOperation -TrackingScope $operation `
            -OperationCode 'Collect.DeepDivePerfMon.Logman' -Name 'Capture and convert owned logman collector set'
        try {
            $logmanResult = Invoke-SsasHealthPerfMonLogmanCapture `
                -CounterDefinitions $counterDefinitions `
                -InstanceName $PerfMonInstanceName `
                -DurationSeconds $DurationSeconds `
                -SampleIntervalSeconds $SampleIntervalSeconds `
                -CancellationToken $CancellationToken
            $sampleRoundCount = [int]$logmanResult.SampleRoundCount
            $startedAtUtc = [DateTime]::Parse(
                [string]$logmanResult.StartedAtUtc,
                [System.Globalization.CultureInfo]::InvariantCulture,
                [System.Globalization.DateTimeStyles]::RoundtripKind
            ).ToUniversalTime()
            $endedAtUtc = [DateTime]::Parse(
                [string]$logmanResult.EndedAtUtc,
                [System.Globalization.CultureInfo]::InvariantCulture,
                [System.Globalization.DateTimeStyles]::RoundtripKind
            ).ToUniversalTime()
            foreach ($sample in @($logmanResult.Samples)) {
                $samples.Add($sample)
                $successRoundsByCounter[[string]$sample.CounterId]++
            }
            foreach ($failure in @($logmanResult.Failures)) {
                $failures.Add($failure)
                $failureCountByCounter[[string]$failure.CounterId]++
            }
            Write-SsasHealthExecutionProgress -Operation $logmanStep -Completed $sampleRoundCount `
                -Total $maximumSampleRounds -Unit 'Sample rounds' -Force
            $logmanStatus = if ($failures.Count -eq 0 -and $sampleRoundCount -eq $maximumSampleRounds) {
                'Succeeded'
            }
            else {
                'Partial'
            }
            Complete-SsasHealthExecutionOperation -Operation $logmanStep -Status $logmanStatus
        }
        catch {
            Write-SsasHealthExecutionFailure -Operation $logmanStep -ErrorRecord $_
            throw
        }
    }
    else {
        $sampleStep = Enter-SsasHealthExecutionOperation -TrackingScope $operation -OperationCode 'Collect.DeepDivePerfMon.Sampling' -Name 'Sample counters'
        for ($sampleIndex = 0; $sampleIndex -lt $maximumSampleRounds; $sampleIndex++) {
            $CancellationToken.ThrowIfCancellationRequested()
            if ($sampleIndex -gt 0) {
                $targetMilliseconds = $sampleIndex * $SampleIntervalSeconds * 1000
                $remainingMilliseconds = [int][Math]::Max(0, [Math]::Ceiling($targetMilliseconds - $clock.Elapsed.TotalMilliseconds))
                if ($remainingMilliseconds -gt 0) {
                    Wait-SsasHealthDeepDiveInterval -Milliseconds $remainingMilliseconds -CancellationToken $CancellationToken
                }
            }
            if ($clock.Elapsed.TotalSeconds -gt $DurationSeconds) {
                break
            }

            Write-SsasHealthExecutionProgress -Operation $sampleStep -Completed $sampleRoundCount -Total $maximumSampleRounds -Unit 'Sample rounds'
            $sampleRoundCount++
            foreach ($counter in $counterDefinitions) {
                $CancellationToken.ThrowIfCancellationRequested()
                $roundSamples = [System.Collections.Generic.List[object]]::new()
                $roundTimestamps = [System.Collections.Generic.Dictionary[string, DateTime]]::new([System.StringComparer]::Ordinal)
                try {
                    $parameters = @{
                        Counter = Get-SsasHealthPerfMonCounterPath -Counter $counter -InstanceName $PerfMonInstanceName
                        ErrorAction = 'Stop'
                    }
                    if (-not $isLocal) {
                        $parameters.ComputerName = $ComputerName
                    }
                    $response = Get-Counter @parameters
                    $counterSampleItems = @($response.CounterSamples)
                    if ($counterSampleItems.Count -eq 0 -or $counterSampleItems.Count -gt 16) {
                        throw [System.IO.InvalidDataException]::new('Counter returned an empty or excessive set of instances.')
                    }
                    foreach ($counterSample in $counterSampleItems) {
                        $instanceName = if ([string]::IsNullOrWhiteSpace([string]$counterSample.InstanceName)) {
                            $null
                        }
                        else {
                            [string]$counterSample.InstanceName
                        }
                        if ($counterSample.Timestamp -isnot [DateTime]) {
                            throw [System.IO.InvalidDataException]::new('Counter returned an invalid timestamp.')
                        }
                        $timestamp = ([DateTime]$counterSample.Timestamp).ToUniversalTime()
                        $value = [double]$counterSample.CookedValue
                        if (-not [double]::IsFinite($value) -or $value -lt 0) {
                            throw [System.IO.InvalidDataException]::new('Counter returned an invalid value.')
                        }
                        if ($null -ne $instanceName -and $instanceName.Length -gt 256) {
                            throw [System.IO.InvalidDataException]::new('Counter returned an excessive instance name.')
                        }
                        $instanceKey = "$($counter.CounterId)|$instanceName"
                        $sampleWindowSeconds = $null
                        $previousTimestamp = [DateTime]::MinValue
                        if ($lastTimestampByInstance.TryGetValue($instanceKey, [ref]$previousTimestamp)) {
                            $sampleWindowSeconds = ($timestamp - $previousTimestamp).TotalSeconds
                            if ($sampleWindowSeconds -le 0) {
                                throw [System.IO.InvalidDataException]::new('Counter returned a non-increasing timestamp.')
                            }
                        }
                        $roundSamples.Add([ordered]@{
                            CounterId = [string]$counter.CounterId
                            SampleIndex = $sampleIndex
                            TimestampUtc = $timestamp.ToString('o')
                            SampleWindowSeconds = $sampleWindowSeconds
                            InstanceName = $null
                            Value = $value
                            Unit = [string]$counter.Unit
                        })
                        $roundTimestamps[$instanceKey] = $timestamp
                    }
                    foreach ($sample in $roundSamples) {
                        $samples.Add($sample)
                    }
                    foreach ($key in $roundTimestamps.Keys) {
                        $lastTimestampByInstance[$key] = $roundTimestamps[$key]
                    }
                    $successRoundsByCounter[[string]$counter.CounterId]++
                }
                catch [System.OperationCanceledException] {
                    throw
                }
                catch {
                    $failureCountByCounter[[string]$counter.CounterId]++
                    $failures.Add([ordered]@{
                        CounterId = [string]$counter.CounterId
                        SampleIndex = $sampleIndex
                        ErrorCode = $_.Exception.GetType().FullName
                    })
                }
            }
        }
        Complete-SsasHealthExecutionOperation -Operation $sampleStep -Status Succeeded
    }
    $clock.Stop()
    if ($CaptureMethod -ceq 'Get-Counter') {
        $endedAtUtc = [DateTime]::UtcNow
        Write-SsasHealthExecutionProgress -Operation $sampleStep -Completed $sampleRoundCount -Total $maximumSampleRounds -Unit 'Sample rounds' -Force
    }
    $CancellationToken.ThrowIfCancellationRequested()

    $counterResults = foreach ($counter in $counterDefinitions) {
        $successfulRounds = $successRoundsByCounter[[string]$counter.CounterId]
        $errorCount = $failureCountByCounter[[string]$counter.CounterId]
        $counterStatus = if ($successfulRounds -eq 0) {
            'Failed'
        }
        elseif ($successfulRounds -eq $maximumSampleRounds -and $errorCount -eq 0) {
            'Succeeded'
        }
        else {
            'Partial'
        }
        [ordered]@{
            CounterId = [string]$counter.CounterId
            CounterPath = [string]$counter.CounterPath
            Unit = [string]$counter.Unit
            Status = $counterStatus
            ExpectedSampleRounds = $maximumSampleRounds
            SuccessfulSampleRounds = $successfulRounds
            ErrorCount = $errorCount
        }
    }
    $successfulCounterCount = @($counterResults | Where-Object Status -eq 'Succeeded').Count
    $failedCounterCount = @($counterResults | Where-Object Status -eq 'Failed').Count
    $status = if ($successfulCounterCount -eq $counterResults.Count) {
        'Succeeded'
    }
    elseif ($failedCounterCount -eq $counterResults.Count) {
        'Failed'
    }
    else {
        'Partial'
    }
    $evidence = [ordered]@{
        SchemaVersion = '1.2.0'
        RunId = $RunId
        ServerId = $ServerId
        InstanceId = $InstanceId
        CollectionMode = 'Direct'
        CaptureId = $captureId
        CollectorName = 'Get-SsasHealthWindowsDeepDivePerfMonEvidence'
        CollectionMethod = $CaptureMethod
        CounterProfile = $counterProfile
        Profile = $SamplingProfile
        StartedAtUtc = $startedAtUtc.ToString('o')
        EndedAtUtc = $endedAtUtc.ToString('o')
        RequestedDurationSeconds = $DurationSeconds
        SampleIntervalSeconds = $SampleIntervalSeconds
        MaximumSampleRounds = $maximumSampleRounds
        SampleRoundCount = $sampleRoundCount
        Status = $status
        Counters = @($counterResults)
        Samples = @($samples.ToArray())
        Failures = @($failures.ToArray())
    }
    $json = ConvertTo-Json -InputObject $evidence -Depth 100
    $jsonBytes = [System.Text.Encoding]::UTF8.GetByteCount($json)
    if ($jsonBytes -gt $MaximumOutputBytes) {
        throw [System.IO.InvalidDataException]::new("Deep Dive evidence exceeds MaximumOutputBytes ($MaximumOutputBytes).")
    }

    $schemaPath = Join-Path $PSScriptRoot '../../../schemas/raw/windows-deep-dive-perfmon.schema.json'
    $publishStep = Enter-SsasHealthExecutionOperation -TrackingScope $operation -OperationCode 'Collect.DeepDivePerfMon.Publish' -Name 'Validate and publish capture'
    $CancellationToken.ThrowIfCancellationRequested()
    $null = New-Item -ItemType Directory -Path $outputDirectory -Force -ErrorAction Stop
    try {
        $currentPath = $root
        foreach ($segment in @('runs', $RunId, $ServerId, 'perf', 'deep-dive')) {
            $currentPath = Join-Path $currentPath $segment
            $outputDirectoryItem = Get-Item -LiteralPath $currentPath -ErrorAction Stop
            if ($outputDirectoryItem -isnot [System.IO.DirectoryInfo] -or
                $outputDirectoryItem.Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
                throw [System.IO.InvalidDataException]::new('Deep Dive output path contains a non-directory or reparse point.')
            }
        }
        if (Test-Path -LiteralPath $outputPath) {
            throw [System.IO.IOException]::new('Deep Dive capture output already exists; refusing to overwrite it.')
        }
        [System.IO.File]::WriteAllText($temporaryPath, $json, [System.Text.UTF8Encoding]::new($false))
        if (-not (Test-Json -LiteralPath $temporaryPath -SchemaFile $schemaPath -ErrorAction Stop)) {
            throw [System.IO.InvalidDataException]::new('Deep Dive PerfMon evidence does not match its schema.')
        }
        $CancellationToken.ThrowIfCancellationRequested()
        [System.IO.File]::Move($temporaryPath, $outputPath)
    }
    finally {
        if (Test-Path -LiteralPath $temporaryPath -PathType Leaf) {
            Remove-Item -LiteralPath $temporaryPath -Force -ErrorAction Stop
        }
    }
    Complete-SsasHealthExecutionOperation -Operation $publishStep -Status Succeeded

    [pscustomobject]@{
        CollectorName = [string]$evidence.CollectorName
        CaptureId = $captureId
        RunId = $RunId
        ServerId = $ServerId
        InstanceId = $InstanceId
        Status = $status
        DurationSeconds = [Math]::Round($clock.Elapsed.TotalSeconds, 3)
        SampleRoundCount = $sampleRoundCount
        SampleCount = $samples.Count
        FailureCount = $failures.Count
        OutputBytes = $jsonBytes
        EvidencePath = $outputPath
        OutputPath = $outputDirectory
    }
}
