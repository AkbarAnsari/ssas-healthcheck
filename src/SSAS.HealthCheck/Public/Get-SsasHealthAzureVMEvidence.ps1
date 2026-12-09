function Get-SsasHealthAzureVMEvidence {
    <#
    .SYNOPSIS
    Collects minimized Azure VM and Azure Monitor evidence through read-only ARM requests.

    .DESCRIPTION
    Requires a scoped in-memory Azure management-plane token, explicit approval,
    and ShouldProcess. It reads one inventory-bound VM, bounded network
    interfaces and extensions, and a fixed metric allowlist. Requests have a
    fixed timeout and shared budget, cancellation is observed between requests,
    and tokens and response messages are never persisted.

    .OUTPUTS
    PSCustomObject with VM, metrics, disk, network and extension statuses,
    counts and bounded output size.

    .NOTES
    Requires an existing matching AzureVM package inventory and explicit
    ApproveAzureRead. Token acquisition/role grants are not performed here.

    .PARAMETER AccessToken
    In-memory SecureString bearer token scoped for https://management.azure.com/.

    .PARAMETER ApproveAzureRead
    Explicitly approves Azure VM and Monitor read requests.

    .PARAMETER MetricsStartUtc
    Start of the Azure Monitor metrics window. Defaults to one hour before end.

    .PARAMETER MetricsEndUtc
    End of the Azure Monitor metrics window. Defaults to the current UTC time.

    .PARAMETER OperationalOutputRoot
    Optional access-controlled directory outside the evidence package that receives execution tracking.
    The resource ID and token are never recorded.

    .PARAMETER TrackingScope
    Execution scope supplied by a parent operation; omit when invoking the command directly.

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
        [System.Threading.CancellationToken] $CancellationToken = [System.Threading.CancellationToken]::None,
        [string] $OperationalOutputRoot,
        [object] $TrackingScope
    )

    $tracked = Invoke-SsasHealthTrackedCommand -Command $MyInvocation.MyCommand -BoundParameters $PSBoundParameters -Specification @{
        OperationCode = 'Collect.AzureEvidence'
        Name = 'Azure VM and Monitor evidence'
        Placement = 'ServerCollection'
        Mandatory = $false
        ServerIdParameter = 'ServerId'
        InstanceIdParameter = 'InstanceId'
        RunIdParameter = 'RunId'
        EvidenceRootParameter = 'OutputRoot'
    }
    if ($tracked.Handled) { return $tracked.Output }
    $operation = Get-SsasHealthExecutionSelf -Scope $TrackingScope -Command $MyInvocation.MyCommand

    $InstanceId = ConvertTo-SsasHealthOpaqueInstanceId -InstanceId $InstanceId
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
    $inventoryServer = @($inventory | Where-Object { [string]$_.ServerId -ceq $ServerId })
    if ($inventoryServer.Count -ne 1 -or
        [string]$inventoryServer[0].InstanceId -cne $InstanceId -or
        [string]$inventoryServer[0].Platform -ine 'AzureVM') {
        throw [System.IO.InvalidDataException]::new('Azure platform, server, and instance must match one inventory row.')
    }

    $relativeDirectory = "runs/$RunId/$ServerId/azure"
    $outputDirectory = Join-Path $root $relativeDirectory
    $vmOutputPath = Join-Path $outputDirectory 'vm-inventory.json'
    $metricsOutputPath = Join-Path $outputDirectory 'monitor-metrics.json'
    $disksOutputPath = Join-Path $outputDirectory 'disks.json'
    $networkOutputPath = Join-Path $outputDirectory 'network.json'
    $extensionsOutputPath = Join-Path $outputDirectory 'extensions.json'
    $azureOutputPaths = @($vmOutputPath, $metricsOutputPath, $disksOutputPath, $networkOutputPath, $extensionsOutputPath)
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
    if (@($azureOutputPaths | Where-Object { Test-Path -LiteralPath $_ }).Count -gt 0) {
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
    $networkInterfaceApiVersion = '2026-03-01'
    $metricsApiVersion = '2023-10-01'
    $requestTimeoutSeconds = 30
    $maximumRequestBudgetSeconds = 240
    $accessTokenPointer = [IntPtr]::Zero
    $accessTokenText = $null
    $headers = $null
    $vmResponse = $null
    $vmErrorCode = $null
    $metricResults = [System.Collections.Generic.List[object]]::new()
    $metricFailures = [System.Collections.Generic.List[object]]::new()
    $diskResults = [System.Collections.Generic.List[object]]::new()
    $networkResults = [System.Collections.Generic.List[object]]::new()
    $networkFailures = [System.Collections.Generic.List[object]]::new()
    $extensionResults = [System.Collections.Generic.List[object]]::new()
    $diskStatus = 'Failed'
    $diskErrorCode = $null
    $networkStatus = 'Failed'
    $networkErrorCode = $null
    $extensionStatus = 'Failed'
    $extensionErrorCode = $null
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
        # Use the resource ID to scope and verify requests, but never include it in persisted evidence.
        $vmUri = "https://management.azure.com$ResourceId`?api-version=$vmApiVersion&%24expand=instanceView"
        $CancellationToken.ThrowIfCancellationRequested()
        $vmStep = Enter-SsasHealthExecutionOperation -TrackingScope $operation -OperationCode 'Collect.AzureEvidence.ReadVm' -Name 'Read VM inventory'
        $vmError = $null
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
            $vmError = $_
        }
        if ($vmError) {
            Complete-SsasHealthExecutionOperation -Operation $vmStep -ErrorRecord $vmError
        }
        else {
            Complete-SsasHealthExecutionOperation -Operation $vmStep -Status Succeeded
        }
        $CancellationToken.ThrowIfCancellationRequested()

        $diskStep = Enter-SsasHealthExecutionOperation -TrackingScope $operation `
            -OperationCode 'Collect.AzureEvidence.ProjectDisks' -Name 'Project VM disk configuration' -Mandatory $false
        $diskError = $null
        try {
            if ($null -eq $vmResponse -or $null -eq $vmResponse.properties.storageProfile -or
                $null -eq $vmResponse.properties.storageProfile.osDisk) {
                throw [System.IO.InvalidDataException]::new('Azure VM response did not contain its OS disk profile.')
            }
            $storageProfile = $vmResponse.properties.storageProfile
            $dataDisks = @($storageProfile.dataDisks)
            if ($dataDisks.Count -gt 64) {
                throw [System.IO.InvalidDataException]::new('Azure VM returned an excessive number of data disks.')
            }
            $sourceDisks = [System.Collections.Generic.List[object]]::new()
            $sourceDisks.Add([pscustomobject]@{ Role = 'OperatingSystem'; Lun = $null; Source = $storageProfile.osDisk })
            $seenLuns = [System.Collections.Generic.HashSet[int]]::new()
            foreach ($dataDisk in $dataDisks) {
                $lun = 0
                if (-not [int]::TryParse([string]$dataDisk.lun, [ref]$lun) -or $lun -lt 0 -or $lun -gt 63 -or
                    -not $seenLuns.Add($lun)) {
                    throw [System.IO.InvalidDataException]::new('Azure VM returned an invalid or duplicate data disk LUN.')
                }
                $sourceDisks.Add([pscustomobject]@{ Role = 'Data'; Lun = $lun; Source = $dataDisk })
            }
            if ($sourceDisks.Count -gt 65) {
                throw [System.IO.InvalidDataException]::new('Azure VM returned an excessive number of disks.')
            }
            $diskIndex = 0
            foreach ($disk in $sourceDisks) {
                $diskIndex++
                $diskSize = $null
                if ($null -ne $disk.Source.diskSizeGB) {
                    $parsedDiskSize = 0
                    if (-not [int]::TryParse([string]$disk.Source.diskSizeGB, [ref]$parsedDiskSize) -or
                        $parsedDiskSize -lt 1 -or $parsedDiskSize -gt 65536) {
                        throw [System.IO.InvalidDataException]::new('Azure VM returned an invalid disk size.')
                    }
                    $diskSize = $parsedDiskSize
                }
                $caching = if ([string]$disk.Source.caching -in @('None', 'ReadOnly', 'ReadWrite')) {
                    [string]$disk.Source.caching
                }
                else {
                    $null
                }
                $storageAccountType = [string]$disk.Source.managedDisk.storageAccountType
                if ($storageAccountType -notin @(
                        'Standard_LRS', 'StandardSSD_LRS', 'Premium_LRS', 'UltraSSD_LRS',
                        'Premium_ZRS', 'StandardSSD_ZRS', 'PremiumV2_LRS'
                    )) {
                    $storageAccountType = $null
                }
                $diffDiskOption = [string]$disk.Source.diffDiskSettings.option
                if ($diffDiskOption -notin @('Local', 'None')) {
                    $diffDiskOption = $null
                }
                $writeAcceleratorEnabled = $null
                if ($null -ne $disk.Source.writeAcceleratorEnabled) {
                    $writeAcceleratorEnabled = [bool]$disk.Source.writeAcceleratorEnabled
                }
                $diskResults.Add([ordered]@{
                    DiskAlias = 'disk-{0:D3}' -f $diskIndex
                    Role = [string]$disk.Role
                    Lun = $disk.Lun
                    Caching = $caching
                    DiskSizeGB = $diskSize
                    ManagedDisk = ($null -ne $disk.Source.managedDisk)
                    StorageAccountType = $storageAccountType
                    WriteAcceleratorEnabled = $writeAcceleratorEnabled
                    DiffDiskOption = $diffDiskOption
                })
            }
            $diskStatus = 'Succeeded'
        }
        catch {
            $diskError = $_
            $diskErrorCode = $_.Exception.GetType().FullName
            $diskResults.Clear()
        }
        if ($diskError) {
            Complete-SsasHealthExecutionOperation -Operation $diskStep -ErrorRecord $diskError
        }
        else {
            Complete-SsasHealthExecutionOperation -Operation $diskStep -Status Succeeded
        }

        $networkStep = Enter-SsasHealthExecutionOperation -TrackingScope $operation `
            -OperationCode 'Collect.AzureEvidence.ReadNetwork' -Name 'Read VM network interfaces' -Mandatory $false
        $networkReferences = @()
        if ($null -ne $vmResponse) {
            $networkReferences = @($vmResponse.properties.networkProfile.networkInterfaces)
        }
        if ($networkReferences.Count -gt 16) {
            $networkErrorCode = 'TooManyNetworkInterfaces'
        }
        elseif ($networkReferences.Count -eq 0) {
            $networkErrorCode = if ($vmErrorCode) { $vmErrorCode } else { 'NoNetworkInterfacesReturned' }
        }
        else {
            for ($interfaceIndex = 0; $interfaceIndex -lt $networkReferences.Count; $interfaceIndex++) {
                $CancellationToken.ThrowIfCancellationRequested()
                $interfaceAlias = 'nic-{0:D3}' -f ($interfaceIndex + 1)
                $networkReference = $networkReferences[$interfaceIndex]
                $interfaceStep = Enter-SsasHealthExecutionOperation -TrackingScope $operation `
                    -OperationCode 'Collect.AzureEvidence.ReadNetworkInterface' -Name "Read network interface $interfaceAlias" -Mandatory $false
                $interfaceError = $null
                try {
                    $networkResourceId = [string]$networkReference.id
                    if (-not (Test-SsasHealthAzureNetworkInterfaceResourceId -ResourceId $networkResourceId -ParentVmResourceId $ResourceId)) {
                        throw [System.IO.InvalidDataException]::new('Azure VM returned an invalid network interface reference.')
                    }
                    $remainingSeconds = $maximumRequestBudgetSeconds - [int][Math]::Ceiling($clock.Elapsed.TotalSeconds)
                    if ($remainingSeconds -le 0) {
                        throw [System.TimeoutException]::new('Azure request budget was exhausted.')
                    }
                    $CancellationToken.ThrowIfCancellationRequested()
                    $networkUri = "https://management.azure.com$networkResourceId`?api-version=$networkInterfaceApiVersion"
                    $networkResponse = Invoke-RestMethod -Method Get -Uri $networkUri -Headers $headers `
                        -TimeoutSec ([Math]::Min($requestTimeoutSeconds, $remainingSeconds)) -ErrorAction Stop
                    if ($null -eq $networkResponse -or [string]$networkResponse.id -ine $networkResourceId) {
                        throw [System.IO.InvalidDataException]::new('Azure network interface response did not match its VM reference.')
                    }
                    if ($null -eq $networkResponse.properties -or
                        $null -eq $networkResponse.properties.PSObject.Properties['ipConfigurations']) {
                        throw [System.IO.InvalidDataException]::new('Azure network interface response omitted its IP configuration collection.')
                    }
                    $ipConfigurations = @($networkResponse.properties.ipConfigurations)
                    if ($ipConfigurations.Count -gt 256) {
                        throw [System.IO.InvalidDataException]::new('Azure network interface returned an excessive number of IP configurations.')
                    }
                    $subnetConfigured = $false
                    $publicIpConfigured = $false
                    foreach ($ipConfiguration in $ipConfigurations) {
                        if (-not [string]::IsNullOrWhiteSpace([string]$ipConfiguration.properties.subnet.id)) {
                            $subnetConfigured = $true
                        }
                        if (-not [string]::IsNullOrWhiteSpace([string]$ipConfiguration.properties.publicIPAddress.id)) {
                            $publicIpConfigured = $true
                        }
                    }
                    $primary = $null
                    if ($null -ne $networkReference.properties.primary) {
                        $primary = [bool]$networkReference.properties.primary
                    }
                    $acceleratedNetworkingEnabled = $null
                    if ($null -ne $networkResponse.properties.enableAcceleratedNetworking) {
                        $acceleratedNetworkingEnabled = [bool]$networkResponse.properties.enableAcceleratedNetworking
                    }
                    $ipForwardingEnabled = $null
                    if ($null -ne $networkResponse.properties.enableIPForwarding) {
                        $ipForwardingEnabled = [bool]$networkResponse.properties.enableIPForwarding
                    }
                    $networkResults.Add([ordered]@{
                        InterfaceAlias = $interfaceAlias
                        Primary = $primary
                        AcceleratedNetworkingEnabled = $acceleratedNetworkingEnabled
                        IpForwardingEnabled = $ipForwardingEnabled
                        SubnetConfigured = $subnetConfigured
                        PublicIpConfigured = $publicIpConfigured
                        NetworkSecurityGroupConfigured = -not [string]::IsNullOrWhiteSpace(
                            [string]$networkResponse.properties.networkSecurityGroup.id
                        )
                        Status = 'Succeeded'
                    })
                }
                catch {
                    $interfaceError = $_
                    $networkFailures.Add([ordered]@{
                        InterfaceAlias = $interfaceAlias
                        ErrorCode = $_.Exception.GetType().FullName
                    })
                }
                finally {
                    if ($interfaceError) {
                        Complete-SsasHealthExecutionOperation -Operation $interfaceStep -ErrorRecord $interfaceError
                    }
                    else {
                        Complete-SsasHealthExecutionOperation -Operation $interfaceStep -Status Succeeded
                    }
                }
            }
            if ($networkFailures.Count -eq 0) {
                $networkStatus = 'Succeeded'
            }
            elseif ($networkResults.Count -gt 0) {
                $networkStatus = 'Partial'
            }
            else {
                $networkStatus = 'Failed'
                $networkErrorCode = 'AllNetworkInterfacesFailed'
            }
        }
        if ($networkReferences.Count -eq 0 -or $networkStatus -eq 'Failed') {
            Complete-SsasHealthExecutionOperation -Operation $networkStep -Status Failed -StatusReasonCode $networkErrorCode
        }
        else {
            Complete-SsasHealthExecutionOperation -Operation $networkStep -Status $networkStatus
        }

        $extensionsStep = Enter-SsasHealthExecutionOperation -TrackingScope $operation `
            -OperationCode 'Collect.AzureEvidence.ReadExtensions' -Name 'Read VM extensions' -Mandatory $false
        $extensionsError = $null
        try {
            $remainingSeconds = $maximumRequestBudgetSeconds - [int][Math]::Ceiling($clock.Elapsed.TotalSeconds)
            if ($remainingSeconds -le 0) {
                throw [System.TimeoutException]::new('Azure request budget was exhausted.')
            }
            $CancellationToken.ThrowIfCancellationRequested()
            $extensionsUri = "https://management.azure.com$ResourceId/extensions?api-version=$vmApiVersion"
            $extensionsResponse = Invoke-RestMethod -Method Get -Uri $extensionsUri -Headers $headers `
                -TimeoutSec ([Math]::Min($requestTimeoutSeconds, $remainingSeconds)) -ErrorAction Stop
            $extensionValuesProperty = if ($null -ne $extensionsResponse) {
                $extensionsResponse.PSObject.Properties['value']
            }
            if ($null -eq $extensionsResponse -or $null -eq $extensionValuesProperty -or
                $extensionValuesProperty.Value -isnot [System.Array] -or
                -not [string]::IsNullOrWhiteSpace([string]$extensionsResponse.nextLink)) {
                throw [System.IO.InvalidDataException]::new('Azure VM extensions response was incomplete or paginated.')
            }
            $rawExtensions = @($extensionsResponse.value)
            if ($rawExtensions.Count -gt 64) {
                throw [System.IO.InvalidDataException]::new('Azure VM returned an excessive number of extensions.')
            }
            $extensionIndex = 0
            foreach ($extension in $rawExtensions) {
                if ($null -eq $extension -or $null -eq $extension.properties) {
                    throw [System.IO.InvalidDataException]::new('Azure VM extensions response contained an incomplete item.')
                }
                $extensionIndex++
                $extensionProperties = $extension.properties
                $publisher = [string]$extensionProperties.publisher
                if ($publisher -notmatch '^[A-Za-z0-9._-]{1,128}$') { $publisher = $null }
                $extensionType = [string]$extensionProperties.type
                if ($extensionType -notmatch '^[A-Za-z0-9._-]{1,128}$') { $extensionType = $null }
                $version = [string]$extensionProperties.typeHandlerVersion
                if ($version -notmatch '^[A-Za-z0-9._+-]{1,64}$') { $version = $null }
                $provisioningStateValue = [string]$extensionProperties.provisioningState
                if ($provisioningStateValue -notmatch '^[A-Za-z0-9._-]{1,64}$') { $provisioningStateValue = $null }
                $autoUpgradeMinorVersion = $null
                if ($null -ne $extensionProperties.autoUpgradeMinorVersion) {
                    $autoUpgradeMinorVersion = [bool]$extensionProperties.autoUpgradeMinorVersion
                }
                $enableAutomaticUpgrade = $null
                if ($null -ne $extensionProperties.enableAutomaticUpgrade) {
                    $enableAutomaticUpgrade = [bool]$extensionProperties.enableAutomaticUpgrade
                }
                $extensionResults.Add([ordered]@{
                    ExtensionAlias = 'extension-{0:D3}' -f $extensionIndex
                    Publisher = $publisher
                    Type = $extensionType
                    Version = $version
                    AutoUpgradeMinorVersion = $autoUpgradeMinorVersion
                    EnableAutomaticUpgrade = $enableAutomaticUpgrade
                    ProvisioningState = $provisioningStateValue
                })
            }
            $extensionStatus = 'Succeeded'
        }
        catch {
            $extensionsError = $_
            $extensionErrorCode = $_.Exception.GetType().FullName
            $extensionResults.Clear()
        }
        if ($extensionsError) {
            Complete-SsasHealthExecutionOperation -Operation $extensionsStep -ErrorRecord $extensionsError
        }
        else {
            Complete-SsasHealthExecutionOperation -Operation $extensionsStep -Status Succeeded
        }
        $CancellationToken.ThrowIfCancellationRequested()

        $completedMetrics = 0
        foreach ($metric in $metricCatalog) {
            $CancellationToken.ThrowIfCancellationRequested()
            Write-SsasHealthExecutionProgress -Operation $operation -Completed $completedMetrics -Total $metricCatalog.Count -Unit Metrics
            $completedMetrics++
            $metricStep = Enter-SsasHealthExecutionOperation -TrackingScope $operation -OperationCode 'Collect.AzureEvidence.ReadMetric' `
                -Name "Read metric $([string]$metric.Name)" -Mandatory $false
            $metricError = $null
            $remainingSeconds = $maximumRequestBudgetSeconds - [int][Math]::Ceiling($clock.Elapsed.TotalSeconds)
            if ($remainingSeconds -le 0) {
                Complete-SsasHealthExecutionOperation -Operation $metricStep -Status Failed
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
                $metricError = $_
                $metricSamples.Clear()
                $metricUnit = $null
                $metricFailures.Add([ordered]@{
                    MetricName = [string]$metric.Name
                    ErrorCode = $metricErrorCode
                })
            }
            if ($metricError) {
                Complete-SsasHealthExecutionOperation -Operation $metricStep -ErrorRecord $metricError
            }
            elseif ($metricStatus -eq 'NotAvailable') {
                Complete-SsasHealthExecutionOperation -Operation $metricStep -Status NotApplicable -StatusReasonCode MetricNotAvailable
            }
            else {
                Complete-SsasHealthExecutionOperation -Operation $metricStep -Status $metricStatus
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
        Write-SsasHealthExecutionProgress -Operation $operation -Completed $completedMetrics -Total $metricCatalog.Count -Unit Metrics -Force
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
        SchemaVersion = '1.1.0'
        RunId = $RunId
        ServerId = $ServerId
        InstanceId = $InstanceId
        CollectionMode = 'Direct'
        CaptureId = $captureId
        EvidenceKind = 'azure'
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
        SchemaVersion = '1.1.0'
        RunId = $RunId
        ServerId = $ServerId
        InstanceId = $InstanceId
        CollectionMode = 'Direct'
        CaptureId = $captureId
        EvidenceKind = 'azure'
        CapturedAtUtc = $capturedAtUtc
        WindowStartUtc = $startUtc.ToString('o')
        WindowEndUtc = $endUtc.ToString('o')
        Interval = 'PT5M'
        Status = $metricsStatus
        Metrics = @($metricResults.ToArray())
        Failures = @($metricFailures.ToArray())
    }
    $disksEvidence = [ordered]@{
        SchemaVersion = '1.0.0'
        RunId = $RunId
        ServerId = $ServerId
        InstanceId = $InstanceId
        CollectionMode = 'Direct'
        CaptureId = $captureId
        EvidenceKind = 'azure'
        CapturedAtUtc = $capturedAtUtc
        Status = $diskStatus
        Disks = @($diskResults.ToArray())
        ErrorCode = $diskErrorCode
    }
    $networkEvidence = [ordered]@{
        SchemaVersion = '1.0.0'
        RunId = $RunId
        ServerId = $ServerId
        InstanceId = $InstanceId
        CollectionMode = 'Direct'
        CaptureId = $captureId
        EvidenceKind = 'azure'
        CapturedAtUtc = $capturedAtUtc
        Status = $networkStatus
        Interfaces = @($networkResults.ToArray())
        Failures = @($networkFailures.ToArray())
        ErrorCode = $networkErrorCode
    }
    $extensionsEvidence = [ordered]@{
        SchemaVersion = '1.0.0'
        RunId = $RunId
        ServerId = $ServerId
        InstanceId = $InstanceId
        CollectionMode = 'Direct'
        CaptureId = $captureId
        EvidenceKind = 'azure'
        CapturedAtUtc = $capturedAtUtc
        Status = $extensionStatus
        Extensions = @($extensionResults.ToArray())
        ErrorCode = $extensionErrorCode
    }
    $artifacts = @(
        [pscustomobject]@{
            Path = $vmOutputPath; FileName = 'vm-inventory.json'; SchemaName = 'azure-vm-evidence.schema.json'; Payload = $vmEvidence
        },
        [pscustomobject]@{
            Path = $metricsOutputPath; FileName = 'monitor-metrics.json'; SchemaName = 'azure-monitor-metrics.schema.json'; Payload = $metricsEvidence
        },
        [pscustomobject]@{
            Path = $disksOutputPath; FileName = 'disks.json'; SchemaName = 'azure-disks.schema.json'; Payload = $disksEvidence
        },
        [pscustomobject]@{
            Path = $networkOutputPath; FileName = 'network.json'; SchemaName = 'azure-network.schema.json'; Payload = $networkEvidence
        },
        [pscustomobject]@{
            Path = $extensionsOutputPath; FileName = 'extensions.json'; SchemaName = 'azure-extensions.schema.json'; Payload = $extensionsEvidence
        }
    )
    $outputBytes = 0
    foreach ($artifact in $artifacts) {
        $artifact | Add-Member -NotePropertyName Json -NotePropertyValue (ConvertTo-Json -InputObject $artifact.Payload -Depth 100)
        $outputBytes += [System.Text.Encoding]::UTF8.GetByteCount([string]$artifact.Json)
        $schemaPath = Join-Path $PSScriptRoot "../../../schemas/raw/$($artifact.SchemaName)"
        if (-not (Test-Json -Json $artifact.Json -SchemaFile $schemaPath -ErrorAction Stop)) {
            throw [System.IO.InvalidDataException]::new("Azure $($artifact.FileName) evidence does not match its schema.")
        }
    }
    if ($outputBytes -gt 8388608) {
        throw [System.IO.InvalidDataException]::new('Azure evidence exceeds the 8 MiB output limit.')
    }
    $temporaryPaths = [System.Collections.Generic.List[string]]::new()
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
        if (@($artifacts | Where-Object { Test-Path -LiteralPath $_.Path }).Count -gt 0) {
            throw [System.IO.IOException]::new('Azure evidence already exists for this server; refusing to overwrite it.')
        }
        foreach ($artifact in $artifacts) {
            $temporaryPath = Join-Path $outputDirectory ".$captureId.$($artifact.FileName).tmp"
            $temporaryPaths.Add($temporaryPath)
            [System.IO.File]::WriteAllText($temporaryPath, [string]$artifact.Json, [System.Text.UTF8Encoding]::new($false))
        }
        for ($artifactIndex = 0; $artifactIndex -lt $artifacts.Count; $artifactIndex++) {
            [System.IO.File]::Move($temporaryPaths[$artifactIndex], $artifacts[$artifactIndex].Path)
            $publishedPaths.Add($artifacts[$artifactIndex].Path)
        }
    }
    catch {
        foreach ($publishedPath in $publishedPaths) {
            Remove-Item -LiteralPath $publishedPath -Force -ErrorAction Stop
        }
        throw
    }
    finally {
        foreach ($temporaryPath in $temporaryPaths) {
            if (Test-Path -LiteralPath $temporaryPath -PathType Leaf) {
                Remove-Item -LiteralPath $temporaryPath -Force -ErrorAction Stop
            }
        }
    }

    $resourceStatuses = @($vmStatus, $metricsStatus, $diskStatus, $networkStatus, $extensionStatus)
    $overallStatus = if (@($resourceStatuses | Where-Object { $_ -ne 'Succeeded' }).Count -eq 0) {
        'Succeeded'
    }
    elseif (@($resourceStatuses | Where-Object { $_ -ne 'Failed' }).Count -eq 0) {
        'Failed'
    }
    else {
        'Partial'
    }
    $networkFailureCount = if ($networkStatus -eq 'Succeeded') {
        0
    }
    elseif ($networkFailures.Count -gt 0) {
        $networkFailures.Count
    }
    else {
        1
    }
    [pscustomobject]@{
        CollectorName = 'Get-SsasHealthAzureVMEvidence'
        CaptureId = $captureId
        RunId = $RunId
        ServerId = $ServerId
        InstanceId = $InstanceId
        Status = $overallStatus
        VmStatus = $vmStatus
        MetricsStatus = $metricsStatus
        DiskStatus = $diskStatus
        NetworkStatus = $networkStatus
        ExtensionStatus = $extensionStatus
        MetricCount = $metricCatalog.Count
        DiskCount = $diskResults.Count
        NetworkInterfaceCount = $networkResults.Count
        ExtensionCount = $extensionResults.Count
        FailureCount = $metricFailures.Count + [int]($vmStatus -eq 'Failed') +
            [int]($diskStatus -eq 'Failed') + $networkFailureCount + [int]($extensionStatus -eq 'Failed')
        OutputBytes = $outputBytes
    }
}
