[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [string] $OutputRoot,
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
        ServerId = 'SYN-ONPREM-01'; InstanceId = 'SYN-ONPREM-01\TABULAR'; Platform = 'OnPremises'
        HostName = 'syn-onprem-01.example.invalid'; SSASInstance = 'TABULAR'; AzureResourceId = ''
        Environment = 'Synthetic'; Owner = 'Example team'
    },
    [pscustomobject]@{
        ServerId = 'SYN-AZURE-01'; InstanceId = 'SYN-AZURE-01\TABULAR'; Platform = 'AzureVM'
        HostName = 'syn-azure-01.example.invalid'; SSASInstance = 'TABULAR'
        AzureResourceId = '/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/synthetic/providers/Microsoft.Compute/virtualMachines/syn-azure-01'
        Environment = 'Synthetic'; Owner = 'Example team'
    }
)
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
        [ordered]@{ Component = $name; ClassName = 'Synthetic'; Required = $true; Status = 'Succeeded'; RecordCount = 1 }
    }
    [ordered]@{
        SchemaVersion = '1.0.0'; RunId = $runId; ServerId = $server.ServerId; InstanceId = $server.InstanceId
        TargetComputerName = $server.HostName; CollectedAtUtc = $capturedAtUtc
        OperatingSystem = @(@{ Caption = 'Synthetic Windows' }); ComputerSystem = @(@{ SystemType = 'Synthetic' })
        Processors = @(@{ Name = 'Synthetic CPU' }); PageFiles = @(); RelevantServices = @()
        NetworkAdapters = @(); TimeZone = @(); Components = @($components)
        RedactionState = 'Applied'; Status = 'Succeeded'
    } | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath (Join-Path $hostPath 'host-config.json') -Encoding utf8
    [ordered]@{
        SchemaVersion = '1.0.0'; RunId = $runId; ServerId = $server.ServerId; InstanceId = $server.InstanceId
        CollectedAtUtc = $capturedAtUtc; Volumes = @(@{ DeviceID = 'S:' }); PageFiles = @(); Status = 'Succeeded'
    } | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath (Join-Path $hostPath 'storage-config.json') -Encoding utf8
    [ordered]@{
        CollectorName = 'Get-SsasHealthWindowsHostEvidence'; CollectorVersion = '0.1.0'; SchemaVersion = '1.0.0'
        RunId = $runId; ServerId = $server.ServerId; InstanceId = $server.InstanceId
        CollectionMode = 'Direct'; Status = 'Succeeded'; CollectedAtUtc = $capturedAtUtc
        Components = @($components); HostConfigPath = (Join-Path $hostPath 'host-config.json')
        StorageConfigPath = (Join-Path $hostPath 'storage-config.json'); OutputPath = $hostPath
    } | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath (Join-Path $hostPath 'collector-status.json') -Encoding utf8

    $catalogName = 'SyntheticModel'
    $catalogHash = [System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::UTF8.GetBytes($catalogName))
    $catalogDirectory = 'catalog-' + [Convert]::ToHexString($catalogHash).ToLowerInvariant().Substring(0, 16)
    $rowsets = @(
        @{ Name = 'DBSCHEMA_CATALOGS'; Catalog = $null; Xml = '<root><row><CATALOG_NAME>SyntheticModel</CATALOG_NAME></row></root>' },
        @{ Name = 'DISCOVER_PROPERTIES'; Catalog = $null; Xml = '<root><row><Name>Synthetic</Name></row></root>' }
    )
    if (-not ($OmitOnPremModel -and $server.Platform -eq 'OnPremises')) {
        $rowsets += @{ Name = 'TMSCHEMA_MODEL'; Catalog = $catalogName; Xml = '<root><row><Name>SyntheticModel</Name></row></root>' }
    }
    $rowsetResults = foreach ($rowset in $rowsets) {
        $directory = if ($rowset.Catalog) { Join-Path $dmvPath $catalogDirectory } else { $dmvPath }
        $null = New-Item -ItemType Directory -Path $directory -Force
        $file = Join-Path $directory "$($rowset.Name).xml"
        [System.IO.File]::WriteAllText($file, $rowset.Xml, [System.Text.UTF8Encoding]::new($false))
        [ordered]@{
            Rowset = $rowset.Name; CatalogName = $rowset.Catalog
            Required = $rowset.Name -in @('DBSCHEMA_CATALOGS', 'DISCOVER_PROPERTIES')
            Status = 'Succeeded'; RowCount = 1; ErrorCode = $null
            Sha256 = (Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash.ToLowerInvariant()
            SourceCommandId = "DMV-$($rowset.Name)-v1"
        }
    }
    [ordered]@{
        CollectorName = 'Get-SsasHealthSSASDmvEvidence'; CollectorVersion = '0.1.0'; SchemaVersion = '1.0.0'
        RunId = $runId; ServerId = $server.ServerId; InstanceId = $server.InstanceId
        CollectionMode = 'Direct'; Status = 'Succeeded'; CollectedAtUtc = $capturedAtUtc
        Rowsets = @($rowsetResults); OutputPath = $dmvPath
    } | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath (Join-Path $dmvPath 'collector-status.json') -Encoding utf8
    if ($server.Platform -eq 'AzureVM' -and -not $OmitAzureEvidence) {
        $directory = Join-Path $base 'azure'
        $null = New-Item -ItemType Directory -Path $directory -Force
        $captureId = 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa'
        $capturedAtUtc = '2026-01-15T12:00:00.0000000Z'
        $azureVmEvidence = [ordered]@{
            SchemaVersion = '1.0.0'
            RunId = $runId
            ServerId = $server.ServerId
            InstanceId = $server.InstanceId
            CollectionMode = 'OfflineExport'
            CaptureId = $captureId
            EvidenceKind = 'azure'
            ResourceId = $server.AzureResourceId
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
            @{ Name = 'Percentage CPU'; Aggregation = 'Average'; Unit = 'Percent' },
            @{ Name = 'Network In Total'; Aggregation = 'Total'; Unit = 'Bytes' },
            @{ Name = 'Network Out Total'; Aggregation = 'Total'; Unit = 'Bytes' },
            @{ Name = 'Disk Read Bytes'; Aggregation = 'Total'; Unit = 'Bytes' },
            @{ Name = 'Disk Write Bytes'; Aggregation = 'Total'; Unit = 'Bytes' },
            @{ Name = 'Disk Read Operations/Sec'; Aggregation = 'Average'; Unit = 'CountPerSecond' },
            @{ Name = 'Disk Write Operations/Sec'; Aggregation = 'Average'; Unit = 'CountPerSecond' }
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
            SchemaVersion = '1.0.0'
            RunId = $runId
            ServerId = $server.ServerId
            InstanceId = $server.InstanceId
            CollectionMode = 'OfflineExport'
            CaptureId = $captureId
            EvidenceKind = 'azure'
            ResourceId = $server.AzureResourceId
            CapturedAtUtc = $capturedAtUtc
            WindowStartUtc = '2026-01-15T11:00:00.0000000Z'
            WindowEndUtc = $capturedAtUtc
            Interval = 'PT5M'
            Status = 'Succeeded'
            Metrics = @($azureMetrics)
            Failures = @()
        } | ConvertTo-Json -Depth 10 |
            Set-Content -LiteralPath (Join-Path $directory 'monitor-metrics.json') -Encoding utf8
    }
}

$modulePath = Join-Path $PSScriptRoot '../src/SSAS.HealthCheck/SSAS.HealthCheck.psd1'
Import-Module $modulePath -Force
New-SsasHealthEvidenceManifest -PackageRoot $root -RunId $runId | Out-Null
Write-Output "Synthetic package created at $root"
