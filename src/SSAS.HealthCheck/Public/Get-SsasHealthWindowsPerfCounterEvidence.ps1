function Get-SsasHealthWindowsPerfCounterEvidence {
    <#
    .SYNOPSIS
    Collects a configured read-only Windows performance counter time series.

    .DESCRIPTION
    Samples processor, memory, system queue and physical disk counters using
    the reviewed profile or explicit duration/interval overrides. The complete
    returned series is retained. Counters are collected sequentially; the
    requested duration applies to each counter, not to the total command.
    Counter paths are fixed and validated against the reviewed catalog. Individual
    counter failures are recorded without suppressing other counter results.

    .OUTPUTS
    PSCustomObject with aggregate status, counter outcomes and sample metadata.

    .NOTES
    Remote reads use the current identity; English counter paths may be
    unavailable on other locales. Raw instance names are never persisted.

    .PARAMETER ComputerName
    Explicit local target or approved remote Windows computer name.

    .PARAMETER ServerId
    Stable inventory identifier used for the evidence path.

    .PARAMETER InstanceId
    Stable SSAS instance identifier associated with this host evidence.

    .PARAMETER RunId
    Run identifier used for the evidence path.

    .PARAMETER OutputRoot
    Evidence package root. Evidence is written under runs/<RunId>/<ServerId>/perf.

    .PARAMETER OperationalOutputRoot
    Optional access-controlled directory outside the evidence package that receives execution tracking.

    .PARAMETER TrackingScope
    Execution scope supplied by a parent operation; omit when invoking the command directly.

    .EXAMPLE
    Get-SsasHealthWindowsPerfCounterEvidence -ComputerName . -ServerId SYN-01 -InstanceId SYN-01\TABULAR -RunId pilot-001 -OutputRoot .\EvidencePack -WhatIf
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Low')]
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
        [string] $SamplingProfile = 'Baseline',
        [ValidateRange(2, 3600)] [int] $DurationSeconds,
        [ValidateRange(1, 60)] [int] $SampleIntervalSeconds,
        [string] $OperationalOutputRoot,
        [object] $TrackingScope
    )

    $tracked = Invoke-SsasHealthTrackedCommand -Command $MyInvocation.MyCommand -BoundParameters $PSBoundParameters -Specification @{
        OperationCode = 'Collect.PerfCounters'
        Name = 'Performance counter collection'
        Placement = 'ServerCollection'
        ServerIdParameter = 'ServerId'
        InstanceIdParameter = 'InstanceId'
        RunIdParameter = 'RunId'
        EvidenceRootParameter = 'OutputRoot'
        TargetParameters = @{ HostName = 'ComputerName' }
    }
    if ($tracked.Handled) { return $tracked.Output }
    $operation = Get-SsasHealthExecutionSelf -Scope $TrackingScope -Command $MyInvocation.MyCommand

    $InstanceId = ConvertTo-SsasHealthOpaqueInstanceId -InstanceId $InstanceId
    $catalogPath = Join-Path $PSScriptRoot '../../../queries/perf/windows-counters.json'
    $schemaPath = Join-Path $PSScriptRoot '../../../schemas/raw/windows-perf-counters.schema.json'
    if (-not (Test-Path -LiteralPath $catalogPath -PathType Leaf)) {
        throw [System.IO.FileNotFoundException]::new("Reviewed performance counter catalog is missing: $catalogPath")
    }
    if (-not (Test-Json -LiteralPath $catalogPath -SchemaFile $schemaPath -ErrorAction Stop)) {
        throw [System.IO.InvalidDataException]::new('Performance counter catalog does not match its schema.')
    }
    $catalog = Read-SsasHealthJson -Path $catalogPath
    Assert-SsasHealthPerfCounterCatalog -Catalog $catalog
    $counterDefinitions = @($catalog.Counters | Where-Object { [string]$_.CounterGroup -ceq 'Windows' })
    $resolvedProfile = Read-SsasHealthPerformanceProfile -Name $SamplingProfile
    if (-not $PSBoundParameters.ContainsKey('DurationSeconds')) { $DurationSeconds = [int]$resolvedProfile.DurationSeconds }
    if (-not $PSBoundParameters.ContainsKey('SampleIntervalSeconds')) { $SampleIntervalSeconds = [int]$resolvedProfile.SampleIntervalSeconds }
    if ($DurationSeconds % $SampleIntervalSeconds -ne 0) {
        throw [ArgumentException]::new('DurationSeconds must be evenly divisible by SampleIntervalSeconds.')
    }

    $outputPath = Join-Path (Get-SsasHealthFullPath -Path $OutputRoot) "runs/$RunId/$ServerId/perf"
    if (-not     $PSCmdlet.ShouldProcess($ComputerName, "Collect $DurationSeconds seconds of read-only performance samples for $ServerId")) {
        return [pscustomobject]@{
            Status = 'NotCollected'
            RunId = $RunId
            ServerId = $ServerId
            InstanceId = $InstanceId
            CollectionMode = 'Direct'
            Counters = @()
            Samples = @()
            OutputPath = $outputPath
        }
    }

    if (-not (Get-Command -Name Get-Counter -ErrorAction SilentlyContinue)) {
        throw [System.InvalidOperationException]::new('Get-Counter is unavailable on this system.')
    }

    $shortComputerName = ($ComputerName -split '\.', 2)[0]
    $isLocal = $ComputerName -in @('.', 'localhost', '127.0.0.1', $env:COMPUTERNAME) -or
        $shortComputerName -ieq $env:COMPUTERNAME
    $counterResults = [System.Collections.Generic.List[object]]::new()
    $samples = [System.Collections.Generic.List[object]]::new()
    $completedCounters = 0
    foreach ($counter in $counterDefinitions) {
        Write-SsasHealthExecutionProgress -Operation $operation -Completed $completedCounters -Total $counterDefinitions.Count -Unit Counters
        $counterStep = Enter-SsasHealthExecutionOperation -TrackingScope $operation -OperationCode 'Collect.PerfCounters.Counter' `
            -Name "Collect counter $(Get-SsasHealthExecutionSafeLabel -Text ([string]$counter.CounterId) -Fallback 'catalog counter')"
        $counterError = $null
        $counterSamples = [System.Collections.Generic.List[object]]::new()
        $errorCode = $null
        try {
            $parameters = @{
                Counter = [string]$counter.CounterPath
                SampleInterval = $SampleIntervalSeconds
                MaxSamples = [int]($DurationSeconds / $SampleIntervalSeconds)
                ErrorAction = 'Stop'
            }
            if (-not $isLocal) {
                $parameters.ComputerName = $ComputerName
            }
            $response = Get-Counter @parameters
            $counterSampleItems = @($response.CounterSamples)
            if ($counterSampleItems.Count -lt 1) {
                throw [System.InvalidOperationException]::new('Counter returned no samples.')
            }
            $previousTimestamp = $null
            foreach ($sample in $counterSampleItems) {
                if ($sample.Timestamp -isnot [DateTime]) {
                    throw [System.IO.InvalidDataException]::new('Counter returned an invalid timestamp.')
                }
                $timestampValue = ([DateTime]$sample.Timestamp).ToUniversalTime()
                $window = if ($null -ne $previousTimestamp) { ($timestampValue - $previousTimestamp).TotalSeconds } else { $null }
                $value = [double]$sample.CookedValue
                if (-not [double]::IsFinite($value) -or $value -lt 0 -or ($null -ne $window -and $window -le 0)) {
                    throw [System.IO.InvalidDataException]::new('Counter returned an invalid value or sample window.')
                }
                $counterSamples.Add([ordered]@{
                    CounterId = [string]$counter.CounterId
                    TimestampUtc = $timestampValue.ToString('o')
                    SampleWindowSeconds = $window
                    InstanceName = $null
                    Value = $value
                    Unit = [string]$counter.Unit
                })
                $previousTimestamp = $timestampValue
            }
        }
        catch {
            $errorCode = $_.Exception.GetType().FullName
            $counterError = $_
            $counterSamples.Clear()
        }

        $counterStatus = if ($errorCode) { 'Failed' } else { 'Succeeded' }
        $counterResults.Add([ordered]@{
            CounterId = [string]$counter.CounterId
            CounterPath = [string]$counter.CounterPath
            Unit = [string]$counter.Unit
            Status = $counterStatus
            SampleCount = $counterSamples.Count
            ErrorCode = $errorCode
        })
        foreach ($sample in $counterSamples) {
            $samples.Add($sample)
        }
        if ($counterError) {
            Complete-SsasHealthExecutionOperation -Operation $counterStep -ErrorRecord $counterError
        }
        else {
            Complete-SsasHealthExecutionOperation -Operation $counterStep -Status Succeeded
        }
        $completedCounters++
    }
    Write-SsasHealthExecutionProgress -Operation $operation -Completed $completedCounters -Total $counterDefinitions.Count -Unit Counters -Force

    $successfulCount = @($counterResults | Where-Object Status -eq 'Succeeded').Count
    $failedCount = $counterResults.Count - $successfulCount
    $status = if ($failedCount -eq 0) {
        'Succeeded'
    }
    elseif ($successfulCount -eq 0) {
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
        Profile = $SamplingProfile
        RequestedDurationSeconds = $DurationSeconds
        SampleIntervalSeconds = $SampleIntervalSeconds
        CapturedAtUtc = [DateTime]::UtcNow.ToString('o')
        Status = $status
        Counters = @($counterResults.ToArray())
        Samples = @($samples.ToArray())
    }
    $null = New-Item -ItemType Directory -Path $outputPath -Force -ErrorAction Stop
    $evidencePath = Join-Path $outputPath 'performance-counters.json'
    Write-SsasHealthJson -InputObject $evidence -Path $evidencePath
    $evidenceSchemaPath = Join-Path $PSScriptRoot '../../../schemas/raw/windows-perf-evidence.schema.json'
    if (-not (Test-Json -LiteralPath $evidencePath -SchemaFile $evidenceSchemaPath -ErrorAction Stop)) {
        throw [System.IO.InvalidDataException]::new('Performance counter evidence does not match its schema.')
    }

    [pscustomobject]@{
        CollectorName = 'Get-SsasHealthWindowsPerfCounterEvidence'
        CollectorVersion = '0.1.0'
        SchemaVersion = '1.2.0'
        RunId = $RunId
        ServerId = $ServerId
        InstanceId = $InstanceId
        CollectionMode = 'Direct'
        Status = $status
        CounterCount = $counterResults.Count
        SampleCount = $samples.Count
        Profile = $SamplingProfile
        RequestedDurationSeconds = $DurationSeconds
        SampleIntervalSeconds = $SampleIntervalSeconds
        Counters = @($counterResults.ToArray())
        EvidencePath = $evidencePath
        OutputPath = $outputPath
    }
}
