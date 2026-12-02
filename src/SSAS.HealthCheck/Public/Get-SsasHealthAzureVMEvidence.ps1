function Get-SsasHealthAzureVMEvidence {
    <#
    .SYNOPSIS
    Collects minimized Azure VM and Azure Monitor evidence through read-only ARM requests.

    .DESCRIPTION
    Requires a scoped in-memory Azure management-plane token, explicit approval,
    and ShouldProcess. It reads one inventory-bound VM and a fixed metric
    allowlist. Requests have a fixed timeout, cancellation is observed between
    requests, and token values and response error messages are never persisted.

    .PARAMETER AccessToken
    In-memory SecureString bearer token scoped for https://management.azure.com/.

    .PARAMETER ApproveAzureRead
    Explicitly approves Azure VM and Monitor read requests.

    .PARAMETER MetricsStartUtc
    Start of the Azure Monitor metrics window. Defaults to one hour before end.

    .PARAMETER MetricsEndUtc
    End of the Azure Monitor metrics window. Defaults to the current UTC time.

    .EXAMPLE
    Get-SsasHealthAzureVMEvidence -ServerId SYN-AZURE-01 -InstanceId SYN-AZURE-01\TABULAR -RunId azure-001 -ResourceId $resourceId -OutputRoot .\EvidencePack -AccessToken $token -ApproveAzureRead -WhatIf
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
    param(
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
        [string] $ResourceId,
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string] $OutputRoot,
        [Parameter(Mandatory)]
        [System.Security.SecureString] $AccessToken,
        [switch] $ApproveAzureRead,
        [DateTimeOffset] $MetricsStartUtc = [DateTimeOffset]::UtcNow.AddHours(-1),
        [DateTimeOffset] $MetricsEndUtc = [DateTimeOffset]::UtcNow,
        [System.Threading.CancellationToken] $CancellationToken = [System.Threading.CancellationToken]::None
    )

    if (-not (Test-SsasHealthAzureVmResourceId -ResourceId $ResourceId)) {
        throw [System.ArgumentException]::new('ResourceId must be a valid Azure Compute virtual machine resource ID.')
    }

    $startUtc = $MetricsStartUtc.ToUniversalTime()
    $endUtc = $MetricsEndUtc.ToUniversalTime()
    if (-not (Test-SsasHealthAzureMetricsWindow -StartUtc $startUtc -EndUtc $endUtc)) {
        throw [System.ArgumentException]::new('Azure metrics window must be ordered, no longer than 24 hours, and not more than five minutes in the future.')
    }
    if ($AccessToken.Length -eq 0 -or $AccessToken.Length -gt 8192) {
        throw [System.ArgumentException]::new('AccessToken length must be between 1 and 8192 characters.')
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
            throw [System.IO.FileNotFoundException]::new("Required Direct package input is missing: $([System.IO.Path]::GetFileName($inputPath))")
        }
        if ((Get-Item -LiteralPath $inputPath -ErrorAction Stop).Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
            throw [System.IO.InvalidDataException]::new("Direct package input cannot be a symbolic link or reparse point: $([System.IO.Path]::GetFileName($inputPath))")
        }
    }
    $packageHashBeforeCollection = Get-SsasHealthSha256 -Path $packagePath
    $inventoryHashBeforeCollection = Get-SsasHealthSha256 -Path $inventoryPath
    if (Test-Path -LiteralPath $manifestPath) {
        throw [System.IO.InvalidDataException]::new('Azure evidence must be added before the Direct package is sealed.')
    }
    $package = Read-SsasHealthJson -Path $packagePath
    if ([string]$package.PackageSchemaVersion -cne '1.0.0' -or
        [string]$package.RunId -cne $RunId -or
        [string]$package.CollectionMode -cne 'Direct') {
        throw [System.IO.InvalidDataException]::new('Azure capture requires matching Direct package metadata.')
    }
    $inventory = Read-SsasHealthInventory -Path $inventoryPath
    $inventoryColumns = @($inventory[0].PSObject.Properties.Name)
    if ('AzureResourceId' -notin $inventoryColumns) {
        throw [System.IO.InvalidDataException]::new('Azure inventory must include an AzureResourceId column.')
    }
    $inventoryServer = @($inventory | Where-Object { [string]$_.ServerId -ceq $ServerId })
    if ($inventoryServer.Count -ne 1 -or
        [string]$inventoryServer[0].InstanceId -cne $InstanceId -or
        [string]$inventoryServer[0].Platform -ine 'AzureVM' -or
        [string]$inventoryServer[0].AzureResourceId -ine $ResourceId) {
        throw [System.IO.InvalidDataException]::new('Azure ResourceId, platform, server, and instance must match one inventory row.')
    }

    $relativeDirectory = "runs/$RunId/$ServerId/azure"
    $outputDirectory = Join-Path $root $relativeDirectory
    $vmOutputPath = Join-Path $outputDirectory 'vm-inventory.json'
    $metricsOutputPath = Join-Path $outputDirectory 'monitor-metrics.json'
    $currentPath = $root
    foreach ($segment in @('runs', $RunId, $ServerId, 'azure')) {
        $currentPath = Join-Path $currentPath $segment
        if (Test-Path -LiteralPath $currentPath) {
            $item = Get-Item -LiteralPath $currentPath -ErrorAction Stop
            if ($item -isnot [System.IO.DirectoryInfo] -or $item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
                throw [System.IO.InvalidDataException]::new('Azure output path contains a non-directory or reparse point.')
            }
        }
    }
    if ((Test-Path -LiteralPath $vmOutputPath) -or (Test-Path -LiteralPath $metricsOutputPath)) {
        throw [System.IO.IOException]::new('Azure evidence already exists for this server; refusing to overwrite it.')
    }

    if (-not $ApproveAzureRead -and -not $WhatIfPreference) {
        throw [System.InvalidOperationException]::new('Pass -ApproveAzureRead to authorize Azure read requests.')
    }
    if (-not $PSCmdlet.ShouldProcess($ResourceId, "Read Azure VM and Monitor evidence for $ServerId")) {
        return [pscustomobject]@{
            Status = 'NotCollected'
            RunId = $RunId
            ServerId = $ServerId
            InstanceId = $InstanceId
            ResourceId = $ResourceId
            OutputPath = $outputDirectory
        }
    }

    $metricCatalog = @(
        [pscustomobject]@{ Name = 'Percentage CPU'; Aggregation = 'Average' },
        [pscustomobject]@{ Name = 'Network In Total'; Aggregation = 'Total' },
        [pscustomobject]@{ Name = 'Network Out Total'; Aggregation = 'Total' },
        [pscustomobject]@{ Name = 'Disk Read Bytes'; Aggregation = 'Total' },
        [pscustomobject]@{ Name = 'Disk Write Bytes'; Aggregation = 'Total' },
        [pscustomobject]@{ Name = 'Disk Read Operations/Sec'; Aggregation = 'Average' },
        [pscustomobject]@{ Name = 'Disk Write Operations/Sec'; Aggregation = 'Average' }
    )
    $captureId = [guid]::NewGuid().ToString('N')
    $vmApiVersion = '2026-04-01'
    $metricsApiVersion = '2023-10-01'
    $requestTimeoutSeconds = 30
    $accessTokenPointer = [IntPtr]::Zero
    $accessTokenText = $null
    $headers = $null
    $vmResponse = $null
    $vmErrorCode = $null
    $metricResults = [System.Collections.Generic.List[object]]::new()
    $metricFailures = [System.Collections.Generic.List[object]]::new()
    $clock = [System.Diagnostics.Stopwatch]::StartNew()
    try {
        $accessTokenPointer = [System.Runtime.InteropServices.Marshal]::SecureStringToBSTR($AccessToken)
        $accessTokenText = [System.Runtime.InteropServices.Marshal]::PtrToStringBSTR($accessTokenPointer)
        if ($accessTokenText -notmatch '^[A-Za-z0-9._~+/-]+=*$') {
            throw [System.ArgumentException]::new('AccessToken contains unsupported bearer-token characters.')
        }
        $headers = @{
            Authorization = "Bearer $accessTokenText"
            Accept = 'application/json'
        }
        $vmUri = "https://management.azure.com$ResourceId`?api-version=$vmApiVersion&%24expand=instanceView"
        $CancellationToken.ThrowIfCancellationRequested()
        try {
            $vmResponse = Invoke-RestMethod -Method Get -Uri $vmUri -Headers $headers -TimeoutSec $requestTimeoutSeconds -ErrorAction Stop
            if ([string]$vmResponse.id -ine $ResourceId) {
                throw [System.IO.InvalidDataException]::new('Azure VM response resource ID does not match the requested inventory resource.')
            }
        }
        catch {
            if ($_.Exception -is [System.IO.InvalidDataException]) {
                throw
            }
            $vmErrorCode = $_.Exception.GetType().FullName
        }
        $CancellationToken.ThrowIfCancellationRequested()

        foreach ($metric in $metricCatalog) {
            $CancellationToken.ThrowIfCancellationRequested()
            $remainingSeconds = 240 - [int][Math]::Ceiling($clock.Elapsed.TotalSeconds)
            if ($remainingSeconds -le 0) {
                $metricFailures.Add([ordered]@{
                    MetricName = [string]$metric.Name
                    ErrorCode = [System.TimeoutException]::new().GetType().FullName
                })
                $metricResults.Add([ordered]@{
                    MetricName = [string]$metric.Name
                    Aggregation = [string]$metric.Aggregation
                    Unit = $null
                    Status = 'Failed'
                    Samples = @()
                })
                continue
            }
            $timespan = "$($startUtc.ToString('o'))/$($endUtc.ToString('o'))"
            $query = @(
                "api-version=$metricsApiVersion"
                "timespan=$([uri]::EscapeDataString($timespan))"
                'interval=PT5M'
                "metricnames=$([uri]::EscapeDataString([string]$metric.Name))"
                "aggregation=$([uri]::EscapeDataString([string]$metric.Aggregation))"
                'AutoAdjustTimegrain=true'
                'ValidateDimensions=false'
            ) -join '&'
            $metricUri = "https://management.azure.com$ResourceId/providers/Microsoft.Insights/metrics?$query"
            $metricUnit = $null
            $metricStatus = 'Failed'
            $metricErrorCode = $null
            $metricSamples = [System.Collections.Generic.List[object]]::new()
            $nonNullSampleCount = 0
            try {
                $metricResponse = Invoke-RestMethod `
                    -Method Get `
                    -Uri $metricUri `
                    -Headers $headers `
                    -TimeoutSec ([Math]::Min($requestTimeoutSeconds, $remainingSeconds)) `
                    -ErrorAction Stop
                $matchingMetric = @($metricResponse.value | Where-Object { [string]$_.name.value -ieq [string]$metric.Name })
                if ($matchingMetric.Count -eq 0) {
                    $metricStatus = 'NotAvailable'
                }
                elseif ($matchingMetric.Count -gt 1) {
                    throw [System.IO.InvalidDataException]::new('Azure Monitor returned duplicate metric names.')
                }
                else {
                    $metricUnit = if ([string]::IsNullOrWhiteSpace([string]$matchingMetric[0].unit)) {
                        $null
                    }
                    else {
                        [string]$matchingMetric[0].unit
                    }
                    $series = @($matchingMetric[0].timeseries)
                    if ($series.Count -gt 16) {
                        throw [System.IO.InvalidDataException]::new('Azure Monitor returned an excessive number of time series.')
                    }
                    for ($seriesIndex = 0; $seriesIndex -lt $series.Count; $seriesIndex++) {
                        $dataPoints = @($series[$seriesIndex].data)
                        if ($dataPoints.Count -gt 289) {
                            throw [System.IO.InvalidDataException]::new('Azure Monitor returned an excessive number of metric datapoints.')
                        }
                        foreach ($dataPoint in $dataPoints) {
                            $timestamp = [DateTimeOffset]::MinValue
                            if (-not [DateTimeOffset]::TryParse(
                                    [string]$dataPoint.timeStamp,
                                    [System.Globalization.CultureInfo]::InvariantCulture,
                                    [System.Globalization.DateTimeStyles]::RoundtripKind,
                                    [ref]$timestamp
                                )) {
                                throw [System.IO.InvalidDataException]::new('Azure Monitor returned an invalid metric timestamp.')
                            }
                            $value = $null
                            $aggregationProperty = ([string]$metric.Aggregation).ToLowerInvariant()
                            if ($null -ne $dataPoint.$aggregationProperty) {
                                $parsedValue = [double]$dataPoint.$aggregationProperty
                                if (-not [double]::IsFinite($parsedValue) -or $parsedValue -lt 0) {
                                    throw [System.IO.InvalidDataException]::new('Azure Monitor returned an invalid metric value.')
                                }
                                $value = $parsedValue
                                $nonNullSampleCount++
                            }
                            $metricSamples.Add([ordered]@{
                                SeriesIndex = $seriesIndex
                                TimestampUtc = $timestamp.ToUniversalTime().ToString('o')
                                Value = $value
                            })
                        }
                    }
                    $metricStatus = if ($nonNullSampleCount -eq 0) {
                        'NotAvailable'
                    }
                    elseif ($nonNullSampleCount -lt $metricSamples.Count) {
                        'Partial'
                    }
                    else {
                        'Succeeded'
                    }
                }
            }
            catch {
                $metricErrorCode = $_.Exception.GetType().FullName
                $metricSamples.Clear()
                $metricUnit = $null
                $metricFailures.Add([ordered]@{
                    MetricName = [string]$metric.Name
                    ErrorCode = $metricErrorCode
                })
            }
            $CancellationToken.ThrowIfCancellationRequested()
            $metricResults.Add([ordered]@{
                MetricName = [string]$metric.Name
                Aggregation = [string]$metric.Aggregation
                Unit = $metricUnit
                Status = $metricStatus
                Samples = @($metricSamples.ToArray())
            })
        }
    }
    finally {
        $clock.Stop()
        if ($null -ne $headers) {
            $headers.Clear()
        }
        $headers = $null
        $accessTokenText = $null
        if ($accessTokenPointer -ne [IntPtr]::Zero) {
            [System.Runtime.InteropServices.Marshal]::ZeroFreeBSTR($accessTokenPointer)
        }
    }
    $CancellationToken.ThrowIfCancellationRequested()
    if ((Test-Path -LiteralPath $manifestPath) -or
        (Get-SsasHealthSha256 -Path $packagePath) -cne $packageHashBeforeCollection -or
        (Get-SsasHealthSha256 -Path $inventoryPath) -cne $inventoryHashBeforeCollection) {
        throw [System.IO.InvalidDataException]::new('Azure collection inputs changed or the Direct package was sealed during collection.')
    }

    $vmStatus = if ($vmErrorCode) { 'Failed' } else { 'Partial' }
    $powerState = $null
    $provisioningState = $null
    $region = $null
    $vmSize = $null
    $osType = $null
    if ($null -ne $vmResponse) {
        $region = if ([string]::IsNullOrWhiteSpace([string]$vmResponse.location)) { $null } else { [string]$vmResponse.location }
        $vmSize = if ([string]::IsNullOrWhiteSpace([string]$vmResponse.properties.hardwareProfile.vmSize)) {
            $null
        }
        else {
            [string]$vmResponse.properties.hardwareProfile.vmSize
        }
        $osTypeValue = [string]$vmResponse.properties.storageProfile.osDisk.osType
        if ($osTypeValue -in @('Windows', 'Linux')) {
            $osType = $osTypeValue
        }
        $provisioningState = if ([string]::IsNullOrWhiteSpace([string]$vmResponse.properties.provisioningState)) {
            $null
        }
        else {
            [string]$vmResponse.properties.provisioningState
        }
        $powerStatus = @($vmResponse.properties.instanceView.statuses |
            Where-Object { [string]$_.code -match '^PowerState/[A-Za-z]+$' } |
            Select-Object -First 1)
        if ($powerStatus.Count -gt 0) {
            $powerState = [string]$powerStatus[0].code
        }
        if ($region -and $vmSize -and $osType -and $powerState -and $provisioningState) {
            $vmStatus = 'Succeeded'
        }
    }

    $capturedAtUtc = [DateTimeOffset]::UtcNow.ToString('o')
    $vmEvidence = [ordered]@{
        SchemaVersion = '1.0.0'
        RunId = $RunId
        ServerId = $ServerId
        InstanceId = $InstanceId
        CollectionMode = 'Direct'
        CaptureId = $captureId
        EvidenceKind = 'azure'
        ResourceId = $ResourceId
        CapturedAtUtc = $capturedAtUtc
        Status = $vmStatus
        Region = $region
        VmSize = $vmSize
        OsType = $osType
        PowerState = $powerState
        ProvisioningState = $provisioningState
        ErrorCode = $vmErrorCode
    }
    $successfulMetricCount = @($metricResults | Where-Object Status -eq 'Succeeded').Count
    $metricsStatus = if ($successfulMetricCount -eq $metricCatalog.Count) {
        'Succeeded'
    }
    elseif ($successfulMetricCount -eq 0 -and $metricFailures.Count -eq $metricCatalog.Count) {
        'Failed'
    }
    else {
        'Partial'
    }
    $metricsEvidence = [ordered]@{
        SchemaVersion = '1.0.0'
        RunId = $RunId
        ServerId = $ServerId
        InstanceId = $InstanceId
        CollectionMode = 'Direct'
        CaptureId = $captureId
        EvidenceKind = 'azure'
        ResourceId = $ResourceId
        CapturedAtUtc = $capturedAtUtc
        WindowStartUtc = $startUtc.ToString('o')
        WindowEndUtc = $endUtc.ToString('o')
        Interval = 'PT5M'
        Status = $metricsStatus
        Metrics = @($metricResults.ToArray())
        Failures = @($metricFailures.ToArray())
    }
    $vmJson = ConvertTo-Json -InputObject $vmEvidence -Depth 100
    $metricsJson = ConvertTo-Json -InputObject $metricsEvidence -Depth 100
    $outputBytes = [System.Text.Encoding]::UTF8.GetByteCount($vmJson) + [System.Text.Encoding]::UTF8.GetByteCount($metricsJson)
    if ($outputBytes -gt 8388608) {
        throw [System.IO.InvalidDataException]::new('Azure evidence exceeds the 8 MiB output limit.')
    }
    $vmSchemaPath = Join-Path $PSScriptRoot '../../../schemas/raw/azure-vm-evidence.schema.json'
    $metricsSchemaPath = Join-Path $PSScriptRoot '../../../schemas/raw/azure-monitor-metrics.schema.json'
    if (-not (Test-Json -Json $vmJson -SchemaFile $vmSchemaPath -ErrorAction Stop) -or
        -not (Test-Json -Json $metricsJson -SchemaFile $metricsSchemaPath -ErrorAction Stop)) {
        throw [System.IO.InvalidDataException]::new('Azure evidence does not match its schema.')
    }

    $temporaryVmPath = Join-Path $outputDirectory ".$captureId.vm.tmp"
    $temporaryMetricsPath = Join-Path $outputDirectory ".$captureId.metrics.tmp"
    $publishedPaths = [System.Collections.Generic.List[string]]::new()
    $null = New-Item -ItemType Directory -Path $outputDirectory -Force -ErrorAction Stop
    try {
        $currentPath = $root
        foreach ($segment in @('runs', $RunId, $ServerId, 'azure')) {
            $currentPath = Join-Path $currentPath $segment
            $item = Get-Item -LiteralPath $currentPath -ErrorAction Stop
            if ($item -isnot [System.IO.DirectoryInfo] -or $item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
                throw [System.IO.InvalidDataException]::new('Azure output path contains a non-directory or reparse point.')
            }
        }
        if ((Test-Path -LiteralPath $vmOutputPath) -or (Test-Path -LiteralPath $metricsOutputPath)) {
            throw [System.IO.IOException]::new('Azure evidence already exists for this server; refusing to overwrite it.')
        }
        [System.IO.File]::WriteAllText($temporaryVmPath, $vmJson, [System.Text.UTF8Encoding]::new($false))
        [System.IO.File]::WriteAllText($temporaryMetricsPath, $metricsJson, [System.Text.UTF8Encoding]::new($false))
        [System.IO.File]::Move($temporaryVmPath, $vmOutputPath)
        $publishedPaths.Add($vmOutputPath)
        [System.IO.File]::Move($temporaryMetricsPath, $metricsOutputPath)
        $publishedPaths.Add($metricsOutputPath)
    }
    catch {
        foreach ($publishedPath in $publishedPaths) {
            Remove-Item -LiteralPath $publishedPath -Force -ErrorAction Stop
        }
        throw
    }
    finally {
        foreach ($temporaryPath in @($temporaryVmPath, $temporaryMetricsPath)) {
            if (Test-Path -LiteralPath $temporaryPath -PathType Leaf) {
                Remove-Item -LiteralPath $temporaryPath -Force -ErrorAction Stop
            }
        }
    }

    $overallStatus = if ($vmStatus -eq 'Succeeded' -and $metricsStatus -eq 'Succeeded') {
        'Succeeded'
    }
    elseif ($vmStatus -eq 'Failed' -and $metricsStatus -eq 'Failed') {
        'Failed'
    }
    else {
        'Partial'
    }
    [pscustomobject]@{
        CollectorName = 'Get-SsasHealthAzureVMEvidence'
        CaptureId = $captureId
        RunId = $RunId
        ServerId = $ServerId
        InstanceId = $InstanceId
        ResourceId = $ResourceId
        Status = $overallStatus
        VmStatus = $vmStatus
        MetricsStatus = $metricsStatus
        MetricCount = $metricCatalog.Count
        FailureCount = $metricFailures.Count + [int]($vmStatus -eq 'Failed')
        OutputBytes = $outputBytes
        EvidencePaths = @($vmOutputPath, $metricsOutputPath)
        OutputPath = $outputDirectory
    }
}
