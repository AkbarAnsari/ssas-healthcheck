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
    $sample = [ordered]@{
        ServerId = $server.ServerId
        InstanceId = $server.InstanceId
        Platform = $server.Platform
        Synthetic = $true
        Observation = 'Illustrative only; not customer evidence.'
    }
    foreach ($kind in @('host', 'ssas/dmv', 'ssas/model')) {
        $directory = Join-Path $base $kind
        $null = New-Item -ItemType Directory -Path $directory -Force
        $file = Join-Path $directory "$($kind.Replace('/','-')).json"
        $sample['EvidenceKind'] = $kind
        $sample | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $file -Encoding utf8
    }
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

if ($OmitOnPremModel) {
    Remove-Item -LiteralPath (Join-Path $root "runs/$runId/SYN-ONPREM-01/ssas/model") -Recurse -Force
}

$modulePath = Join-Path $PSScriptRoot '../src/ABFRL.SSAS.HealthCheck/ABFRL.SSAS.HealthCheck.psd1'
Import-Module $modulePath -Force
New-ABFRLEvidenceManifest -PackageRoot $root -RunId $runId | Out-Null
Write-Output "Synthetic package created at $root"
