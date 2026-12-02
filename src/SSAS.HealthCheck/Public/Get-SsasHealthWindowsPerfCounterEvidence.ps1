function Get-SsasHealthWindowsPerfCounterEvidence {
    <#
    .SYNOPSIS
    Collects a read-only one-second delta from a fixed Windows performance counter allowlist.

    .DESCRIPTION
    Samples processor, memory, system queue, and physical disk counters over two
    one-second snapshots, retaining the final calculated sample.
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
        [string] $OutputRoot
    )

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

    $outputPath = Join-Path (Get-SsasHealthFullPath -Path $OutputRoot) "runs/$RunId/$ServerId/perf"
    if (-not $PSCmdlet.ShouldProcess($ComputerName, "Collect one read-only performance counter sample for $ServerId")) {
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
    foreach ($counter in @($catalog.Counters)) {
        $counterSamples = [System.Collections.Generic.List[object]]::new()
        $errorCode = $null
        try {
            $parameters = @{
                Counter = [string]$counter.CounterPath
                SampleInterval = 1
                MaxSamples = 2
                ErrorAction = 'Stop'
            }
            if (-not $isLocal) {
                $parameters.ComputerName = $ComputerName
            }
            $response = Get-Counter @parameters
            $counterSampleItems = @($response.CounterSamples)
            if ($counterSampleItems.Count -lt 2) {
                throw [System.InvalidOperationException]::new('Counter returned fewer than two samples for the one-second delta.')
            }
            $previousSample = $counterSampleItems[-2]
            $sample = $counterSampleItems[-1]
            if ($previousSample.Timestamp -isnot [DateTime] -or $sample.Timestamp -isnot [DateTime]) {
                throw [System.IO.InvalidDataException]::new('Counter returned an invalid timestamp.')
            }
            $sampleWindowSeconds = ([DateTime]$sample.Timestamp - [DateTime]$previousSample.Timestamp).TotalSeconds
            $value = [double]$sample.CookedValue
            if (-not [double]::IsFinite($value) -or $value -lt 0 -or $sampleWindowSeconds -le 0) {
                throw [System.IO.InvalidDataException]::new('Counter returned an invalid value or sample window.')
            }
            $timestamp = ([DateTime]$sample.Timestamp).ToUniversalTime().ToString('o')
            $counterSamples.Add([ordered]@{
                CounterId = [string]$counter.CounterId
                TimestampUtc = $timestamp
                SampleWindowSeconds = $sampleWindowSeconds
                InstanceName = $null
                Value = $value
                Unit = [string]$counter.Unit
            })
        }
        catch {
            $errorCode = $_.Exception.GetType().FullName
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
    }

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
        SchemaVersion = '1.1.0'
        RunId = $RunId
        ServerId = $ServerId
        InstanceId = $InstanceId
        CollectionMode = 'Direct'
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
        SchemaVersion = '1.1.0'
        RunId = $RunId
        ServerId = $ServerId
        InstanceId = $InstanceId
        CollectionMode = 'Direct'
        Status = $status
        CounterCount = $counterResults.Count
        SampleCount = $samples.Count
        Counters = @($counterResults.ToArray())
        EvidencePath = $evidencePath
        OutputPath = $outputPath
    }
}
