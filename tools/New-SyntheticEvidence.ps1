<#
.SYNOPSIS
Creates two clearly synthetic server fixtures and a sealed offline evidence package.
.DESCRIPTION
Writes only to a new/empty output location and never connects to a target.
Fixture measurements and fixed timestamps are illustrative, not customer data.
.PARAMETER SingleServer
Creates only the OnPremises fixture for a small offline installation smoke test.
.EXAMPLE
.\tools\New-SyntheticEvidence.ps1 -OutputRoot .\out\SyntheticReview
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [string] $OutputRoot,
    [switch] $SingleServer,
    [switch] $OmitOnPremModel,
    [switch] $OmitAzureEvidence
)

$ErrorActionPreference = 'Stop'
$root = [System.IO.Path]::GetFullPath($OutputRoot)
if (Test-Path -LiteralPath $root) {
    if (@(Get-ChildItem -LiteralPath $root -Force).Count -gt 0) {
        throw "Output directory must be empty: $root"
    }
}
$null = New-Item -ItemType Directory -Path $root -Force

$runId = 'synthetic-pilot-001'
$inventory = @(
    [pscustomobject]@{
        ServerId = 'SYN-ONPREM-01'; InstanceId = 'instance-0001'; Platform = 'OnPremises'
    },
    [pscustomobject]@{
        ServerId = 'SYN-AZURE-01'; InstanceId = 'instance-0002'; Platform = 'AzureVM'
    }
)
if ($SingleServer) { $inventory = @($inventory | Where-Object Platform -eq 'OnPremises') }
$inventory | Export-Csv -LiteralPath (Join-Path $root 'inventory.csv') -Encoding utf8
$package = [ordered]@{
    PackageSchemaVersion = '1.0.0'
    PackageVersion       = '0.1.0'
    RunId                = $runId
    CollectionMode       = 'OfflineExport'
    CreatedAtUtc         = '2026-01-15T12:00:00.0000000Z'
}
$package | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $root 'package.json') -Encoding utf8

foreach ($server in $inventory) {
    $base = Join-Path $root "runs/$runId/$($server.ServerId)"
    $capturedAtUtc = '2026-01-15T12:00:00.0000000Z'
    $hostPath = Join-Path $base 'host'
    $dmvPath = Join-Path $base 'ssas/dmv'
    $null = New-Item -ItemType Directory -Path $hostPath, $dmvPath -Force
    $components = foreach ($name in @('operating-system', 'computer-system', 'processors', 'volumes')) {
        [ordered]@{ Component = $name; Required = $true; Status = 'Succeeded'; RecordCount = 1 }
    }
    [ordered]@{
        SchemaVersion = '1.1.0'; RunId = $runId; ServerId = $server.ServerId; InstanceId = $server.InstanceId
        CollectedAtUtc = $capturedAtUtc
        OperatingSystem = @([ordered]@{ Caption = 'Synthetic Windows'; Version = '10.0'; BuildNumber = '20348'; OSArchitecture = '64-bit'; LastBootUpTime = $capturedAtUtc; TotalVisibleMemorySize = 8388608 })
        ComputerSystem = @([ordered]@{ NumberOfProcessors = 1; NumberOfLogicalProcessors = 4; HypervisorPresent = $true; PCSystemType = 2 })
        Processors = @([ordered]@{ NumberOfCores = 4; NumberOfLogicalProcessors = 4; MaxClockSpeed = 3000 })
        PageFiles = @(); RelevantServices = @()
        NetworkAdapters = @(); TimeZone = @([ordered]@{ Bias = 0 }); Components = @($components)
        RedactionState = 'Applied'; Status = 'Succeeded'
    } | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath (Join-Path $hostPath 'host-config.json') -Encoding utf8
    [ordered]@{
        SchemaVersion = '1.1.0'; RunId = $runId; ServerId = $server.ServerId; InstanceId = $server.InstanceId
        CollectedAtUtc = $capturedAtUtc; Volumes = @([ordered]@{ FileSystem = 'NTFS'; DriveType = 3; Size = 1000000000; FreeSpace = 500000000 }); PageFiles = @(); Status = 'Succeeded'
    } | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath (Join-Path $hostPath 'storage-config.json') -Encoding utf8
    [ordered]@{
        CollectorName = 'Get-SsasHealthWindowsHostEvidence'; CollectorVersion = '0.1.0'; SchemaVersion = '1.1.0'
        RunId = $runId; ServerId = $server.ServerId; InstanceId = $server.InstanceId
        CollectionMode = 'Direct'; Status = 'Succeeded'; CollectedAtUtc = $capturedAtUtc
        Components = @($components)
    } | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath (Join-Path $hostPath 'collector-status.json') -Encoding utf8

    $catalogId = 'catalog-0001'
    $catalogDirectory = $catalogId
    $rowsets = @(
        [ordered]@{ Name = 'DBSCHEMA_CATALOGS'; Catalog = $null; CatalogId = $null; Xml = "<root><row><CATALOG_ID>$catalogId</CATALOG_ID></row></root>" },
        [ordered]@{ Name = 'DISCOVER_PROPERTIES'; Catalog = $null; CatalogId = $null; Xml = '<root><row><PropertyName>ProductVersion</PropertyName><Value>16.0.1000</Value></row></root>' }
    )
    if (-not ($OmitOnPremModel -and $server.Platform -eq 'OnPremises')) {
        $rowsets += [ordered]@{ Name = 'TMSCHEMA_MODEL'; Catalog = $catalogId; CatalogId = $catalogId; Xml = '<root><row><DefaultMode>Import</DefaultMode></row></root>' }
    }
    $rowsetResults = foreach ($rowset in $rowsets) {
        $directory = if ($rowset.Catalog) { Join-Path $dmvPath $catalogDirectory } else { $dmvPath }
        $null = New-Item -ItemType Directory -Path $directory -Force
        $file = Join-Path $directory "$($rowset.Name).xml"
        [System.IO.File]::WriteAllText($file, $rowset.Xml, [System.Text.UTF8Encoding]::new($false))
        [ordered]@{
            Rowset = $rowset.Name; CatalogId = $rowset.CatalogId
            RedactionState = 'Checked'; ExcludedFieldCount = 0; RedactedFieldCount = 0; EvidenceId = $null
            Required = $rowset.Name -in @('DBSCHEMA_CATALOGS', 'DISCOVER_PROPERTIES')
            Status = 'Succeeded'; RowCount = 1; ErrorCode = $null
            ErrorMessage = $null
            Sha256 = (Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash.ToLowerInvariant()
            SourceCommandId = "DMV-$($rowset.Name)-v1"
        }
    }
    [ordered]@{
        CollectorName = 'Get-SsasHealthSSASDmvEvidence'; CollectorVersion = '0.1.0'; SchemaVersion = '1.1.0'
        RunId = $runId; ServerId = $server.ServerId; InstanceId = $server.InstanceId
        CollectionMode = 'Direct'; Status = 'Succeeded'; CollectedAtUtc = $capturedAtUtc
        Rowsets = @($rowsetResults)
    } | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath (Join-Path $dmvPath 'collector-status.json') -Encoding utf8
    if ($server.Platform -eq 'AzureVM' -and -not $OmitAzureEvidence) {
        $directory = Join-Path $base 'azure'
        $null = New-Item -ItemType Directory -Path $directory -Force
        $captureId = 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa'
        $capturedAtUtc = '2026-01-15T12:00:00.0000000Z'
        $azureVmEvidence = [ordered]@{
            SchemaVersion = '1.1.0'
            RunId = $runId
            ServerId = $server.ServerId
            InstanceId = $server.InstanceId
            CollectionMode = 'OfflineExport'
            CaptureId = $captureId
            EvidenceKind = 'azure'
            CapturedAtUtc = $capturedAtUtc
            Status = 'Succeeded'
            Region = 'synthetic-region'
            VmSize = 'Standard_D4s_v5'
            OsType = 'Windows'
            PowerState = 'PowerState/running'
            ProvisioningState = 'Succeeded'
            ErrorCode = $null
        }
        $azureVmEvidence | ConvertTo-Json -Depth 10 |
            Set-Content -LiteralPath (Join-Path $directory 'vm-inventory.json') -Encoding utf8

        $metricSpecifications = @(
            [ordered]@{ Name = 'Percentage CPU'; Aggregation = 'Average'; Unit = 'Percent' },
            [ordered]@{ Name = 'Network In Total'; Aggregation = 'Total'; Unit = 'Bytes' },
            [ordered]@{ Name = 'Network Out Total'; Aggregation = 'Total'; Unit = 'Bytes' },
            [ordered]@{ Name = 'Disk Read Bytes'; Aggregation = 'Total'; Unit = 'Bytes' },
            [ordered]@{ Name = 'Disk Write Bytes'; Aggregation = 'Total'; Unit = 'Bytes' },
            [ordered]@{ Name = 'Disk Read Operations/Sec'; Aggregation = 'Average'; Unit = 'CountPerSecond' },
            [ordered]@{ Name = 'Disk Write Operations/Sec'; Aggregation = 'Average'; Unit = 'CountPerSecond' }
        )
        $azureMetrics = foreach ($metric in $metricSpecifications) {
            [ordered]@{
                MetricName = $metric.Name
                Aggregation = $metric.Aggregation
                Unit = $metric.Unit
                Status = 'Succeeded'
                Samples = @(
                    [ordered]@{
                        SeriesIndex = 0
                        TimestampUtc = $capturedAtUtc
                        Value = 0
                    }
                )
            }
        }
        [ordered]@{
            SchemaVersion = '1.1.0'
            RunId = $runId
            ServerId = $server.ServerId
            InstanceId = $server.InstanceId
            CollectionMode = 'OfflineExport'
            CaptureId = $captureId
            EvidenceKind = 'azure'
            CapturedAtUtc = $capturedAtUtc
            WindowStartUtc = '2026-01-15T11:00:00.0000000Z'
            WindowEndUtc = $capturedAtUtc
            Interval = 'PT5M'
            Status = 'Succeeded'
            Metrics = @($azureMetrics)
            Failures = @()
        } | ConvertTo-Json -Depth 10 |
            Set-Content -LiteralPath (Join-Path $directory 'monitor-metrics.json') -Encoding utf8

        [ordered]@{
            SchemaVersion = '1.0.0'
            RunId = $runId
            ServerId = $server.ServerId
            InstanceId = $server.InstanceId
            CollectionMode = 'OfflineExport'
            CaptureId = $captureId
            EvidenceKind = 'azure'
            CapturedAtUtc = $capturedAtUtc
            Status = 'Succeeded'
            Disks = @(
                [ordered]@{
                    DiskAlias = 'disk-001'
                    Role = 'OperatingSystem'
                    Lun = $null
                    Caching = 'ReadWrite'
                    DiskSizeGB = 128
                    ManagedDisk = $true
                    StorageAccountType = 'Premium_LRS'
                    WriteAcceleratorEnabled = $false
                    DiffDiskOption = $null
                }
            )
            ErrorCode = $null
        } | ConvertTo-Json -Depth 10 |
            Set-Content -LiteralPath (Join-Path $directory 'disks.json') -Encoding utf8

        [ordered]@{
            SchemaVersion = '1.0.0'
            RunId = $runId
            ServerId = $server.ServerId
            InstanceId = $server.InstanceId
            CollectionMode = 'OfflineExport'
            CaptureId = $captureId
            EvidenceKind = 'azure'
            CapturedAtUtc = $capturedAtUtc
            Status = 'Succeeded'
            Interfaces = @(
                [ordered]@{
                    InterfaceAlias = 'nic-001'
                    Primary = $true
                    AcceleratedNetworkingEnabled = $false
                    IpForwardingEnabled = $false
                    SubnetConfigured = $true
                    PublicIpConfigured = $false
                    NetworkSecurityGroupConfigured = $true
                    Status = 'Succeeded'
                }
            )
            Failures = @()
            ErrorCode = $null
        } | ConvertTo-Json -Depth 10 |
            Set-Content -LiteralPath (Join-Path $directory 'network.json') -Encoding utf8

        [ordered]@{
            SchemaVersion = '1.0.0'
            RunId = $runId
            ServerId = $server.ServerId
            InstanceId = $server.InstanceId
            CollectionMode = 'OfflineExport'
            CaptureId = $captureId
            EvidenceKind = 'azure'
            CapturedAtUtc = $capturedAtUtc
            Status = 'Succeeded'
            Extensions = @(
                [ordered]@{
                    ExtensionAlias = 'extension-001'
                    Publisher = 'Synthetic.Publisher'
                    Type = 'SyntheticExtension'
                    Version = '1.0.0'
                    AutoUpgradeMinorVersion = $false
                    EnableAutomaticUpgrade = $false
                    ProvisioningState = 'Succeeded'
                }
            )
            ErrorCode = $null
        } | ConvertTo-Json -Depth 10 |
            Set-Content -LiteralPath (Join-Path $directory 'extensions.json') -Encoding utf8
    }
}

$modulePath = Join-Path $PSScriptRoot '../src/SSAS.HealthCheck/SSAS.HealthCheck.psd1'
Import-Module $modulePath -Force
New-SsasHealthEvidenceManifest -PackageRoot $root -RunId $runId | Out-Null
Write-Output "Synthetic package created at $root"
