BeforeAll {
    $modulePath = Join-Path $PSScriptRoot '../src/SSAS.HealthCheck/SSAS.HealthCheck.psd1'
    Import-Module $modulePath -Force
    $fixtureRoot = Join-Path $TestDrive 'EvidencePack'
    & (Join-Path $PSScriptRoot '../tools/New-SyntheticEvidence.ps1') -OutputRoot $fixtureRoot

    function New-SyntheticZipArchive {
        param(
            [Parameter(Mandatory)]
            [string] $Path,
            [Parameter(Mandatory)]
            [object[]] $Entries
        )

        Add-Type -AssemblyName System.IO.Compression
        $stream = [System.IO.File]::Open($Path, [System.IO.FileMode]::CreateNew)
        try {
            $zip = [System.IO.Compression.ZipArchive]::new($stream, [System.IO.Compression.ZipArchiveMode]::Create, $false)
            try {
                foreach ($specification in $Entries) {
                    $compression = if ($specification.CompressionLevel) {
                        [System.IO.Compression.CompressionLevel]::$($specification.CompressionLevel)
                    }

                    else {
                        [System.IO.Compression.CompressionLevel]::NoCompression
                    }
                    $entry = $zip.CreateEntry([string]$specification.Name, $compression)
                    if ($null -ne $specification.ExternalAttributes) {
                        $entry.ExternalAttributes = [int]$specification.ExternalAttributes
                    }
                    if ($null -ne $specification.Bytes) {
                        $bytes = [byte[]]$specification.Bytes
                    }
                    else {
                        $bytes = [System.Text.Encoding]::UTF8.GetBytes([string]$specification.Content)
                    }
                    $entryStream = $entry.Open()
                    try {
                        $entryStream.Write($bytes, 0, $bytes.Length)
                    }
                    finally {
                        $entryStream.Dispose()
                    }
                }

            }
            finally {
                $zip.Dispose()
            }
        }
        finally {
            $stream.Dispose()
        }
    }

    function Update-SyntheticManifestCommitment {
        param(
            [Parameter(Mandatory)]
            [string] $PackageRoot,
            [Parameter(Mandatory)]
            [object] $Manifest
        )

        $manifestPath = Join-Path $PackageRoot 'manifest.json'
        $Manifest | ConvertTo-Json -Depth 50 | Set-Content -LiteralPath $manifestPath
        $packagePath = Join-Path $PackageRoot 'package.json'
        $package = Get-Content -LiteralPath $packagePath -Raw | ConvertFrom-Json
        $package.ManifestSha256 = (Get-FileHash -LiteralPath $manifestPath -Algorithm SHA256).Hash.ToLowerInvariant()
        $package | ConvertTo-Json | Set-Content -LiteralPath $packagePath
    }

    function Set-SyntheticModelRowset {
        param([string] $ServerRoot, [System.Collections.IDictionary] $Rowsets)
        $dmvPath = Join-Path $ServerRoot 'ssas/dmv'
        $statusPath = Join-Path $dmvPath 'collector-status.json'
        $status = Get-Content -LiteralPath $statusPath -Raw | ConvertFrom-Json -AsHashtable
        $catalogName = 'SyntheticModel'
        $catalogId = 'catalog-0001'
        $catalogPath = Join-Path $dmvPath $catalogId
        foreach ($name in $Rowsets.Keys) {
            $file = Join-Path $catalogPath "$name.xml"
            $null = New-Item -ItemType Directory -Path $catalogPath -Force
            Set-Content -LiteralPath $file -Value $Rowsets[$name] -Encoding utf8
            $status.Rowsets = @($status.Rowsets | Where-Object { $_.Rowset -ne $name -or $_.CatalogId -ne $catalogId })
            $status.Rowsets += @{
                Rowset = $name; CatalogId = $catalogId; Required = $false
                Status = 'Succeeded'; RowCount = 1; EvidenceId = $null
                RedactionState = 'Checked'; ExcludedFieldCount = 0; RedactedFieldCount = 0
                ErrorCode = $null; ErrorMessage = $null
                Sha256 = (Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash.ToLowerInvariant()
                SourceCommandId = "DMV-$name-v1"
            }
        }
        $status | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $statusPath -Encoding utf8
    }

    function Write-SyntheticHostConfig {
        param(
            [Parameter(Mandatory)]
            [string] $Path,
            [Parameter(Mandatory)]
            [string] $RunId,
            [Parameter(Mandatory)]
            [string] $ServerId,
            [string] $InstanceId = 'instance-0001'
        )

        [ordered]@{
            SchemaVersion = '1.1.0'
            RunId = $RunId
            ServerId = $ServerId
            InstanceId = $InstanceId
            CollectedAtUtc = '2026-01-15T12:00:00.0000000Z'
            OperatingSystem = @()
            ComputerSystem = @()
            Processors = @()
            PageFiles = @()
            RelevantServices = @()
            NetworkAdapters = @()
            TimeZone = @()
            RedactionState = 'Applied'
            Status = 'Succeeded'
            Components = @()
        } | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $Path -Encoding utf8
    }

    function New-SyntheticEstateInventory {
        param(
            [Parameter(Mandatory)]
            [string] $Path,
            [string[]] $ServerIds = @('SYN-ESTATE-01', 'SYN-ESTATE-02')
        )

        $rows = foreach ($serverId in $ServerIds) {
            [pscustomobject]@{
                ServerId = $serverId
                InstanceId = "$serverId\TABULAR"
                Platform = 'OnPremises'
                HostName = "synthetic-$($serverId.ToLowerInvariant())"
                SSASInstance = "synthetic-$($serverId.ToLowerInvariant())\TABULAR"
                SqlAgentServer = ''
            }
        }
        $rows | Export-Csv -LiteralPath $Path -Encoding utf8
    }

    function Add-SyntheticDeepDiveEvidence {
        param(
            [Parameter(Mandatory)]
            [string] $PackageRoot,
            [string] $ServerId = 'SYN-ONPREM-01',
            [switch] $FailProcessorCounter
        )

        $packagePath = Join-Path $PackageRoot 'package.json'
        $package = Get-Content -LiteralPath $packagePath -Raw | ConvertFrom-Json
        $inventoryPath = Join-Path $PackageRoot 'inventory.csv'
        $inventory = @(Import-Csv -LiteralPath $inventoryPath)
        @($inventory | Where-Object ServerId -eq $ServerId) |
            Export-Csv -LiteralPath $inventoryPath -Encoding utf8
        $azureServerPath = Join-Path $PackageRoot "runs/$($package.RunId)/SYN-AZURE-01"
        if (Test-Path -LiteralPath $azureServerPath) {
            Remove-Item -LiteralPath $azureServerPath -Recurse -Force
        }
        $package.CollectionMode = 'Direct'
        $package | ConvertTo-Json | Set-Content -LiteralPath $packagePath -Encoding utf8
        $server = Import-Csv -LiteralPath (Join-Path $PackageRoot 'inventory.csv') |
            Where-Object ServerId -eq $ServerId |
            Select-Object -First 1
        $captureId = if ($FailProcessorCounter) { 'cccccccccccccccccccccccccccccccc' } else { 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb' }
        $catalogPath = Join-Path $PSScriptRoot '../queries/perf/windows-counters.json'
        $catalog = Get-Content -LiteralPath $catalogPath -Raw | ConvertFrom-Json
        $startedAt = [DateTime]::UtcNow.AddSeconds(-3)
        $endedAt = [DateTime]::UtcNow
        $samples = [System.Collections.Generic.List[object]]::new()
        $failures = [System.Collections.Generic.List[object]]::new()
        $counters = foreach ($counter in $catalog.Counters) {
            $failed = $FailProcessorCounter -and $counter.CounterId -eq 'processor-total'
            if ($failed) {
                foreach ($sampleIndex in 0, 1) {
                    $failures.Add([ordered]@{
                            CounterId = $counter.CounterId
                            SampleIndex = $sampleIndex
                            ErrorCode = 'SyntheticErrorDetailShouldNotAppear'
                        })
                }
            }
            else {
                for ($sampleIndex = 0; $sampleIndex -lt 2; $sampleIndex++) {
                    $instanceNames = @($null)
                    for ($instanceIndex = 0; $instanceIndex -lt $instanceNames.Count; $instanceIndex++) {
                        $value = if ($counter.CounterId -eq 'processor-total') {
                            10 + ($sampleIndex * 20) + ($instanceIndex * 10)
                        }
                        else {
                            $sampleIndex + 1
                        }
                        $samples.Add([ordered]@{
                                CounterId = $counter.CounterId
                                SampleIndex = $sampleIndex
                                TimestampUtc = $startedAt.AddMilliseconds(500).AddSeconds(2 * $sampleIndex).ToString('o')
                                SampleWindowSeconds = if ($sampleIndex -eq 0) { $null } else { 2 }
                                InstanceName = $instanceNames[$instanceIndex]
                                Value = $value
                                Unit = $counter.Unit
                            })
                    }
                }
            }
            [ordered]@{
                CounterId = $counter.CounterId
                CounterPath = $counter.CounterPath
                Unit = $counter.Unit
                Status = if ($failed) { 'Failed' } else { 'Succeeded' }
                ExpectedSampleRounds = 2
                SuccessfulSampleRounds = if ($failed) { 0 } else { 2 }
                ErrorCount = if ($failed) { 2 } else { 0 }
            }
        }

        $capturePath = Join-Path $PackageRoot "runs/$($package.RunId)/$ServerId/perf/deep-dive/deep-dive-perfmon-$captureId.json"
        $null = New-Item -ItemType Directory -Path (Split-Path -Parent $capturePath) -Force
        [ordered]@{
            SchemaVersion = '1.1.0'
            RunId = [string]$package.RunId
            ServerId = [string]$server.ServerId
            InstanceId = [string]$server.InstanceId
            CollectionMode = [string]$package.CollectionMode
            CaptureId = $captureId
            CollectorName = 'Get-SsasHealthWindowsDeepDivePerfMonEvidence'
            StartedAtUtc = $startedAt.ToString('o')
            EndedAtUtc = $endedAt.ToString('o')
            RequestedDurationSeconds = 2
            SampleIntervalSeconds = 2
            MaximumSampleRounds = 2
            SampleRoundCount = 2
            Status = if ($FailProcessorCounter) { 'Partial' } else { 'Succeeded' }
            Counters = @($counters)
            Samples = @($samples.ToArray())
            Failures = @($failures.ToArray())
        } | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $capturePath -Encoding utf8
        New-SsasHealthEvidenceManifest -PackageRoot $PackageRoot -RunId ([string]$package.RunId) -CollectionMode Direct -Confirm:$false | Out-Null
        $capturePath
    }

    function Set-SyntheticZipDeclaredSizes {
        param(
            [Parameter(Mandatory)]
            [string] $ArchivePath,
            [Parameter(Mandatory)]
            [uint32] $UncompressedSize,
            [uint32] $CompressedSize = 0
        )

        $bytes = [System.IO.File]::ReadAllBytes($ArchivePath)
        for ($offset = 0; $offset -le ($bytes.Length - 4); $offset++) {
            $signature = [System.BitConverter]::ToUInt32($bytes, $offset)
            $compressedOffset = -1
            $uncompressedOffset = -1
            if ($signature -eq 0x04034b50) {
                $compressedOffset = $offset + 18
                $uncompressedOffset = $offset + 22
            }
            elseif ($signature -eq 0x02014b50) {
                $compressedOffset = $offset + 20
                $uncompressedOffset = $offset + 24
            }
            if ($compressedOffset -ge 0) {
                if ($CompressedSize -gt 0) {
                    [Array]::Copy([System.BitConverter]::GetBytes($CompressedSize), 0, $bytes, $compressedOffset, 4)
                }
                [Array]::Copy([System.BitConverter]::GetBytes($UncompressedSize), 0, $bytes, $uncompressedOffset, 4)
            }
        }
        [System.IO.File]::WriteAllBytes($ArchivePath, $bytes)
    }
}

Describe 'Offline evidence package' {
    It 'exports the customer-neutral module commands and collector identity' {
        $commands = @(Get-Command -Module SSAS.HealthCheck)
        $commands.Count | Should -BeGreaterThan 0
        @($commands | Where-Object Name -NotMatch '^[A-Za-z]+-SsasHealth').Count | Should -Be 0
        $statusPath = Join-Path $fixtureRoot 'runs/synthetic-pilot-001/SYN-ONPREM-01/host/collector-status.json'
        $status = Get-Content -LiteralPath $statusPath -Raw | ConvertFrom-Json
        $status.CollectorName | Should -Be 'Get-SsasHealthWindowsHostEvidence'
        Test-Json -LiteralPath $statusPath -SchemaFile (Join-Path $PSScriptRoot '../schemas/raw/windows-host-collector-status.schema.json') |
            Should -BeTrue
    }

    It 'extracts a valid ZIP package into quarantine and verifies its artifacts' {
        Add-Type -AssemblyName System.IO.Compression
        $archivePath = Join-Path $TestDrive 'synthetic-evidence.zip'
        [System.IO.Compression.ZipFile]::CreateFromDirectory($fixtureRoot, $archivePath)
        $quarantineRoot = Join-Path $TestDrive 'ArchiveQuarantine'

        $result = Import-SsasHealthOfflineEvidenceArchive -ArchivePath $archivePath -QuarantineRoot $quarantineRoot

        $result.Status | Should -Be 'Succeeded'
        $result.ExecutedContent | Should -BeFalse
        $result.ArtifactCount | Should -Be 17
        (Import-SsasHealthOfflineEvidence -PackageRoot $result.PackageRoot).Status | Should -Be 'Succeeded'
        $sidecarPath = Join-Path $result.QuarantinePath 'quarantine-status.json'
        Test-Json -LiteralPath $sidecarPath -SchemaFile (Join-Path $PSScriptRoot '../schemas/raw/archive-quarantine-status.schema.json') |
            Should -BeTrue
        (Get-Content -LiteralPath $sidecarPath -Raw | ConvertFrom-Json).Status | Should -Be 'Verified'
    }

    It 'rejects archive traversal before creating a quarantine directory' {
        Add-Type -AssemblyName System.IO.Compression
        $archivePath = Join-Path $TestDrive 'traversal.zip'
        $stream = [System.IO.File]::Open($archivePath, [System.IO.FileMode]::CreateNew)
        try {
            $zip = [System.IO.Compression.ZipArchive]::new($stream, [System.IO.Compression.ZipArchiveMode]::Create, $false)
            try {
                $entry = $zip.CreateEntry('../outside.txt')
                $writer = [System.IO.StreamWriter]::new($entry.Open())
                $writer.Write('synthetic')
                $writer.Dispose()
            }
            finally {
                $zip.Dispose()
            }
        }
        finally {
            $stream.Dispose()
        }
        $quarantineRoot = Join-Path $TestDrive 'TraversalQuarantine'

        { Import-SsasHealthOfflineEvidenceArchive -ArchivePath $archivePath -QuarantineRoot $quarantineRoot } |
            Should -Throw '*absolute or traversing entry path*'
        Test-Path $quarantineRoot | Should -BeFalse
        Test-Path (Join-Path $TestDrive 'outside.txt') | Should -BeFalse
    }

    It 'rejects ZIP names that cannot safely map to Windows filesystems' -TestCases @(
        @{ EntryName = '/rooted.txt' }
        @{ EntryName = '\\server\share\file.txt' }
        @{ EntryName = 'C:\rooted.txt' }
        @{ EntryName = '../escape.txt' }
        @{ EntryName = 'a/../escape.txt' }
        @{ EntryName = 'a/./file.txt' }
        @{ EntryName = 'folder//file.txt' }
        @{ EntryName = 'bad:name.txt' }
        @{ EntryName = 'NUL.txt' }
        @{ EntryName = 'trailing./file.txt' }
        @{ EntryName = 'trailing /file.txt' }
    ) {
        param($EntryName)
        $archivePath = Join-Path $TestDrive ("unsafe-$([guid]::NewGuid().ToString('N')).zip")
        New-SyntheticZipArchive -Path $archivePath -Entries @(@{ Name = $EntryName; Content = 'synthetic' })

        { Import-SsasHealthOfflineEvidenceArchive -ArchivePath $archivePath -QuarantineRoot (Join-Path $TestDrive 'UnsafePathQuarantine') } |
            Should -Throw '*Archive contains*'
        Test-Path (Join-Path $TestDrive 'UnsafePathQuarantine') | Should -BeFalse
    }

    It 'rejects a file that conflicts with a directory path before extraction' {
        $archivePath = Join-Path $TestDrive 'file-directory-conflict.zip'
        New-SyntheticZipArchive -Path $archivePath -Entries @(
            @{ Name = 'entry'; Content = 'synthetic' }
            @{ Name = 'entry/child.txt'; Content = 'synthetic' }
        )

        { Import-SsasHealthOfflineEvidenceArchive -ArchivePath $archivePath -QuarantineRoot (Join-Path $TestDrive 'ConflictQuarantine') } |
            Should -Throw '*Archive contains*'
        Test-Path (Join-Path $TestDrive 'ConflictQuarantine') | Should -BeFalse
    }

    It 'rejects non-ZIP input before invoking the archive reader' {
        $archivePath = Join-Path $TestDrive 'not-a-zip.zip'
        [System.IO.File]::WriteAllText($archivePath, 'synthetic-not-zip')

        { Import-SsasHealthOfflineEvidenceArchive -ArchivePath $archivePath -QuarantineRoot (Join-Path $TestDrive 'NotZipQuarantine') } |
            Should -Throw '*not a supported ZIP file*'
        Test-Path (Join-Path $TestDrive 'NotZipQuarantine') | Should -BeFalse
    }

    It 'rejects empty archive files' {
        $archivePath = Join-Path $TestDrive 'empty.zip'
        [System.IO.File]::WriteAllBytes($archivePath, [byte[]]@())

        { Import-SsasHealthOfflineEvidenceArchive -ArchivePath $archivePath -QuarantineRoot (Join-Path $TestDrive 'EmptyArchiveQuarantine') } |
            Should -Throw '*empty or exceeds the 1 GiB limit*'
        Test-Path (Join-Path $TestDrive 'EmptyArchiveQuarantine') | Should -BeFalse
    }

    It 'rejects an archive that exceeds the entry-count limit before extraction' {
        Add-Type -AssemblyName System.IO.Compression
        $archivePath = Join-Path $TestDrive 'too-many-entries.zip'
        $stream = [System.IO.File]::Open($archivePath, [System.IO.FileMode]::CreateNew)
        try {
            $zip = [System.IO.Compression.ZipArchive]::new($stream, [System.IO.Compression.ZipArchiveMode]::Create, $false)
            try {
                for ($index = 0; $index -le 10000; $index++) {
                    $null = $zip.CreateEntry("entry-$index.txt")
                }
            }
            finally {
                $zip.Dispose()
            }
        }
        finally {
            $stream.Dispose()
        }

        { Import-SsasHealthOfflineEvidenceArchive -ArchivePath $archivePath -QuarantineRoot (Join-Path $TestDrive 'EntryCountQuarantine') } |
            Should -Throw '*exceeds the 10,000-entry limit*'
        Test-Path (Join-Path $TestDrive 'EntryCountQuarantine') | Should -BeFalse
    }

    It 'rejects highly compressed entries above the declared compression ratio' {
        $archivePath = Join-Path $TestDrive 'high-ratio.zip'
        $zeros = [byte[]]::new(4MB)
        New-SyntheticZipArchive -Path $archivePath -Entries @(
            @{ Name = 'compressed.bin'; Bytes = $zeros; CompressionLevel = 'Optimal' }
        )

        { Import-SsasHealthOfflineEvidenceArchive -ArchivePath $archivePath -QuarantineRoot (Join-Path $TestDrive 'RatioQuarantine') } |
            Should -Throw '*compression ratio*'
        Test-Path (Join-Path $TestDrive 'RatioQuarantine') | Should -BeFalse
    }

    It 'rejects a declared per-file size above the extraction limit without expanding it' {
        $archivePath = Join-Path $TestDrive 'declared-oversized-entry.zip'
        New-SyntheticZipArchive -Path $archivePath -Entries @(@{ Name = 'large.bin'; Content = 'x' })
        Set-SyntheticZipDeclaredSizes -ArchivePath $archivePath -UncompressedSize ([uint32](256MB + 1)) -CompressedSize 1048576

        { Import-SsasHealthOfflineEvidenceArchive -ArchivePath $archivePath -QuarantineRoot (Join-Path $TestDrive 'FileSizeQuarantine') } |
            Should -Throw '*256 MiB per-file limit*'
        Test-Path (Join-Path $TestDrive 'FileSizeQuarantine') | Should -BeFalse
    }

    It 'rejects declared total expansion above the package limit without expanding entries' {
        $archivePath = Join-Path $TestDrive 'declared-overexpanded.zip'
        $entries = @(
            @{ Name = 'one.bin'; Content = '1' }
            @{ Name = 'two.bin'; Content = '2' }
            @{ Name = 'three.bin'; Content = '3' }
            @{ Name = 'four.bin'; Content = '4' }
            @{ Name = 'five.bin'; Content = '5' }
        )
        New-SyntheticZipArchive -Path $archivePath -Entries $entries
        Set-SyntheticZipDeclaredSizes -ArchivePath $archivePath -UncompressedSize 214748365 -CompressedSize 1048576

        { Import-SsasHealthOfflineEvidenceArchive -ArchivePath $archivePath -QuarantineRoot (Join-Path $TestDrive 'ExpandedSizeQuarantine') } |
            Should -Throw '*1 GiB expanded-size limit*'
        Test-Path (Join-Path $TestDrive 'ExpandedSizeQuarantine') | Should -BeFalse
    }

    It 'retains streamed-size mismatches in quarantine with a rejected sidecar' {
        $archivePath = Join-Path $TestDrive 'stream-size-mismatch.zip'
        New-SyntheticZipArchive -Path $archivePath -Entries @(@{ Name = 'entry.bin'; Content = 'synthetic' })
        Set-SyntheticZipDeclaredSizes -ArchivePath $archivePath -UncompressedSize 10
        $quarantineRoot = Join-Path $TestDrive 'StreamMismatchQuarantine'

        { Import-SsasHealthOfflineEvidenceArchive -ArchivePath $archivePath -QuarantineRoot $quarantineRoot } |
            Should -Throw '*remains isolated in quarantine*'
        $stageRoot = Get-ChildItem -LiteralPath $quarantineRoot -Directory | Select-Object -First 1
        $sidecarPath = Join-Path $stageRoot.FullName 'quarantine-status.json'
        (Get-Content -LiteralPath $sidecarPath -Raw | ConvertFrom-Json).Status | Should -Be 'Rejected'
        Test-Json -LiteralPath $sidecarPath -SchemaFile (Join-Path $PSScriptRoot '../schemas/raw/archive-quarantine-status.schema.json') |
            Should -BeTrue
    }

    It 'rejects symbolic links and case-colliding archive entries before extraction' {
        Add-Type -AssemblyName System.IO.Compression
        $linkArchivePath = Join-Path $TestDrive 'link.zip'
        $stream = [System.IO.File]::Open($linkArchivePath, [System.IO.FileMode]::CreateNew)
        try {
            $zip = [System.IO.Compression.ZipArchive]::new($stream, [System.IO.Compression.ZipArchiveMode]::Create, $false)
            try {
                $entry = $zip.CreateEntry('linked.txt')
                $entry.ExternalAttributes = ([int]0xA000 -shl 16)
                $writer = [System.IO.StreamWriter]::new($entry.Open())
                $writer.Write('synthetic')
                $writer.Dispose()
            }
            finally {
                $zip.Dispose()
            }
        }
        finally {
            $stream.Dispose()
        }
        { Import-SsasHealthOfflineEvidenceArchive -ArchivePath $linkArchivePath -QuarantineRoot (Join-Path $TestDrive 'LinkQuarantine') } |
            Should -Throw '*link or unsupported filesystem entry*'

        $duplicateArchivePath = Join-Path $TestDrive 'duplicate.zip'
        $stream = [System.IO.File]::Open($duplicateArchivePath, [System.IO.FileMode]::CreateNew)
        try {
            $zip = [System.IO.Compression.ZipArchive]::new($stream, [System.IO.Compression.ZipArchiveMode]::Create, $false)
            try {
                foreach ($name in @('Evidence.txt', 'evidence.txt')) {
                    $entry = $zip.CreateEntry($name)
                    $writer = [System.IO.StreamWriter]::new($entry.Open())
                    $writer.Write('synthetic')
                    $writer.Dispose()
                }
            }
            finally {
                $zip.Dispose()
            }
        }
        finally {
            $stream.Dispose()
        }
        { Import-SsasHealthOfflineEvidenceArchive -ArchivePath $duplicateArchivePath -QuarantineRoot (Join-Path $TestDrive 'DuplicateQuarantine') } |
            Should -Throw '*duplicate or case-colliding entry paths*'
    }

    It 'retains a package with invalid hashes in quarantine and records rejection' {
        Add-Type -AssemblyName System.IO.Compression
        $tamperedRoot = Join-Path $TestDrive 'TamperedArchiveSource'
        & (Join-Path $PSScriptRoot '../tools/New-SyntheticEvidence.ps1') -OutputRoot $tamperedRoot
        $rawPath = Join-Path $tamperedRoot 'runs/synthetic-pilot-001/SYN-ONPREM-01/host/host-config.json'
        Add-Content -LiteralPath $rawPath -Value ' '
        $archivePath = Join-Path $TestDrive 'tampered-evidence.zip'
        [System.IO.Compression.ZipFile]::CreateFromDirectory($tamperedRoot, $archivePath)
        $quarantineRoot = Join-Path $TestDrive 'TamperedQuarantine'

        { Import-SsasHealthOfflineEvidenceArchive -ArchivePath $archivePath -QuarantineRoot $quarantineRoot } |
            Should -Throw '*remains quarantined*'
        $stageRoot = Get-ChildItem -LiteralPath $quarantineRoot -Directory | Select-Object -First 1
        $stageRoot | Should -Not -BeNullOrEmpty
        (Get-Content -LiteralPath (Join-Path $stageRoot.FullName 'quarantine-status.json') -Raw | ConvertFrom-Json).Status |
            Should -Be 'Rejected'
        Test-Path (Join-Path $stageRoot.FullName 'package/package.json') | Should -BeTrue
    }

    It 'does not create quarantine files under WhatIf' {
        Add-Type -AssemblyName System.IO.Compression
        $archivePath = Join-Path $TestDrive 'whatif-evidence.zip'
        [System.IO.Compression.ZipFile]::CreateFromDirectory($fixtureRoot, $archivePath)
        $quarantineRoot = Join-Path $TestDrive 'WhatIfArchiveQuarantine'

        $result = Import-SsasHealthOfflineEvidenceArchive -ArchivePath $archivePath -QuarantineRoot $quarantineRoot -WhatIf

        $result.Status | Should -Be 'NotImported'
        Test-Path $quarantineRoot | Should -BeFalse
    }

    It 'verifies artifact hashes and prevents imported content from being executed' {
        $result = Import-SsasHealthOfflineEvidence -PackageRoot $fixtureRoot
        $result.Status | Should -Be 'Succeeded'
        $result.ExecutedContent | Should -BeFalse
        $result.ArtifactCount | Should -Be 17
    }

    It 'rejects a package artifact whose hash no longer matches' {
        $artifact = Get-Content (Join-Path $fixtureRoot 'manifest.json') -Raw | ConvertFrom-Json
        $rawPath = Join-Path $fixtureRoot (($artifact.Artifacts | Where-Object Kind -eq 'host' | Select-Object -First 1).RelativePath)
        $bytes = [System.IO.File]::ReadAllBytes($rawPath)
        $bytes[0] = $bytes[0] -bxor 1
        [System.IO.File]::WriteAllBytes($rawPath, $bytes)
        { Import-SsasHealthOfflineEvidence -PackageRoot $fixtureRoot } | Should -Throw '*SHA-256 mismatch*'
    }

    It 'rejects package metadata that violates its schema' {
        $invalidRoot = Join-Path $TestDrive 'InvalidPackageSchema'
        & (Join-Path $PSScriptRoot '../tools/New-SyntheticEvidence.ps1') -OutputRoot $invalidRoot
        $packagePath = Join-Path $invalidRoot 'package.json'
        $package = Get-Content -LiteralPath $packagePath -Raw | ConvertFrom-Json
        $package.PackageVersion = ''
        $package | ConvertTo-Json | Set-Content -LiteralPath $packagePath

        { Import-SsasHealthOfflineEvidence -PackageRoot $invalidRoot } | Should -Throw '*not valid with the schema*'
    }

    It 'rejects manifest identity, association, and artifact-kind inconsistencies' {
        $cases = @(
            @{ Name = 'duplicate-evidence-id'; Expected = '*Duplicate EvidenceId*' }
            @{ Name = 'evidence-id-hash-mismatch'; Expected = '*EvidenceId does not match*' }
            @{ Name = 'artifact-run-mismatch'; Expected = '*Artifact RunId does not match*' }
            @{ Name = 'artifact-server-mismatch'; Expected = '*server association do not match*' }
            @{ Name = 'artifact-instance-mismatch'; Expected = '*server association do not match*' }
            @{ Name = 'artifact-kind-mismatch'; Expected = '*Artifact Kind does not match*' }
        )
        foreach ($case in $cases) {
            $packageRoot = Join-Path $TestDrive ("ManifestCheck-$($case.Name)")
            & (Join-Path $PSScriptRoot '../tools/New-SyntheticEvidence.ps1') -OutputRoot $packageRoot
            $manifestPath = Join-Path $packageRoot 'manifest.json'
            $manifest = Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json
            $serverArtifacts = @($manifest.Artifacts | Where-Object ServerId)
            switch ($case.Name) {
                'duplicate-evidence-id' {
                    $serverArtifacts[1].EvidenceId = $serverArtifacts[0].EvidenceId
                }
                'evidence-id-hash-mismatch' {
                    $serverArtifacts[0].EvidenceId = 'ev-00000000000000000000'
                }
                'artifact-run-mismatch' {
                    $serverArtifacts[0].RunId = 'other-run'
                }
                'artifact-server-mismatch' {
                    $serverArtifacts[0].ServerId = 'SYN-UNKNOWN-01'
                }
                'artifact-instance-mismatch' {
                    $serverArtifacts[0].InstanceId = 'SYN-ONPREM-01\OTHER'
                }
                'artifact-kind-mismatch' {
                    $serverArtifacts[0].Kind = if ($serverArtifacts[0].Kind -eq 'host') { 'perf' } else { 'host' }
                }
            }
            Update-SyntheticManifestCommitment -PackageRoot $packageRoot -Manifest $manifest
            { Import-SsasHealthOfflineEvidence -PackageRoot $packageRoot } | Should -Throw $case.Expected -Because $case.Name
        }
    }

    It 'rejects inventory files with missing columns, unsafe IDs, invalid platforms, or duplicate IDs' {
        $cases = @(
            @{ Name = 'missing-column'; Content = "ServerId,Platform`nSYN-INV-01,OnPremises"; Expected = '*missing required column*' }
            @{ Name = 'unsafe-server-id'; Content = "ServerId,InstanceId,Platform`n../outside,SYN-INV-01\TABULAR,OnPremises"; Expected = '*safe ServerId*' }
            @{ Name = 'invalid-platform'; Content = "ServerId,InstanceId,Platform`nSYN-INV-01,SYN-INV-01\TABULAR,Unknown"; Expected = '*Platform OnPremises or AzureVM*' }
            @{ Name = 'duplicate-server-id'; Content = "ServerId,InstanceId,Platform`nSYN-INV-01,SYN-INV-01\TABULAR,OnPremises`nSYN-INV-01,SYN-INV-02\TABULAR,OnPremises"; Expected = '*Duplicate ServerId*' }
        )
        foreach ($case in $cases) {
            $packageRoot = Join-Path $TestDrive ("InventoryCheck-$($case.Name)")
            & (Join-Path $PSScriptRoot '../tools/New-SyntheticEvidence.ps1') -OutputRoot $packageRoot
            Set-Content -LiteralPath (Join-Path $packageRoot 'inventory.csv') -Value $case.Content -Encoding utf8
            { Import-SsasHealthOfflineEvidence -PackageRoot $packageRoot } | Should -Throw $case.Expected -Because $case.Name
        }
    }

    It 'rejects invalid manifest artifact metadata even when its hash commitment is updated' {
        $invalidRoot = Join-Path $TestDrive 'InvalidManifestSchema'
        & (Join-Path $PSScriptRoot '../tools/New-SyntheticEvidence.ps1') -OutputRoot $invalidRoot
        $manifestPath = Join-Path $invalidRoot 'manifest.json'
        $manifest = Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json
        $manifest.Artifacts[0].EvidenceId = 'invalid'
        $manifest | ConvertTo-Json -Depth 50 | Set-Content -LiteralPath $manifestPath
        $packagePath = Join-Path $invalidRoot 'package.json'
        $package = Get-Content -LiteralPath $packagePath -Raw | ConvertFrom-Json
        $package.ManifestSha256 = (Get-FileHash -LiteralPath $manifestPath -Algorithm SHA256).Hash.ToLowerInvariant()
        $package | ConvertTo-Json | Set-Content -LiteralPath $packagePath

        { Import-SsasHealthOfflineEvidence -PackageRoot $invalidRoot } | Should -Throw '*not valid with the schema*'
    }

    It 'rejects unsafe manifest paths' {
        $manifestPath = Join-Path $fixtureRoot 'manifest.json'
        $manifest = Get-Content $manifestPath -Raw | ConvertFrom-Json
        $manifest.Artifacts[0].RelativePath = '../outside.json'
        $manifest | ConvertTo-Json -Depth 50 | Set-Content $manifestPath
        $packagePath = Join-Path $fixtureRoot 'package.json'
        $package = Get-Content $packagePath -Raw | ConvertFrom-Json
        $package.ManifestSha256 = (Get-FileHash $manifestPath -Algorithm SHA256).Hash.ToLowerInvariant()
        $package | ConvertTo-Json | Set-Content $packagePath
        { Import-SsasHealthOfflineEvidence -PackageRoot $fixtureRoot } | Should -Throw '*Unsafe artifact path*'
    }

    It 'rejects a manifest that no longer matches the package hash commitment' {
        $manifestPath = Join-Path $fixtureRoot 'manifest.json'
        Add-Content -LiteralPath $manifestPath -Value ' '
        { Import-SsasHealthOfflineEvidence -PackageRoot $fixtureRoot } | Should -Throw '*Manifest SHA-256*'
    }

    It 'rejects raw evidence files not listed in the manifest' {
        $unlistedRoot = Join-Path $TestDrive 'UnlistedEvidence'
        & (Join-Path $PSScriptRoot '../tools/New-SyntheticEvidence.ps1') -OutputRoot $unlistedRoot
        $extraPath = Join-Path $unlistedRoot 'runs/synthetic-pilot-001/SYN-ONPREM-01/host/unlisted.json'
        '{"Synthetic":true}' | Set-Content -LiteralPath $extraPath
        { Import-SsasHealthOfflineEvidence -PackageRoot $unlistedRoot } | Should -Throw '*Unlisted package artifact*'
    }

    It 'rejects unlisted files anywhere outside approved generated-output directories' {
        $unlistedRoot = Join-Path $TestDrive 'UnlistedRootEvidence'
        & (Join-Path $PSScriptRoot '../tools/New-SyntheticEvidence.ps1') -OutputRoot $unlistedRoot
        '{"Synthetic":true}' | Set-Content -LiteralPath (Join-Path $unlistedRoot 'unlisted-root.json')
        { Import-SsasHealthOfflineEvidence -PackageRoot $unlistedRoot } | Should -Throw '*Unlisted package artifact*'

        $generatedRoot = Join-Path $TestDrive 'GeneratedOutputEvidence'
        & (Join-Path $PSScriptRoot '../tools/New-SyntheticEvidence.ps1') -OutputRoot $generatedRoot
        $null = New-Item -ItemType Directory -Path (Join-Path $generatedRoot 'normalized/1.0.0') -Force
        '{"Generated":true}' | Set-Content -LiteralPath (Join-Path $generatedRoot 'normalized/1.0.0/generated.json')
        (Import-SsasHealthOfflineEvidence -PackageRoot $generatedRoot).Status | Should -Be 'Succeeded'
    }

    It 'rejects nested reparse-point directories without traversing their targets' {
        $packageRoot = Join-Path $TestDrive 'ReparseEvidence'
        & (Join-Path $PSScriptRoot '../tools/New-SyntheticEvidence.ps1') -OutputRoot $packageRoot
        $linkPath = Join-Path $packageRoot 'runs/synthetic-pilot-001/SYN-ONPREM-01/host/linked-directory'
        $targetPath = Join-Path $TestDrive 'ReparseTarget'
        $null = New-Item -ItemType Directory -Path $targetPath -Force
        try {
            $null = New-Item -ItemType Junction -Path $linkPath -Target $targetPath -ErrorAction Stop
        }
        catch [System.Management.Automation.ItemNotFoundException] {
            Set-ItResult -Skipped -Because 'Junction creation is unavailable in this environment.'
            return
        }
        catch [System.UnauthorizedAccessException] {
            Set-ItResult -Skipped -Because 'Junction creation requires permissions unavailable in this environment.'
            return
        }

        try {
            { Import-SsasHealthOfflineEvidence -PackageRoot $packageRoot } | Should -Throw '*symbolic links or reparse points*'
        }
        finally {
            Remove-Item -LiteralPath $linkPath -Force -ErrorAction SilentlyContinue
        }
    }

    It 'produces stable evidence IDs when the same files are re-manifested' {
        $stableRoot = Join-Path $TestDrive 'StableEvidence'
        & (Join-Path $PSScriptRoot '../tools/New-SyntheticEvidence.ps1') -OutputRoot $stableRoot
        $firstIds = @((Get-Content (Join-Path $stableRoot 'manifest.json') -Raw | ConvertFrom-Json).Artifacts.EvidenceId | Sort-Object)
        $null = New-SsasHealthEvidenceManifest -PackageRoot $stableRoot -RunId 'synthetic-pilot-001'
        $secondIds = @((Get-Content (Join-Path $stableRoot 'manifest.json') -Raw | ConvertFrom-Json).Artifacts.EvidenceId | Sort-Object)
        $secondIds | Should -Be $firstIds
    }

    It 'reports explicit freshness independently from completeness and triage' {
        $freshnessRoot = Join-Path $TestDrive 'FreshnessEvidence'
        & (Join-Path $PSScriptRoot '../tools/New-SyntheticEvidence.ps1') -OutputRoot $freshnessRoot
        $onPremStatusPath = Join-Path $freshnessRoot 'runs/synthetic-pilot-001/SYN-ONPREM-01/host/collector-status.json'
        $azureStatusPath = Join-Path $freshnessRoot 'runs/synthetic-pilot-001/SYN-AZURE-01/host/collector-status.json'
        foreach ($specification in @(
                @{ Path = $onPremStatusPath; ServerId = 'SYN-ONPREM-01'; Timestamp = ([DateTimeOffset]::UtcNow.AddMinutes(-2)).ToOffset([TimeSpan]::FromHours(5.5)) },
                @{ Path = $azureStatusPath; ServerId = 'SYN-AZURE-01'; Timestamp = [DateTimeOffset]::UtcNow.AddHours(-48) }
            )) {
            [ordered]@{
                CollectorName = 'Get-SsasHealthWindowsHostEvidence'
                CollectorVersion = '0.1.0'
                SchemaVersion = '1.1.0'
                RunId = 'synthetic-pilot-001'
                ServerId = $specification.ServerId
                InstanceId = if ($specification.ServerId -eq 'SYN-ONPREM-01') { 'instance-0001' } else { 'instance-0002' }
                CollectionMode = 'Direct'
                Status = 'Succeeded'
                CollectedAtUtc = $specification.Timestamp.ToString('o')
                Components = @()
            } | ConvertTo-Json | Set-Content -LiteralPath $specification.Path
        }
        $null = New-SsasHealthEvidenceManifest -PackageRoot $freshnessRoot -RunId 'synthetic-pilot-001'

        $manifest = Get-Content -LiteralPath (Join-Path $freshnessRoot 'manifest.json') -Raw | ConvertFrom-Json
        $onPremArtifact = $manifest.Artifacts | Where-Object RelativePath -like '*/SYN-ONPREM-01/host/collector-status.json'
        $onPremArtifact.TimestampStatus | Should -Be 'DeclaredValid'
        $onPremArtifact.TimestampSourceField | Should -Be 'CollectedAtUtc'
        $onPremArtifact.OriginalUtcOffset | Should -Be '+05:30'
        ([DateTimeOffset]$onPremArtifact.CollectedAtUtc).Offset | Should -Be ([TimeSpan]::Zero)
        $report = Test-SsasHealthEvidenceFreshness -PackageRoot $freshnessRoot -MaximumAgeHours 24 -MaximumClockSkewMinutes 5
        $report.Status | Should -Be 'Stale'
        $report.TriageChanged | Should -BeFalse
        $freshness = Get-Content -LiteralPath $report.OutputPath -Raw | ConvertFrom-Json
        Test-Path -LiteralPath $report.CsvPath | Should -BeTrue
        @($freshness.Artifacts | Where-Object { $_.ServerId -eq 'SYN-ONPREM-01' -and $_.FreshnessStatus -eq 'Current' }).Count |
            Should -BeGreaterThan 0
        @($freshness.Artifacts | Where-Object { $_.ServerId -eq 'SYN-AZURE-01' -and $_.FreshnessStatus -eq 'Stale' }).Count |
            Should -BeGreaterThan 0

        [ordered]@{
            CollectorName = 'Get-SsasHealthWindowsHostEvidence'
            CollectorVersion = '0.1.0'
            SchemaVersion = '1.1.0'
            RunId = 'synthetic-pilot-001'
            ServerId = 'SYN-AZURE-01'
            InstanceId = 'instance-0002'
            CollectionMode = 'Direct'
            Status = 'Succeeded'
            CollectedAtUtc = [DateTimeOffset]::UtcNow.AddMinutes(10).ToString('o')
            Components = @()
        } | ConvertTo-Json | Set-Content -LiteralPath $azureStatusPath
        $null = New-SsasHealthEvidenceManifest -PackageRoot $freshnessRoot -RunId 'synthetic-pilot-001'
        $report = Test-SsasHealthEvidenceFreshness -PackageRoot $freshnessRoot -MaximumAgeHours 24 -MaximumClockSkewMinutes 5
        $report.Status | Should -Be 'ClockSkew'
        $freshness = Get-Content -LiteralPath $report.OutputPath -Raw | ConvertFrom-Json
        @($freshness.Artifacts | Where-Object { $_.ServerId -eq 'SYN-AZURE-01' -and $_.FreshnessStatus -eq 'ClockSkew' }).Count |
            Should -BeGreaterThan 0
    }

    It 'keeps freshness Unknown when only legacy or uninspected timestamps are present' {
        $unknownFreshnessRoot = Join-Path $TestDrive 'UnknownFreshnessEvidence'
        & (Join-Path $PSScriptRoot '../tools/New-SyntheticEvidence.ps1') -OutputRoot $unknownFreshnessRoot
        $manifest = Get-Content -LiteralPath (Join-Path $unknownFreshnessRoot 'manifest.json') -Raw | ConvertFrom-Json -AsHashtable
        foreach ($artifact in $manifest.Artifacts) {
            $artifact.TimestampStatus = 'NotInspected'
            $artifact.CollectedAtUtc = $null
            $artifact.OriginalTimestamp = $null
            $artifact.OriginalUtcOffset = $null
            $artifact.TimestampSourceField = $null
        }
        $missingTimestampArtifact = $manifest.Artifacts | Where-Object { $_.ServerId -eq 'SYN-ONPREM-01' -and $_.Kind -eq 'host' } | Select-Object -First 1
        $missingTimestampArtifact.TimestampStatus = 'Missing'
        $missingTimestampArtifact.TimestampSourceField = 'CollectedAtUtc'
        Update-SyntheticManifestCommitment -PackageRoot $unknownFreshnessRoot -Manifest $manifest

        $report = Test-SsasHealthEvidenceFreshness -PackageRoot $unknownFreshnessRoot -MaximumAgeHours 24 -MaximumClockSkewMinutes 5

        $report.Status | Should -Be 'Unknown'
        $freshness = Get-Content -LiteralPath $report.OutputPath -Raw | ConvertFrom-Json
        @($freshness.Artifacts | Where-Object FreshnessStatus -ne 'Unknown').Count | Should -Be 0
        ($freshness.Artifacts | Where-Object EvidenceId -eq $missingTimestampArtifact.EvidenceId).TimestampStatus |
            Should -Be 'Missing'
        $missingTimestampArtifact.FileLastWriteTimeUtc | Should -Not -BeNullOrEmpty
        $missingTimestampArtifact.CollectedAtUtc | Should -BeNullOrEmpty
    }

    It 'does not let excluded artifacts satisfy required evidence groups' {
        $excludedRoot = Join-Path $TestDrive 'ExcludedCompletenessEvidence'
        & (Join-Path $PSScriptRoot '../tools/New-SyntheticEvidence.ps1') -OutputRoot $excludedRoot
        $manifest = Get-Content -LiteralPath (Join-Path $excludedRoot 'manifest.json') -Raw | ConvertFrom-Json -AsHashtable
        $hostArtifact = $manifest.Artifacts | Where-Object { $_.RelativePath -like '*/SYN-ONPREM-01/host/host-config.json' }
        $hostArtifact.Status = 'Excluded'
        $hostArtifact.ExclusionReason = 'Synthetic test exclusion'
        Update-SyntheticManifestCommitment -PackageRoot $excludedRoot -Manifest $manifest

        $result = Test-SsasHealthEvidenceCompleteness -PackageRoot $excludedRoot

        ($result.Servers | Where-Object ServerId -eq 'SYN-ONPREM-01').Status | Should -Be 'Incomplete'
        ($result.Servers | Where-Object ServerId -eq 'SYN-ONPREM-01').MissingKinds | Should -Contain 'host'
        ($result.Servers | Where-Object ServerId -eq 'SYN-ONPREM-01').ExcludedKinds | Should -Contain 'host'
        $freshness = Test-SsasHealthEvidenceFreshness -PackageRoot $excludedRoot -MaximumAgeHours 24 -MaximumClockSkewMinutes 5
        $excludedResult = Get-Content -LiteralPath $freshness.OutputPath -Raw | ConvertFrom-Json
        @($excludedResult.Artifacts | Where-Object { $_.EvidenceId -eq $hostArtifact.EvidenceId -and $_.FreshnessStatus -eq 'NotApplicable' }).Count |
            Should -Be 1

        $hostArtifact.ExclusionReason = ''
        Update-SyntheticManifestCommitment -PackageRoot $excludedRoot -Manifest $manifest
        { Import-SsasHealthOfflineEvidence -PackageRoot $excludedRoot } | Should -Throw

        foreach ($unsuccessfulStatus in @('Failed', 'Partial', 'NotApplicable')) {
            $statusRoot = Join-Path $TestDrive "Unsuccessful-$unsuccessfulStatus"
            & (Join-Path $PSScriptRoot '../tools/New-SyntheticEvidence.ps1') -OutputRoot $statusRoot
            $statusManifest = Get-Content -LiteralPath (Join-Path $statusRoot 'manifest.json') -Raw | ConvertFrom-Json -AsHashtable
            $statusArtifact = $statusManifest.Artifacts |
                Where-Object { $_.RelativePath -like '*/SYN-ONPREM-01/host/host-config.json' } |
                Select-Object -First 1
            $statusArtifact.Status = $unsuccessfulStatus
            $statusArtifact.Remove('ExclusionReason')
            if ($unsuccessfulStatus -eq 'NotApplicable') { $statusArtifact.StatusReason = 'Synthetic test reason' }
            Update-SyntheticManifestCommitment -PackageRoot $statusRoot -Manifest $statusManifest
            $statusResult = Test-SsasHealthEvidenceCompleteness -PackageRoot $statusRoot
            ($statusResult.Servers | Where-Object ServerId -eq 'SYN-ONPREM-01').MissingKinds |
                Should -Contain 'host'
        }
    }

    It 'surfaces invalid declared timestamps and rejects missing or out-of-range freshness policies' {
        $invalidTimestampRoot = Join-Path $TestDrive 'InvalidTimestampEvidence'
        & (Join-Path $PSScriptRoot '../tools/New-SyntheticEvidence.ps1') -OutputRoot $invalidTimestampRoot
        $manifest = Get-Content -LiteralPath (Join-Path $invalidTimestampRoot 'manifest.json') -Raw | ConvertFrom-Json -AsHashtable
        $invalidTimestampArtifact = $manifest.Artifacts | Where-Object { $_.ServerId -eq 'SYN-ONPREM-01' -and $_.Kind -eq 'host' } | Select-Object -First 1
        $invalidTimestampArtifact.TimestampStatus = 'Invalid'
        $invalidTimestampArtifact.TimestampSourceField = 'CollectedAtUtc'
        $invalidTimestampArtifact.OriginalTimestamp = 'not-a-timestamp'
        $invalidTimestampArtifact.CollectedAtUtc = $null
        $invalidTimestampArtifact.OriginalUtcOffset = $null
        Update-SyntheticManifestCommitment -PackageRoot $invalidTimestampRoot -Manifest $manifest

        $report = Test-SsasHealthEvidenceFreshness -PackageRoot $invalidTimestampRoot -MaximumAgeHours 24 -MaximumClockSkewMinutes 5
        $report.Status | Should -Be 'Invalid'
        $freshness = Get-Content -LiteralPath $report.OutputPath -Raw | ConvertFrom-Json
        @($freshness.Artifacts | Where-Object { $_.EvidenceId -eq $invalidTimestampArtifact.EvidenceId -and $_.FreshnessStatus -eq 'Invalid' }).Count |
            Should -Be 1
        { Test-SsasHealthEvidenceFreshness -PackageRoot $invalidTimestampRoot -MaximumAgeHours 0 -MaximumClockSkewMinutes 5 } |
            Should -Throw
        { Test-SsasHealthEvidenceFreshness -PackageRoot $invalidTimestampRoot -MaximumAgeHours 24 -MaximumClockSkewMinutes -1 } |
            Should -Throw
    }

    It 'returns Complete for synthetic baseline evidence and generates normalized reports' {
        $completeRoot = Join-Path $TestDrive 'CompleteEvidence'
        & (Join-Path $PSScriptRoot '../tools/New-SyntheticEvidence.ps1') -OutputRoot $completeRoot
        $inventoryPath = Join-Path $completeRoot 'inventory.csv'
        $inventory = Import-Csv -LiteralPath $inventoryPath
        $runId = 'synthetic-pilot-001'
        foreach ($server in $inventory) {
            $serverRoot = Join-Path $completeRoot "runs/$runId/$($server.ServerId)"
            $hostPath = Join-Path $serverRoot 'host/host-config.json'
            $numberOfProcessors = if ($server.ServerId -eq 'SYN-ONPREM-01') { 4 } else { 8 }
            $memoryBytes = if ($server.ServerId -eq 'SYN-ONPREM-01') { 16GB } else { 32GB }
            $hostConfig = [ordered]@{
                SchemaVersion = '1.1.0'
                RunId = $runId
                ServerId = $server.ServerId
                InstanceId = $server.InstanceId
                CollectedAtUtc = [DateTime]::UtcNow.ToString('o')
                OperatingSystem = @([ordered]@{
                        Caption = if ($server.ServerId -eq 'SYN-ONPREM-01') { '=1+1' } else { '<script>alert(1)</script>' }
                        Version = '10.0'
                        BuildNumber = '20348'
                    })
                ComputerSystem = @([ordered]@{ NumberOfLogicalProcessors = $numberOfProcessors; TotalPhysicalMemory = $memoryBytes })
                Processors = @(@{ NumberOfCores = 4; NumberOfLogicalProcessors = 4; MaxClockSpeed = 3000 })
                PageFiles = @()
                RelevantServices = @()
                NetworkAdapters = @()
                TimeZone = @()
                Components = @(
                    foreach ($componentName in @('operating-system', 'computer-system', 'processors', 'volumes')) {
                        @{ Component = $componentName; Required = $true; Status = 'Succeeded'; RecordCount = 1 }
                    }
                )
                RedactionState = 'Applied'
                Status = 'Succeeded'
            }
            $null = New-Item -ItemType Directory -Path (Split-Path -Parent $hostPath) -Force
            $hostConfig | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $hostPath -Encoding utf8

            foreach ($path in @('host/storage-config.json', 'host/collector-status.json', 'ssas/dmv/collector-status.json')) {
                $identityPath = Join-Path $serverRoot $path
                $identityPayload = Get-Content -LiteralPath $identityPath -Raw | ConvertFrom-Json -AsHashtable
                $identityPayload.InstanceId = $server.InstanceId
                $identityPayload | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $identityPath -Encoding utf8
            }
            $rowsets = [ordered]@{
                TMSCHEMA_MODEL = '<root><row><DefaultMode>Import</DefaultMode></row></root>'
                TMSCHEMA_TABLES = '<root><row><ID>1</ID></row></root>'
                TMSCHEMA_MEASURES = '<root><row><ID>2</ID><TableID>1</TableID></row></root>'
                TMSCHEMA_PARTITIONS = '<root><row><ID>3</ID><TableID>1</TableID><Mode>Import</Mode><State>Ready</State></row></root>'
                TMSCHEMA_RELATIONSHIPS = '<root><row><ID>4</ID><IsActive>true</IsActive></row></root>'
            }
            Set-SyntheticModelRowset -ServerRoot $serverRoot -Rowsets $rowsets
        }
        New-SsasHealthEvidenceManifest -PackageRoot $completeRoot -RunId $runId -CollectionMode OfflineExport | Out-Null
        $reportsRoot = Join-Path $completeRoot 'reports'
        $null = New-Item -ItemType Directory -Path $reportsRoot -Force
        foreach ($reportName in @(
                'deep-dive-perfmon-analysis.json',
                'deep-dive-perfmon-counters.csv',
                'deep-dive-perfmon-analysis.html'
            )) {
            Set-Content -LiteralPath (Join-Path $reportsRoot $reportName) -Value 'stale synthetic report'
        }

        $result = Invoke-SsasHealthBaseline -PackageRoot $completeRoot -RulesPath (Join-Path $PSScriptRoot '../config/rules/baseline.json')
        $result.Status | Should -Be 'Succeeded'
        $result.Completeness | Should -Be 'Complete'
        Test-Path (Join-Path $completeRoot 'reports/assessment-review.html') | Should -BeTrue
        $result.Reports.EstateComparison.Status | Should -Be 'Succeeded'
        $result.Reports.EstateComparison.ReportPaths.Count | Should -Be 3
        $result.Reports.DeepDiveAnalysis.Status | Should -Be 'NotApplicable'
        Test-Path (Join-Path $reportsRoot 'deep-dive-perfmon-analysis.json') | Should -BeFalse
        Test-Path (Join-Path $reportsRoot 'deep-dive-perfmon-counters.csv') | Should -BeFalse
        Test-Path (Join-Path $reportsRoot 'deep-dive-perfmon-analysis.html') | Should -BeFalse
        $comparisonPath = Join-Path $completeRoot 'reports/estate-comparison.json'
        $comparison = Get-Content -LiteralPath $comparisonPath -Raw | ConvertFrom-Json
        Test-Json -LiteralPath $comparisonPath -SchemaFile (Join-Path $PSScriptRoot '../schemas/reports/estate-comparison.schema.json') |
            Should -BeTrue
        $comparison.Scope | Should -Be 'DescriptiveOnly'
        $comparison.ServerCount | Should -Be 2
        $onPremProfile = $comparison.Profiles | Where-Object ServerId -eq 'SYN-ONPREM-01'
        $azureProfile = $comparison.Profiles | Where-Object ServerId -eq 'SYN-AZURE-01'
        $onPremProfile.HostMetrics.LogicalProcessorCount | Should -Be 4
        $azureProfile.HostMetrics.MemoryBytes | Should -Be 32GB
        $onPremProfile.ModelInventoryStatus | Should -Be 'Available'
        $onPremProfile.ModelMetrics.TableCount | Should -Be 1
        ($comparison.MetricSummaries | Where-Object Metric -eq 'MemoryBytes').Median | Should -Be 24GB
        $html = Get-Content -LiteralPath (Join-Path $completeRoot 'reports/estate-comparison.html') -Raw
        $html | Should -Not -Match '<script>alert\(1\)</script>'
        $html | Should -Not -Match 'synthetic-onprem-01'
        $csvProfiles = Import-Csv -LiteralPath (Join-Path $completeRoot 'reports/estate-comparison.csv')
        ($csvProfiles | Where-Object ServerId -eq 'SYN-ONPREM-01').OsName | Should -Be "'=1+1"
    }

    It 'generates descriptive Deep Dive reports with provenance, same-run links, and redacted instances' {
        $analysisRoot = Join-Path $TestDrive 'DeepDiveAnalysis'
        & (Join-Path $PSScriptRoot '../tools/New-SyntheticEvidence.ps1') -OutputRoot $analysisRoot
        $capturePath = Add-SyntheticDeepDiveEvidence -PackageRoot $analysisRoot
        $result = Invoke-SsasHealthBaseline -PackageRoot $analysisRoot -RulesPath (Join-Path $PSScriptRoot '../config/rules/baseline.json')

        $result.Reports.DeepDiveAnalysis.Status | Should -Be 'Succeeded'
        $result.Reports.DeepDiveAnalysis.CaptureCount | Should -Be 1
        $result.Reports.DeepDiveAnalysis.ReportPaths.Count | Should -Be 3
        $reportPath = Join-Path $analysisRoot 'reports/deep-dive-perfmon-analysis.json'
        Test-Json -LiteralPath $reportPath -SchemaFile (Join-Path $PSScriptRoot '../schemas/reports/deep-dive-perfmon-analysis.schema.json') |
            Should -BeTrue
        $report = Get-Content -LiteralPath $reportPath -Raw | ConvertFrom-Json
        $report.Scope | Should -Be 'DescriptiveOnly'
        $report.CorrelationPolicy | Should -Be 'Same server and run association only; correlation is not causal.'
        $capture = $report.Captures[0]
        @($capture.XEventAssociations).Count | Should -Be 0
        $capture.EvidenceId | Should -Match '^ev-[0-9a-f]{20}$'
        $capture.SourceSha256 | Should -Be (Get-FileHash -LiteralPath $capturePath -Algorithm SHA256).Hash.ToLowerInvariant()
        $capture.CorrelationType | Should -Be 'SameServerSameRunNonCausal'
        $expectedFindingIds = @(
            (Get-Content -LiteralPath (Join-Path $analysisRoot 'normalized/1.0.0/findings.json') -Raw | ConvertFrom-Json).Findings |
                Where-Object ServerId -eq $capture.ServerId |
                ForEach-Object FindingId |
                Sort-Object -Unique
        )
        Compare-Object -ReferenceObject $expectedFindingIds -DifferenceObject @($capture.RelatedFindingIds) |
            Should -BeNullOrEmpty
        $processor = $capture.CounterSummaries | Where-Object CounterId -eq 'processor-total'
        $processor.ObservationCount | Should -Be 2
        $processor.DistinctInstanceCount | Should -Be 1
        $processor.Minimum | Should -Be 10
        $processor.Median | Should -Be 20
        $processor.Mean | Should -Be 20
        $processor.Maximum | Should -Be 30
        $processor.MissingSampleRounds | Should -Be 0
        $csvRows = Import-Csv -LiteralPath (Join-Path $analysisRoot 'reports/deep-dive-perfmon-counters.csv')
        $processorCsv = $csvRows | Where-Object CounterId -eq 'processor-total'
        $processorCsv.Mean | Should -Be '20'
        $html = Get-Content -LiteralPath (Join-Path $analysisRoot 'reports/deep-dive-perfmon-analysis.html') -Raw
        $allReports = $reportPath, (Join-Path $analysisRoot 'reports/deep-dive-perfmon-counters.csv'), (Join-Path $analysisRoot 'reports/deep-dive-perfmon-analysis.html') |
            ForEach-Object { Get-Content -LiteralPath $_ -Raw }
        ($allReports -join "`n") | Should -Not -Match '<script>alert\(1\)</script>'
        ($allReports -join "`n") | Should -Not -Match '=cmd'
        ($allReports -join "`n") | Should -Not -Match 'SyntheticErrorDetailShouldNotAppear'
        $html | Should -Match 'same-server references are non-causal'
        { Import-SsasHealthOfflineEvidence -PackageRoot $analysisRoot } | Should -Not -Throw

        $failedRoot = Join-Path $TestDrive 'DeepDiveAnalysisPartial'
        & (Join-Path $PSScriptRoot '../tools/New-SyntheticEvidence.ps1') -OutputRoot $failedRoot
        $null = Add-SyntheticDeepDiveEvidence -PackageRoot $failedRoot -FailProcessorCounter
        $failedResult = Invoke-SsasHealthBaseline -PackageRoot $failedRoot -RulesPath (Join-Path $PSScriptRoot '../config/rules/baseline.json')
        $failedReport = Get-Content -LiteralPath (Join-Path $failedRoot 'reports/deep-dive-perfmon-analysis.json') -Raw | ConvertFrom-Json
        $failedProcessor = $failedReport.Captures[0].CounterSummaries | Where-Object CounterId -eq 'processor-total'
        $failedResult.Reports.DeepDiveAnalysis.Status | Should -Be 'Succeeded'
        $failedReport.Captures[0].CaptureStatus | Should -Be 'Partial'
        $failedProcessor.Status | Should -Be 'Failed'
        $failedProcessor.SuccessfulSampleRounds | Should -Be 0
        $failedProcessor.MissingSampleRounds | Should -Be 2
        $failedProcessor.ErrorCount | Should -Be 2
        $failedProcessor.ObservationCount | Should -Be 0
        $failedProcessor.Minimum | Should -BeNullOrEmpty
        $failedProcessor.Mean | Should -BeNullOrEmpty

        $modifiedCapture = Get-Content -LiteralPath $capturePath -Raw | ConvertFrom-Json -AsHashtable
        $modifiedCapture.Samples[0].Value = 11
        $modifiedCapture | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $capturePath -Encoding utf8
        { Publish-SsasHealthHealthReport -PackageRoot $analysisRoot } | Should -Throw
    }

    It 'associates verified same-server XEvents with inclusive PerfMon windows without hiding partial capture' {
        $root = Join-Path $TestDrive 'DeepDiveXEventCorrelation'
        & (Join-Path $PSScriptRoot '../tools/New-SyntheticEvidence.ps1') -OutputRoot $root
        $perfPath = Add-SyntheticDeepDiveEvidence -PackageRoot $root
        $perf = Get-Content -LiteralPath $perfPath -Raw | ConvertFrom-Json
        $start = [DateTimeOffset]::Parse([string]$perf.StartedAtUtc)
        $end = [DateTimeOffset]::Parse([string]$perf.EndedAtUtc)
        $xeventDir = Join-Path $root "runs/$($perf.RunId)/$($perf.ServerId)/xevents"
        $null = New-Item -ItemType Directory -Path $xeventDir -Force
        $xeventPath = Join-Path $xeventDir 'ssas-xevents.json'
        $evidence = [ordered]@{
            SchemaVersion = '1.0.0'
            RunId = $perf.RunId
            ServerId = $perf.ServerId
            InstanceId = $perf.InstanceId
            CollectionMode = 'Direct'
            Engine = 'SSAS'
            PayloadPolicy = 'MetadataOnly'
            CaptureId = 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa'
            CollectorName = 'Get-SsasHealthSSASXEventEvidence'
            StartedAtUtc = $start.AddSeconds(-1).ToString('o')
            EndedAtUtc = $end.AddSeconds(1).ToString('o')
            RequestedDurationSeconds = 4
            Status = 'Partial'
            EventCount = 3
            RejectedEventCount = 1
            Truncated = $false
            BufferDroppedEventCount = $null
            BufferTruncated = $null
            Events = @(
                @{ EventName = 'AuditServerStartsAndStops'; EventTimeUtc = $start.ToString('o') }
                @{ EventName = 'AuditServerStartsAndStops'; EventTimeUtc = $end.ToString('o') }
                @{ EventName = 'AuditServerStartsAndStops'; EventTimeUtc = $end.AddSeconds(1).ToString('o') }
            )
        }
        $evidence | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $xeventPath -Encoding utf8
        $sqlEvidence = [ordered]@{
            SchemaVersion = '1.0.0'
            RunId = $perf.RunId
            ServerId = $perf.ServerId
            InstanceId = $perf.InstanceId
            CollectionMode = 'Direct'
            Engine = 'SqlServer'
            PayloadPolicy = 'MetadataOnly'
            CaptureId = 'dddddddddddddddddddddddddddddddd'
            CollectorName = 'Get-SsasHealthSqlServerXEventEvidence'
            StartedAtUtc = $end.AddSeconds(5).ToString('o')
            EndedAtUtc = $end.AddSeconds(7).ToString('o')
            RequestedDurationSeconds = 2
            Status = 'Succeeded'
            EventCount = 1
            RejectedEventCount = 0
            Truncated = $false
            BufferDroppedEventCount = 0
            BufferTruncated = $false
            Events = @(@{
                    EventName = 'wait_info'
                    EventTimeUtc = $end.AddSeconds(6).ToString('o')
                    WaitType = 'SYNTHETIC_WAIT'
                    DurationMs = 1000
                    SignalDurationMs = 1
                    Opcode = 0
                })
        }
        $sqlEvidence | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath (Join-Path $xeventDir 'sqlserver-xevents.json') -Encoding utf8
        $inventoryPath = Join-Path $root 'inventory.csv'
        $inventory = @(Import-Csv -LiteralPath $inventoryPath)
        $otherServer = $inventory[0].PSObject.Copy()
        $otherServer.ServerId = 'SYN-OTHER-01'
        $otherServer.InstanceId = 'instance-0003'
        @($inventory) + @($otherServer) | Export-Csv -LiteralPath $inventoryPath -Encoding utf8
        $otherDir = Join-Path $root "runs/$($perf.RunId)/SYN-OTHER-01/xevents"
        $null = New-Item -ItemType Directory -Path $otherDir -Force
        $sqlEvidence.ServerId = $otherServer.ServerId
        $sqlEvidence.InstanceId = $otherServer.InstanceId
        $sqlEvidence | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath (Join-Path $otherDir 'sqlserver-xevents.json') -Encoding utf8
        $null = New-SsasHealthEvidenceManifest -PackageRoot $root -RunId $perf.RunId -CollectionMode Direct -Confirm:$false
        $result = Invoke-SsasHealthBaseline -PackageRoot $root -RulesPath (Join-Path $PSScriptRoot '../config/rules/baseline.json')
        $reportPath = Join-Path $root 'reports/deep-dive-perfmon-analysis.json'
        Test-Json -LiteralPath $reportPath -SchemaFile (Join-Path $PSScriptRoot '../schemas/reports/deep-dive-perfmon-analysis.schema.json') |
            Should -BeTrue
        $report = Get-Content -LiteralPath $reportPath -Raw | ConvertFrom-Json
        $result.Reports.DeepDiveAnalysis.Status | Should -Be 'Succeeded'
        $associations = @($report.Captures[0].XEventAssociations)
        $associations.Count | Should -Be 2
        $association = $associations | Where-Object Engine -eq 'SSAS'
        $association.SourceSha256 | Should -Be (Get-FileHash -LiteralPath $xeventPath -Algorithm SHA256).Hash.ToLowerInvariant()
        $association.CaptureWindowsOverlap | Should -BeTrue
        $association.ObservedEventCount | Should -Be 3
        $association.EventsInPerfMonWindow | Should -Be 2
        $association.CaptureStatus | Should -Be 'Partial'
        $association.RejectedEventCount | Should -Be 1
        $sqlAssociation = $associations | Where-Object Engine -eq 'SqlServer'
        $sqlAssociation.CaptureWindowsOverlap | Should -BeFalse
        $sqlAssociation.EventsInPerfMonWindow | Should -Be 0
        $sqlAssociation.ObservedEventCount | Should -Be 1
        $report.EventCorrelationPolicy | Should -Match 'clocks may differ'

        $evidence.EventCount = 2
        $evidence | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $xeventPath -Encoding utf8
        $null = New-SsasHealthEvidenceManifest -PackageRoot $root -RunId $perf.RunId -CollectionMode Direct -Confirm:$false
        { Invoke-SsasHealthBaseline -PackageRoot $root -RulesPath (Join-Path $PSScriptRoot '../config/rules/baseline.json') } |
            Should -Throw '*XEvents capture identity or event count is invalid*'
    }

    It 'keeps one-server comparison inapplicable and rejects tampered canonical provenance' {
        $singleRoot = Join-Path $TestDrive 'SingleServerComparison'
        & (Join-Path $PSScriptRoot '../tools/New-SyntheticEvidence.ps1') -OutputRoot $singleRoot
        $inventoryPath = Join-Path $singleRoot 'inventory.csv'
        $inventory = Import-Csv -LiteralPath $inventoryPath
        $inventory | Where-Object ServerId -eq 'SYN-ONPREM-01' |
            Export-Csv -LiteralPath $inventoryPath -Encoding utf8
        Remove-Item -LiteralPath (Join-Path $singleRoot 'runs/synthetic-pilot-001/SYN-AZURE-01') -Recurse -Force
        New-SsasHealthEvidenceManifest -PackageRoot $singleRoot -RunId 'synthetic-pilot-001' -CollectionMode OfflineExport | Out-Null

        $singleResult = Invoke-SsasHealthBaseline -PackageRoot $singleRoot -RulesPath (Join-Path $PSScriptRoot '../config/rules/baseline.json')
        $singleResult.Reports.EstateComparison.Status | Should -Be 'NotApplicable'
        Test-Path (Join-Path $singleRoot 'reports/estate-comparison.json') | Should -BeFalse

        $tamperedRoot = Join-Path $TestDrive 'TamperedComparisonProvenance'
        & (Join-Path $PSScriptRoot '../tools/New-SyntheticEvidence.ps1') -OutputRoot $tamperedRoot
        $null = Invoke-SsasHealthBaseline -PackageRoot $tamperedRoot -RulesPath (Join-Path $PSScriptRoot '../config/rules/baseline.json')
        $canonicalPath = Join-Path $tamperedRoot 'normalized/1.0.0/canonical-evidence.json'
        $modelInventoryPath = Join-Path $tamperedRoot 'normalized/1.0.0/model-inventory.json'
        $originalModelInventory = Get-Content -LiteralPath $modelInventoryPath -Raw
        $invalidModelInventory = $originalModelInventory | ConvertFrom-Json -AsHashtable
        $invalidModelInventory.Remove('Tables')
        $invalidModelInventory | ConvertTo-Json -Depth 100 | Set-Content -LiteralPath $modelInventoryPath -Encoding utf8
        { Publish-SsasHealthHealthReport -PackageRoot $tamperedRoot } |
            Should -Throw '*Estate comparison model inventory does not match its schema*'
        $originalModelInventory | Set-Content -LiteralPath $modelInventoryPath -Encoding utf8

        $canonical = Get-Content -LiteralPath $canonicalPath -Raw | ConvertFrom-Json -AsHashtable
        $serverEvidence = $canonical.Evidence | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_.ServerId) } |
            Select-Object -First 1
        $serverEvidence.SourceSha256 = '0' * 64
        $canonical | ConvertTo-Json -Depth 100 | Set-Content -LiteralPath $canonicalPath -Encoding utf8
        foreach ($reportName in @('estate-comparison.json', 'estate-comparison.csv', 'estate-comparison.html')) {
            $reportPath = Join-Path $tamperedRoot "reports/$reportName"
            if (Test-Path -LiteralPath $reportPath) {
                Remove-Item -LiteralPath $reportPath -Force
            }
        }
        { Publish-SsasHealthHealthReport -PackageRoot $tamperedRoot } |
            Should -Throw '*Canonical evidence source does not match its verified manifest*'
        Test-Path (Join-Path $tamperedRoot 'reports/estate-comparison.json') | Should -BeFalse
    }

    It 'compares canonical values when objects have no properties' {
        InModuleScope SSAS.HealthCheck {
            Test-SsasHealthCanonicalValueEqual -Expected ([ordered]@{}) -Actual ([ordered]@{}) |
                Should -BeTrue
            Test-SsasHealthCanonicalValueEqual -Expected ([ordered]@{}) -Actual ([ordered]@{ Field = 'value' }) |
                Should -BeFalse
        }
    }

    It 'seals a staged customer export as OfflineExport and verifies its manifest' {
        $packageRoot = Join-Path $TestDrive 'OfflineExport'
        $evidencePath = Join-Path $packageRoot 'runs/export-001/SYN-EXPORT-01/host'
        $null = New-Item -ItemType Directory -Path $evidencePath -Force
        Write-SyntheticHostConfig -Path (Join-Path $evidencePath 'host-config.json') -RunId 'export-001' -ServerId 'SYN-EXPORT-01'
        $inventoryPath = Join-Path $TestDrive 'offline-inventory.csv'
        "ServerId,InstanceId,Platform`nSYN-EXPORT-01,SYN-EXPORT-01\TABULAR,OnPremises" |
            Set-Content -LiteralPath $inventoryPath -Encoding utf8
        $inventoryHash = (Get-FileHash -LiteralPath $inventoryPath -Algorithm SHA256).Hash

        $result = New-SsasHealthOfflineEvidencePackage -PackageRoot $packageRoot -RunId export-001 -InventoryPath $inventoryPath

        $result.Status | Should -Be 'Succeeded'
        $result.InventoryCount | Should -Be 1
        $result.VerifiedArtifactCount | Should -Be 2
        (Get-FileHash -LiteralPath $inventoryPath -Algorithm SHA256).Hash | Should -Be $inventoryHash
        (Import-Csv -LiteralPath (Join-Path $packageRoot 'inventory.csv')).InstanceId | Should -Be 'instance-0001'
        (Get-Content -LiteralPath (Join-Path $packageRoot 'package.json') -Raw | ConvertFrom-Json).CollectionMode |
            Should -Be 'OfflineExport'
        Test-Json -LiteralPath (Join-Path $packageRoot 'package.json') -SchemaFile (Join-Path $PSScriptRoot '../schemas/raw/package.schema.json') |
            Should -BeTrue
        Test-Json -LiteralPath (Join-Path $packageRoot 'manifest.json') -SchemaFile (Join-Path $PSScriptRoot '../schemas/manifest/evidence-manifest.schema.json') |
            Should -BeTrue
    }

    It 'preserves an already-sanitized package-root inventory when sealing' {
        $packageRoot = Join-Path $TestDrive 'OfflineExportExistingInventory'
        $evidencePath = Join-Path $packageRoot 'runs/export-existing/SYN-EXPORT-04/host'
        $null = New-Item -ItemType Directory -Path $evidencePath -Force
        Write-SyntheticHostConfig -Path (Join-Path $evidencePath 'host-config.json') -RunId 'export-existing' -ServerId 'SYN-EXPORT-04'
        $inventoryPath = Join-Path $packageRoot 'inventory.csv'
        "ServerId,InstanceId,Platform`nSYN-EXPORT-04,instance-0001,OnPremises" |
            Set-Content -LiteralPath $inventoryPath -Encoding utf8
        $inventoryHash = (Get-FileHash -LiteralPath $inventoryPath -Algorithm SHA256).Hash

        $result = New-SsasHealthOfflineEvidencePackage -PackageRoot $packageRoot -RunId export-existing

        $result.Status | Should -Be 'Succeeded'
        (Get-FileHash -LiteralPath $inventoryPath -Algorithm SHA256).Hash | Should -Be $inventoryHash
    }

    It 'does not create or copy package files under WhatIf' {
        $packageRoot = Join-Path $TestDrive 'OfflineExportWhatIf'
        $evidencePath = Join-Path $packageRoot 'runs/export-002/SYN-EXPORT-02/host'
        $null = New-Item -ItemType Directory -Path $evidencePath -Force
        Write-SyntheticHostConfig -Path (Join-Path $evidencePath 'host-config.json') -RunId 'export-002' -ServerId 'SYN-EXPORT-02'
        $inventoryPath = Join-Path $TestDrive 'offline-inventory-whatif.csv'
        "ServerId,InstanceId,Platform`nSYN-EXPORT-02,instance-0001,OnPremises" |
            Set-Content -LiteralPath $inventoryPath -Encoding utf8

        $result = New-SsasHealthOfflineEvidencePackage -PackageRoot $packageRoot -RunId export-002 -InventoryPath $inventoryPath -WhatIf

        $result.Status | Should -Be 'NotCreated'
        Test-Path (Join-Path $packageRoot 'package.json') | Should -BeFalse
        Test-Path (Join-Path $packageRoot 'manifest.json') | Should -BeFalse
        Test-Path (Join-Path $packageRoot 'inventory.csv') | Should -BeFalse
    }

    It 'rejects unsafe inventory identifiers before writing package metadata' {
        $packageRoot = Join-Path $TestDrive 'OfflineExportInvalid'
        $evidencePath = Join-Path $packageRoot 'runs/export-003/SYN-EXPORT-03/host'
        $null = New-Item -ItemType Directory -Path $evidencePath -Force
        Write-SyntheticHostConfig -Path (Join-Path $evidencePath 'host-config.json') -RunId 'export-003' -ServerId 'SYN-EXPORT-03'
        $inventoryPath = Join-Path $TestDrive 'offline-inventory-invalid.csv'
        "ServerId,InstanceId,Platform`n../outside,SYN-EXPORT-03\TABULAR,OnPremises" |
            Set-Content -LiteralPath $inventoryPath -Encoding utf8

        { New-SsasHealthOfflineEvidencePackage -PackageRoot $packageRoot -RunId export-003 -InventoryPath $inventoryPath } |
            Should -Throw '*safe ServerId*'
        Test-Path (Join-Path $packageRoot 'package.json') | Should -BeFalse
    }

    It 'projects allowlisted Tabular DMV metadata into model entities with evidence lineage' {
        $modelRoot = Join-Path $TestDrive 'ModelInventoryEvidence'
        & (Join-Path $PSScriptRoot '../tools/New-SyntheticEvidence.ps1') -OutputRoot $modelRoot
        $serverRoot = Join-Path $modelRoot 'runs/synthetic-pilot-001/SYN-ONPREM-01'
        $rowsets = [ordered]@{
            TMSCHEMA_MODEL = '<root><row><DefaultMode>1</DefaultMode></row></root>'
            TMSCHEMA_TABLES = '<root><row><ID>2</ID></row></root>'
            TMSCHEMA_MEASURES = '<root><row><ID>3</ID><TableID>2</TableID></row></root>'
            TMSCHEMA_PARTITIONS = '<root><row><ID>4</ID><TableID>2</TableID><Mode>0</Mode><State>Ready</State></row></root>'
            TMSCHEMA_RELATIONSHIPS = '<root><row><ID>5</ID><IsActive>false</IsActive></row></root>'
        }
        Set-SyntheticModelRowset -ServerRoot $serverRoot -Rowsets $rowsets
        $null = New-SsasHealthEvidenceManifest -PackageRoot $modelRoot -RunId 'synthetic-pilot-001'
        $manifest = Get-Content -LiteralPath (Join-Path $modelRoot 'manifest.json') -Raw | ConvertFrom-Json
        $modelArtifact = $manifest.Artifacts | Where-Object RelativePath -like '*/SYN-ONPREM-01/ssas/dmv/catalog-*/TMSCHEMA_MODEL.xml'
        $modelArtifact.SourceCommandId | Should -Be 'DMV-TMSCHEMA_MODEL-v1'
        $modelArtifact.InstanceId | Should -Be 'instance-0001'

        $result = ConvertTo-SsasHealthCanonicalEvidence -PackageRoot $modelRoot
        $inventoryPath = Join-Path $modelRoot 'normalized/1.0.0/model-inventory.json'
        $inventory = Get-Content -LiteralPath $inventoryPath -Raw | ConvertFrom-Json
        $model = $inventory.Models | Where-Object ServerId -eq 'SYN-ONPREM-01' | Select-Object -First 1
        $table = $inventory.Tables | Select-Object -First 1
        $measure = $inventory.Measures | Select-Object -First 1
        $partition = $inventory.Partitions | Select-Object -First 1
        $relationship = $inventory.Relationships | Select-Object -First 1

        $result.ModelInventoryPath | Should -Be $inventoryPath
        $model.ModelName | Should -BeNullOrEmpty
        $model.ModelMode | Should -Be '1'
        $model.EvidenceIds.Count | Should -Be 5
        $table.TableName | Should -BeNullOrEmpty
        $measure.TableId | Should -Be $table.TableId
        $partition.TableId | Should -Be $table.TableId
        $partition.State | Should -Be 'Ready'
        $relationship.IsActive | Should -BeFalse
        $inventory | ConvertTo-Json -Depth 20 | Should -Not -Match 'not projected'
        Test-Json -LiteralPath $inventoryPath -SchemaFile (Join-Path $PSScriptRoot '../schemas/canonical/model-inventory.schema.json') |
            Should -BeTrue
    }

    It 'never classifies a server with missing baseline evidence as Healthy' {
        $incompleteRoot = Join-Path $TestDrive 'IncompleteEvidence'
        & (Join-Path $PSScriptRoot '../tools/New-SyntheticEvidence.ps1') -OutputRoot $incompleteRoot -OmitOnPremModel
        $result = Invoke-SsasHealthBaseline -PackageRoot $incompleteRoot -RulesPath (Join-Path $PSScriptRoot '../config/rules/baseline.json')
        $result.Status | Should -Be 'Partial'
        $triage = Get-Content (Join-Path $incompleteRoot 'normalized/1.0.0/triage.json') -Raw | ConvertFrom-Json
        ($triage.Decisions | Where-Object ServerId -eq 'SYN-ONPREM-01').Status | Should -Be 'Incomplete'
        $findings = Get-Content (Join-Path $incompleteRoot 'normalized/1.0.0/findings.json') -Raw | ConvertFrom-Json
        $recommendations = Get-Content (Join-Path $incompleteRoot 'normalized/1.0.0/recommendations.json') -Raw | ConvertFrom-Json
        $modelFinding = $findings.Findings | Where-Object { $_.ServerId -eq 'SYN-ONPREM-01' -and $_.RuleId -eq 'EVIDENCE-SSAS-MODEL' }
        $modelRecommendation = $recommendations.Recommendations | Where-Object FindingId -eq $modelFinding.FindingId
        $modelFinding.Status | Should -Be 'ReviewRequired'
        $modelFinding.EvidenceIds.Count | Should -BeGreaterThan 0
        $modelRecommendation.ReviewStatus | Should -Be 'HumanReviewRequired'
        $modelRecommendation.Priority | Should -Be 'P1'
        $result.Findings.FindingCount | Should -Be $findings.Findings.Count
        $result.Findings.RecommendationCount | Should -Be $recommendations.Recommendations.Count
    }

    It 'propagates collector failures and rejects contradictory source outcomes' {
        $root = Join-Path $TestDrive 'TruthfulStatus'
        & (Join-Path $PSScriptRoot '../tools/New-SyntheticEvidence.ps1') -OutputRoot $root
        $statusPath = Join-Path $root 'runs/synthetic-pilot-001/SYN-ONPREM-01/host/collector-status.json'
        $outcome = Get-Content -LiteralPath $statusPath -Raw | ConvertFrom-Json -AsHashtable
        foreach ($status in @('Partial', 'Failed')) {
            $outcome.Status = $status
            $outcome | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $statusPath -Encoding utf8
            $manifest = New-SsasHealthEvidenceManifest -PackageRoot $root -RunId 'synthetic-pilot-001'
            ($manifest.Artifacts | Where-Object RelativePath -like '*/SYN-ONPREM-01/host/host-config.json').Status |
                Should -Be $status
            $result = Invoke-SsasHealthBaseline -PackageRoot $root -RulesPath (Join-Path $PSScriptRoot '../config/rules/baseline.json')
            $result.Completeness | Should -Be 'Incomplete'
            $decisions = (Get-Content -LiteralPath (Join-Path $root 'normalized/1.0.0/triage.json') -Raw | ConvertFrom-Json).Decisions
            ($decisions | Where-Object ServerId -eq 'SYN-ONPREM-01').Status | Should -Be 'Incomplete'
            ($decisions | Where-Object ServerId -eq 'SYN-AZURE-01').Status | Should -Be 'Healthy'
        }
        $manifest = Get-Content -LiteralPath (Join-Path $root 'manifest.json') -Raw | ConvertFrom-Json -AsHashtable
        $artifact = $manifest.Artifacts | Where-Object RelativePath -like '*/SYN-ONPREM-01/host/host-config.json'
        $artifact.Status = 'Partial'
        Update-SyntheticManifestCommitment -PackageRoot $root -Manifest $manifest
        { Import-SsasHealthOfflineEvidence -PackageRoot $root } | Should -Throw '*contradicts its source outcome*'

        $dmvStatusPath = Join-Path $root 'runs/synthetic-pilot-001/SYN-ONPREM-01/ssas/dmv/collector-status.json'
        $dmvStatus = Get-Content -LiteralPath $dmvStatusPath -Raw | ConvertFrom-Json -AsHashtable
        $dmvStatus.Rowsets[0].Status = 'Failed'
        $dmvStatus | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $dmvStatusPath -Encoding utf8
        { New-SsasHealthEvidenceManifest -PackageRoot $root -RunId 'synthetic-pilot-001' } |
            Should -Throw '*contradicts its rowset outcomes*'
    }

    It 'rejects invalid status vocabulary and tampered canonical records' {
        $root = Join-Path $TestDrive 'StatusTampering'
        & (Join-Path $PSScriptRoot '../tools/New-SyntheticEvidence.ps1') -OutputRoot $root
        $manifest = Get-Content -LiteralPath (Join-Path $root 'manifest.json') -Raw | ConvertFrom-Json -AsHashtable
        $artifact = $manifest.Artifacts | Where-Object RelativePath -like '*/SYN-ONPREM-01/host/host-config.json'
        $artifact.Status = 'NotCollected'
        Update-SyntheticManifestCommitment -PackageRoot $root -Manifest $manifest
        { Import-SsasHealthOfflineEvidence -PackageRoot $root } | Should -Throw
        $artifact.Status = 'NotApplicable'
        Update-SyntheticManifestCommitment -PackageRoot $root -Manifest $manifest
        { Import-SsasHealthOfflineEvidence -PackageRoot $root } | Should -Throw

        $null = New-SsasHealthEvidenceManifest -PackageRoot $root -RunId 'synthetic-pilot-001'
        $canonical = ConvertTo-SsasHealthCanonicalEvidence -PackageRoot $root
        $document = Get-Content -LiteralPath $canonical.OutputPath -Raw | ConvertFrom-Json -AsHashtable
        ($document.Evidence | Where-Object RelativePath -like '*/SYN-ONPREM-01/host/host-config.json').Status = 'Partial'
        $document | ConvertTo-Json -Depth 50 | Set-Content -LiteralPath $canonical.OutputPath -Encoding utf8
        { Invoke-SsasHealthRuleEvaluation -CanonicalPath $canonical.OutputPath -RulesPath (Join-Path $PSScriptRoot '../config/rules/baseline.json') } |
            Should -Throw

        $canonical = ConvertTo-SsasHealthCanonicalEvidence -PackageRoot $root
        $document = Get-Content -LiteralPath $canonical.OutputPath -Raw | ConvertFrom-Json -AsHashtable
        $hostRecord = $document.Evidence | Where-Object RelativePath -like '*/SYN-ONPREM-01/host/host-config.json'
        $hostRecord.Payload.OperatingSystem[0].Version = '99.0'
        $document | ConvertTo-Json -Depth 50 | Set-Content -LiteralPath $canonical.OutputPath -Encoding utf8
        { Invoke-SsasHealthRuleEvaluation -CanonicalPath $canonical.OutputPath -RulesPath (Join-Path $PSScriptRoot '../config/rules/baseline.json') } |
            Should -Throw '*payload does not match its verified source file*'

        foreach ($identityField in @('ServerId', 'InstanceId')) {
            $canonical = ConvertTo-SsasHealthCanonicalEvidence -PackageRoot $root
            $document = Get-Content -LiteralPath $canonical.OutputPath -Raw | ConvertFrom-Json -AsHashtable
            $hostRecord = $document.Evidence | Where-Object RelativePath -like '*/SYN-ONPREM-01/host/host-config.json'
            $hostRecord[$identityField] = if ($identityField -eq 'ServerId') { 'SYN-AZURE-01' } else { 'instance-0002' }
            $document | ConvertTo-Json -Depth 50 | Set-Content -LiteralPath $canonical.OutputPath -Encoding utf8
            { Invoke-SsasHealthRuleEvaluation -CanonicalPath $canonical.OutputPath -RulesPath (Join-Path $PSScriptRoot '../config/rules/baseline.json') } |
                Should -Throw
        }
    }

    It 'does not treat empty or unverified required DMV output as complete' {
        $root = Join-Path $TestDrive 'InvalidDmvOutput'
        & (Join-Path $PSScriptRoot '../tools/New-SyntheticEvidence.ps1') -OutputRoot $root
        $dmvPath = Join-Path $root 'runs/synthetic-pilot-001/SYN-ONPREM-01/ssas/dmv'
        $statusPath = Join-Path $dmvPath 'collector-status.json'
        $status = Get-Content -LiteralPath $statusPath -Raw | ConvertFrom-Json -AsHashtable
        $rowset = $status.Rowsets | Where-Object Rowset -eq 'DISCOVER_PROPERTIES'
        $xmlPath = Join-Path $dmvPath 'DISCOVER_PROPERTIES.xml'
        '<root />' | Set-Content -LiteralPath $xmlPath -Encoding utf8
        $rowset.Sha256 = (Get-FileHash -LiteralPath $xmlPath -Algorithm SHA256).Hash.ToLowerInvariant()
        $status | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $statusPath -Encoding utf8
        { New-SsasHealthEvidenceManifest -PackageRoot $root -RunId 'synthetic-pilot-001' } |
            Should -Throw '*shape or row count*'
        $rowset.RowCount = 0
        $status | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $statusPath -Encoding utf8
        $manifest = New-SsasHealthEvidenceManifest -PackageRoot $root -RunId 'synthetic-pilot-001'
        ($manifest.Artifacts | Where-Object RelativePath -like '*/SYN-ONPREM-01/ssas/dmv/DISCOVER_PROPERTIES.xml').Status |
            Should -Be 'Partial'
        ((Test-SsasHealthEvidenceCompleteness -PackageRoot $root).Servers |
            Where-Object ServerId -eq 'SYN-ONPREM-01').MissingKinds | Should -Contain 'ssas/dmv'
        Remove-Item -LiteralPath $statusPath
        { New-SsasHealthEvidenceManifest -PackageRoot $root -RunId 'synthetic-pilot-001' } |
            Should -Throw '*Privacy provenance is missing*'
    }

    It 'computes equivalent direct and offline completeness and canonical semantics' {
        $offlineRoot = Join-Path $TestDrive 'EquivalentOffline'
        $directRoot = Join-Path $TestDrive 'EquivalentDirect'
        & (Join-Path $PSScriptRoot '../tools/New-SyntheticEvidence.ps1') -OutputRoot $offlineRoot
        Copy-Item -LiteralPath $offlineRoot -Destination $directRoot -Recurse
        $packagePath = Join-Path $directRoot 'package.json'
        $package = Get-Content -LiteralPath $packagePath -Raw | ConvertFrom-Json -AsHashtable
        $package.CollectionMode = 'Direct'
        $package | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $packagePath -Encoding utf8
        foreach ($file in @('vm-inventory.json', 'monitor-metrics.json')) {
            $path = Join-Path $directRoot "runs/synthetic-pilot-001/SYN-AZURE-01/azure/$file"
            $payload = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json -AsHashtable
            $payload.CollectionMode = 'Direct'
            $payload | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $path -Encoding utf8
        }
        $null = New-SsasHealthEvidenceManifest -PackageRoot $directRoot -RunId 'synthetic-pilot-001'
        foreach ($status in @('Succeeded', 'Partial')) {
            if ($status -eq 'Partial') {
                foreach ($root in @($offlineRoot, $directRoot)) {
                    $path = Join-Path $root 'runs/synthetic-pilot-001/SYN-ONPREM-01/host/collector-status.json'
                    $outcome = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json -AsHashtable
                    $outcome.Status = 'Partial'
                    $outcome | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $path -Encoding utf8
                    $null = New-SsasHealthEvidenceManifest -PackageRoot $root -RunId 'synthetic-pilot-001'
                }
            }
            $offline = Test-SsasHealthEvidenceCompleteness -PackageRoot $offlineRoot
            $direct = Test-SsasHealthEvidenceCompleteness -PackageRoot $directRoot
            $expected = if ($status -eq 'Succeeded') { 'Complete' } else { 'Incomplete' }
            $offline.Status | Should -Be $expected
            $direct.Status | Should -Be $expected
            ($offline.Servers | Where-Object ServerId -eq 'SYN-ONPREM-01').MissingKinds |
                Should -Be ($direct.Servers | Where-Object ServerId -eq 'SYN-ONPREM-01').MissingKinds

            $offlineCanonical = ConvertTo-SsasHealthCanonicalEvidence -PackageRoot $offlineRoot
            $directCanonical = ConvertTo-SsasHealthCanonicalEvidence -PackageRoot $directRoot
            $offlineRules = Invoke-SsasHealthRuleEvaluation `
                -CanonicalPath $offlineCanonical.OutputPath `
                -RulesPath (Join-Path $PSScriptRoot '../config/rules/baseline.json')
            $directRules = Invoke-SsasHealthRuleEvaluation `
                -CanonicalPath $directCanonical.OutputPath `
                -RulesPath (Join-Path $PSScriptRoot '../config/rules/baseline.json')
            $offlineTriage = Get-SsasHealthTriageStatus `
                -CompletenessPath (Join-Path $offlineRoot 'normalized/1.0.0/completeness.json') `
                -RuleResultsPath $offlineRules.OutputPath
            $directTriage = Get-SsasHealthTriageStatus `
                -CompletenessPath (Join-Path $directRoot 'normalized/1.0.0/completeness.json') `
                -RuleResultsPath $directRules.OutputPath
            $offlineRuleSemantics = (Get-Content -LiteralPath $offlineRules.OutputPath -Raw | ConvertFrom-Json).Results |
                Sort-Object ServerId, RuleId |
                Select-Object ServerId, InstanceId, RuleId, Passed, Operator, Expected, Observed, ReasonCode
            $directRuleSemantics = (Get-Content -LiteralPath $directRules.OutputPath -Raw | ConvertFrom-Json).Results |
                Sort-Object ServerId, RuleId |
                Select-Object ServerId, InstanceId, RuleId, Passed, Operator, Expected, Observed, ReasonCode
            ($offlineRuleSemantics | ConvertTo-Json -Depth 20 -Compress) |
                Should -Be ($directRuleSemantics | ConvertTo-Json -Depth 20 -Compress)
            $offlineTriageSemantics = (Get-Content -LiteralPath $offlineTriage.OutputPath -Raw | ConvertFrom-Json).Decisions |
                Sort-Object ServerId |
                Select-Object ServerId, InstanceId, Status, Score, Confidence, HardTriggers, RuleIds, ReasonCodes
            $directTriageSemantics = (Get-Content -LiteralPath $directTriage.OutputPath -Raw | ConvertFrom-Json).Decisions |
                Sort-Object ServerId |
                Select-Object ServerId, InstanceId, Status, Score, Confidence, HardTriggers, RuleIds, ReasonCodes
            ($offlineTriageSemantics | ConvertTo-Json -Depth 20 -Compress) |
                Should -Be ($directTriageSemantics | ConvertTo-Json -Depth 20 -Compress)
        }

        $offlineCanonical = ConvertTo-SsasHealthCanonicalEvidence -PackageRoot $offlineRoot
        $directCanonical = ConvertTo-SsasHealthCanonicalEvidence -PackageRoot $directRoot
        $getSemantics = {
            param($CanonicalPath)
            $document = Get-Content -LiteralPath $CanonicalPath -Raw | ConvertFrom-Json -AsHashtable
            @($document.Evidence | Sort-Object RelativePath | ForEach-Object {
                    $payload = $_.Payload
                    if ($payload -is [System.Collections.IDictionary] -and $payload.Contains('CollectionMode')) {
                        $payload = [ordered]@{}
                        foreach ($key in $_.Payload.Keys) {
                            if ([string]$key -cne 'CollectionMode') {
                                $payload[$key] = $_.Payload[$key]
                            }
                        }
                    }
                    [ordered]@{
                        ServerId = $_.ServerId
                        RelativePath = $_.RelativePath
                        Kind = $_.Kind
                        Status = $_.Status
                        Payload = $payload
                    }
                })
        }
        $offlineSemantics = & $getSemantics $offlineCanonical.OutputPath
        $directSemantics = & $getSemantics $directCanonical.OutputPath
        (ConvertTo-Json -InputObject $offlineSemantics -Depth 100 -Compress) |
            Should -Be (ConvertTo-Json -InputObject $directSemantics -Depth 100 -Compress)
        $offlineModelInventory = Get-Content -LiteralPath (Join-Path $offlineRoot 'normalized/1.0.0/model-inventory.json') -Raw
        $directModelInventory = Get-Content -LiteralPath (Join-Path $directRoot 'normalized/1.0.0/model-inventory.json') -Raw
        (ConvertFrom-Json -InputObject $offlineModelInventory | ConvertTo-Json -Depth 100 -Compress) |
            Should -Be (ConvertFrom-Json -InputObject $directModelInventory | ConvertTo-Json -Depth 100 -Compress)
    }

    It 'rejects a tampered derived model inventory before estate reporting' {
        $root = Join-Path $TestDrive 'TamperedModelInventory'
        & (Join-Path $PSScriptRoot '../tools/New-SyntheticEvidence.ps1') -OutputRoot $root
        $null = Invoke-SsasHealthBaseline -PackageRoot $root -RulesPath (Join-Path $PSScriptRoot '../config/rules/baseline.json')
        $modelInventoryPath = Join-Path $root 'normalized/1.0.0/model-inventory.json'
        $modelInventory = Get-Content -LiteralPath $modelInventoryPath -Raw | ConvertFrom-Json -AsHashtable
        $modelInventory.Models[0].ModelMode = 'tampered'
        $modelInventory | ConvertTo-Json -Depth 50 | Set-Content -LiteralPath $modelInventoryPath -Encoding utf8

        $module = Get-Module SSAS.HealthCheck
        $reportCommand = {
            param($PackageRoot)
            New-SsasHealthEstateComparisonReport -PackageRoot $PackageRoot
        }
        { & $module $reportCommand $root } |
            Should -Throw '*model inventory does not match the verified canonical evidence*'
    }

    It 'does not apply an evidence-free failed rule to another server' {
        $root = Join-Path $TestDrive 'TriageIsolation'
        & (Join-Path $PSScriptRoot '../tools/New-SyntheticEvidence.ps1') -OutputRoot $root -OmitOnPremModel
        Invoke-SsasHealthBaseline -PackageRoot $root -RulesPath (Join-Path $PSScriptRoot '../config/rules/baseline.json') |
            Out-Null
        $decisions = (Get-Content -LiteralPath (Join-Path $root 'normalized/1.0.0/triage.json') -Raw |
            ConvertFrom-Json).Decisions
        ($decisions | Where-Object ServerId -eq 'SYN-ONPREM-01').Status | Should -Be 'Incomplete'
        ($decisions | Where-Object ServerId -eq 'SYN-AZURE-01').Status | Should -Be 'Healthy'
    }

    It 'requires Azure evidence for Azure VM inventory entries' {
        $azureRoot = Join-Path $TestDrive 'MissingAzureEvidence'
        & (Join-Path $PSScriptRoot '../tools/New-SyntheticEvidence.ps1') -OutputRoot $azureRoot -OmitAzureEvidence
        $result = Invoke-SsasHealthBaseline -PackageRoot $azureRoot -RulesPath (Join-Path $PSScriptRoot '../config/rules/baseline.json')
        $result.Completeness | Should -Be 'Incomplete'
        $triage = Get-Content (Join-Path $azureRoot 'normalized/1.0.0/triage.json') -Raw | ConvertFrom-Json
        ($triage.Decisions | Where-Object ServerId -eq 'SYN-AZURE-01').Status | Should -Be 'Incomplete'
    }

    It 'creates review findings for an inventory server with no evidence without implying Healthy' {
        $emptyRoot = Join-Path $TestDrive 'NoServerEvidence'
        $null = New-Item -ItemType Directory -Path $emptyRoot -Force
        $runId = 'no-evidence-001'
        [pscustomobject]@{
            ServerId = 'SYN-EMPTY-01'
            InstanceId = 'instance-0001'
            Platform = 'OnPremises'
        } | Export-Csv -LiteralPath (Join-Path $emptyRoot 'inventory.csv') -Encoding utf8
        [ordered]@{
            PackageSchemaVersion = '1.0.0'
            PackageVersion = '0.1.0'
            RunId = $runId
            CollectionMode = 'OfflineExport'
            CreatedAtUtc = [DateTime]::UtcNow.ToString('o')
        } | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $emptyRoot 'package.json') -Encoding utf8
        New-SsasHealthEvidenceManifest -PackageRoot $emptyRoot -RunId $runId -CollectionMode OfflineExport | Out-Null

        $result = Invoke-SsasHealthBaseline -PackageRoot $emptyRoot -RulesPath (Join-Path $PSScriptRoot '../config/rules/baseline.json')
        $triage = Get-Content -LiteralPath (Join-Path $emptyRoot 'normalized/1.0.0/triage.json') -Raw | ConvertFrom-Json
        $findings = Get-Content -LiteralPath (Join-Path $emptyRoot 'normalized/1.0.0/findings.json') -Raw | ConvertFrom-Json
        $ruleResults = Get-Content -LiteralPath (Join-Path $emptyRoot 'normalized/1.0.0/rule-results.json') -Raw |
            ConvertFrom-Json
        $triage.Decisions[0].Status | Should -Be 'Incomplete'
        $result.Findings.FindingCount | Should -Be 4
        @($findings.Findings | Where-Object { $_.EvidenceIds.Count -ne 0 }).Count | Should -Be 0
        @($ruleResults.Results | Where-Object {
                $_.EvidenceAssociation -eq 'ServerBoundMissingEvidence' -and $_.ServerId -eq 'SYN-EMPTY-01'
            }).Count | Should -Be 4
    }

    It 'rejects executable rule properties' {
        $rulesPath = Join-Path $TestDrive 'unsafe-rules.json'
        '{"SchemaVersion":"1.0.0","Rules":[{"RuleId":"UNSAFE","Title":"x","Severity":"High","Operator":"EvidenceKindPresent","Value":"host","Fix":"Invoke-Expression"}]}' |
            Set-Content $rulesPath
        $safeRoot = Join-Path $TestDrive 'SafeRulesEvidence'
        & (Join-Path $PSScriptRoot '../tools/New-SyntheticEvidence.ps1') -OutputRoot $safeRoot
        $null = ConvertTo-SsasHealthCanonicalEvidence -PackageRoot $safeRoot
        $canonicalPath = Join-Path $safeRoot 'normalized/1.0.0/canonical-evidence.json'
        { Invoke-SsasHealthRuleEvaluation -CanonicalPath $canonicalPath -RulesPath $rulesPath } | Should -Throw '*executable construct*'
    }

    It 'creates review-only findings and recommendations with stable IDs and safe report rendering' {
        $rulesPath = Join-Path $TestDrive 'advisory-rules.json'
        $rules = [ordered]@{
            SchemaVersion = '1.0.0'
            Rules = @(
                [ordered]@{
                    RuleId = 'SYNTHETIC-ADVISORY'
                    Title = '<script>alert(1)</script>'
                    Severity = 'High'
                    Operator = 'EvidenceKindPresent'
                    Value = 'synthetic-kind-never-collected'
                    FindingDescription = '<img src=x onerror=alert(2)>'
                    RecommendationText = '=HYPERLINK("https://example.invalid","click")'
                }
            )
        }
        $rules | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $rulesPath -Encoding utf8
        $packageRoot = Join-Path $TestDrive 'AdvisoryEvidence'
        & (Join-Path $PSScriptRoot '../tools/New-SyntheticEvidence.ps1') -OutputRoot $packageRoot

        $firstRun = Invoke-SsasHealthBaseline -PackageRoot $packageRoot -RulesPath $rulesPath
        $findingsPath = Join-Path $packageRoot 'normalized/1.0.0/findings.json'
        $recommendationsPath = Join-Path $packageRoot 'normalized/1.0.0/recommendations.json'
        $findings = Get-Content -LiteralPath $findingsPath -Raw | ConvertFrom-Json
        $recommendations = Get-Content -LiteralPath $recommendationsPath -Raw | ConvertFrom-Json
        Test-Json -LiteralPath $findingsPath -SchemaFile (Join-Path $PSScriptRoot '../schemas/canonical/findings.schema.json') |
            Should -BeTrue
        Test-Json -LiteralPath $recommendationsPath -SchemaFile (Join-Path $PSScriptRoot '../schemas/canonical/recommendations.schema.json') |
            Should -BeTrue
        $findings.Findings.Count | Should -Be 2
        $recommendations.Recommendations.Count | Should -Be 2
        $recommendations.Recommendations[0].Priority | Should -Be 'P1'
        $recommendations.Recommendations[0].ReviewStatus | Should -Be 'HumanReviewRequired'
        $findings.Findings[0].EvidenceIds.Count | Should -BeGreaterThan 0
        $firstIds = @($findings.Findings | ForEach-Object FindingId)
        $firstRun.Findings.Status | Should -Be 'Succeeded'

        $secondRun = Invoke-SsasHealthBaseline -PackageRoot $packageRoot -RulesPath $rulesPath
        $secondFindings = Get-Content -LiteralPath $findingsPath -Raw | ConvertFrom-Json
        @($secondFindings.Findings | ForEach-Object FindingId) | Should -Be $firstIds
        $secondRun.Findings.RecommendationCount | Should -Be 2

        $html = Get-Content -LiteralPath (Join-Path $packageRoot 'reports/assessment-review.html') -Raw
        $html.Contains('&lt;script&gt;alert(1)&lt;/script&gt;') | Should -BeTrue
        $html.Contains('&lt;img src=x onerror=alert(2)&gt;') | Should -BeTrue
        $html.Contains('<script>alert(1)</script>') | Should -BeFalse
        $csv = Import-Csv -LiteralPath (Join-Path $packageRoot 'reports/recommendations-register.csv')
        $csv[0].Text | Should -Be "'=HYPERLINK(`"https://example.invalid`",`"click`")"
    }

    It 'rejects rule results containing fabricated evidence references' {
        $packageRoot = Join-Path $TestDrive 'FabricatedFindingEvidence'
        & (Join-Path $PSScriptRoot '../tools/New-SyntheticEvidence.ps1') -OutputRoot $packageRoot
        $null = ConvertTo-SsasHealthCanonicalEvidence -PackageRoot $packageRoot
        $canonicalPath = Join-Path $packageRoot 'normalized/1.0.0/canonical-evidence.json'
        $rulesPath = Join-Path $PSScriptRoot '../config/rules/baseline.json'

        InModuleScope SSAS.HealthCheck -Parameters @{
            CanonicalPath = $canonicalPath
            RulesPath = $rulesPath
        } {
            param($CanonicalPath, $RulesPath)
            $null = Invoke-SsasHealthRuleEvaluation -CanonicalPath $CanonicalPath -RulesPath $RulesPath
            $resultsPath = Join-Path (Split-Path -Parent $CanonicalPath) 'rule-results.json'
            $ruleResults = Read-SsasHealthJson -Path $resultsPath
            $ruleResults.Results[0].EvidenceIds = @('ev-00000000000000000000')
            Write-SsasHealthJson -InputObject $ruleResults -Path $resultsPath
            {
                New-SsasHealthAssessmentAdvisory `
                    -CanonicalPath $CanonicalPath `
                    -RuleResultsPath $resultsPath `
                    -RulesPath $RulesPath
            } | Should -Throw '*fabricated EvidenceIds*'
        }
    }
}

Describe 'Read-only SSAS DMV collector' {
    BeforeAll {
        function global:Invoke-ASCmd {
            [CmdletBinding()]
            param(
                [string] $Server,
                [string] $Query,
                [string] $Database,
                [System.Management.Automation.PSCredential] $Credential
            )
        }
    }

    Context 'Direct baseline orchestration' {
        It 'runs both collectors, seals a Direct package, and preserves incomplete status' {
            Mock -CommandName Get-SsasHealthSSASDmvEvidence -ModuleName SSAS.HealthCheck {
                param($Server, $ServerId, $InstanceId, $RunId, $OutputRoot, $Credential, $Confirm, $ErrorAction)
                $path = Join-Path $OutputRoot "runs/$RunId/$ServerId/ssas/dmv"
                $null = New-Item -ItemType Directory -Path $path -Force
                [pscustomobject]@{ Status = 'Succeeded' }
            }
            Mock -CommandName Get-SsasHealthWindowsHostEvidence -ModuleName SSAS.HealthCheck {
                param($OutputRoot, $RunId, $ServerId, $InstanceId)
                $path = Join-Path $OutputRoot "runs/$RunId/$ServerId/host"
                $null = New-Item -ItemType Directory -Path $path -Force
                Write-SyntheticHostConfig -Path (Join-Path $path 'host-config.json') -RunId $RunId -ServerId $ServerId -InstanceId $InstanceId
                [pscustomobject]@{ Status = 'Succeeded' }
            }
            Mock -CommandName Get-SsasHealthWindowsPerfCounterEvidence -ModuleName SSAS.HealthCheck {
                param($OutputRoot, $RunId, $ServerId, $InstanceId)
                $path = Join-Path $OutputRoot "runs/$RunId/$ServerId/perf"
                $null = New-Item -ItemType Directory -Path $path -Force
                [ordered]@{
                    SchemaVersion = '1.1.0'
                    RunId = $RunId
                    ServerId = $ServerId
                    InstanceId = $InstanceId
                    CollectionMode = 'Direct'
                    CapturedAtUtc = [DateTime]::UtcNow.ToString('o')
                    Status = 'Succeeded'
                    Counters = @()
                    Samples = @()
                } | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $path 'performance-counters.json')
                [pscustomobject]@{ Status = 'Succeeded' }
            }
            Mock -CommandName Get-SsasHealthSqlAgentEvidence -ModuleName SSAS.HealthCheck {
                param($OutputRoot, $RunId, $ServerId, $InstanceId)
                $path = Join-Path $OutputRoot "runs/$RunId/$ServerId/jobs"
                $null = New-Item -ItemType Directory -Path $path -Force
                $queries = foreach ($queryId in @('jobs', 'schedules', 'latest-history')) {
                    [ordered]@{
                        QueryId = $queryId
                        Required = $true
                        Status = 'Succeeded'
                        RecordCount = 0
                        ErrorCode = $null
                    }
                }
                [ordered]@{
                    SchemaVersion = '1.1.0'
                    RunId = $RunId
                    ServerId = $ServerId
                    InstanceId = $InstanceId
                    CollectionMode = 'Direct'
                    CapturedAtUtc = [DateTime]::UtcNow.ToString('o')
                    Status = 'Succeeded'
                    Queries = @($queries)
                    Jobs = @()
                    Schedules = @()
                    LatestHistory = @()
                } | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath (Join-Path $path 'sql-agent.json')
                [pscustomobject]@{ Status = 'Succeeded' }
            }
            Mock -CommandName Wait-SsasHealthDeepDiveInterval -ModuleName SSAS.HealthCheck {}
            Mock -CommandName Get-Counter -ModuleName SSAS.HealthCheck {
                param($Counter, $ComputerName, $ErrorAction)
                [pscustomobject]@{
                    CounterSamples = @(
                        [pscustomobject]@{
                            CookedValue = 2.5
                            Timestamp = [DateTime]::UtcNow
                            InstanceName = '_Total'
                        }
                    )
                }
            }
            $packageRoot = Join-Path $TestDrive 'DirectBaselineSuccess'

            $result = Invoke-SsasHealthDirectBaseline `
                -Server 'synthetic-ssas' `
                -ComputerName 'synthetic-host' `
                -ServerId 'SYN-DIRECT-01' `
                -InstanceId 'SYN-DIRECT-01\TABULAR' `
                -Platform OnPremises `
                -RunId 'direct-001' `
                -PackageRoot $packageRoot `
                -SqlAgentServer 'synthetic-engine' `
                -ApproveDeepDivePerfMon `
                -DeepDiveDurationSeconds 2 `
                -DeepDiveSampleIntervalSeconds 1 `
                -RulesPath (Join-Path $PSScriptRoot '../config/rules/baseline.json')

            $result.Status | Should -Be 'Partial'
            $result.Collectors.Count | Should -Be 5
            @($result.Collectors | Where-Object Status -ne 'Succeeded').Count |
                Should -Be 0 -Because ($result.Collectors | ConvertTo-Json -Compress)
            $result.Assessment.Completeness | Should -Be 'Incomplete'
            (Get-Content -LiteralPath (Join-Path $packageRoot 'package.json') -Raw | ConvertFrom-Json).CollectionMode |
                Should -Be 'Direct'
            Test-Json -LiteralPath (Join-Path $packageRoot 'runs/direct-001/SYN-DIRECT-01/collection-status.json') `
                -SchemaFile (Join-Path $PSScriptRoot '../schemas/raw/direct-run-status.schema.json') | Should -BeTrue
            $runStatus = Get-Content -LiteralPath (Join-Path $packageRoot 'runs/direct-001/SYN-DIRECT-01/collection-status.json') -Raw |
                ConvertFrom-Json
            $runStatus.Status | Should -Be 'Succeeded'
            ($runStatus.Collectors | Where-Object Collector -eq 'SSASDmv').Status | Should -Be 'Succeeded'
            ($runStatus.Collectors | Where-Object Collector -eq 'PerfMon').Status | Should -Be 'Succeeded'
            ($runStatus.Collectors | Where-Object Collector -eq 'DeepDivePerfMon').Status | Should -Be 'Succeeded'
            ($runStatus.Collectors | Where-Object Collector -eq 'SQLAgent').Status | Should -Be 'Succeeded'
            (Import-SsasHealthOfflineEvidence -PackageRoot $packageRoot).ExecutedContent | Should -BeFalse
        }

        It 'records a collector failure and continues with the remaining collector' {
            Mock -CommandName Get-SsasHealthSSASDmvEvidence -ModuleName SSAS.HealthCheck {
                throw [System.InvalidOperationException]::new('Synthetic collector failure.')
            }
            Mock -CommandName Get-SsasHealthWindowsHostEvidence -ModuleName SSAS.HealthCheck {
                param($OutputRoot, $RunId, $ServerId, $InstanceId)
                $path = Join-Path $OutputRoot "runs/$RunId/$ServerId/host"
                $null = New-Item -ItemType Directory -Path $path -Force
                Write-SyntheticHostConfig -Path (Join-Path $path 'host-config.json') -RunId $RunId -ServerId $ServerId -InstanceId $InstanceId
                [pscustomobject]@{ Status = 'Succeeded' }
            }
            Mock -CommandName Get-SsasHealthWindowsPerfCounterEvidence -ModuleName SSAS.HealthCheck {
                param($OutputRoot, $RunId, $ServerId, $InstanceId)
                $path = Join-Path $OutputRoot "runs/$RunId/$ServerId/perf"
                $null = New-Item -ItemType Directory -Path $path -Force
                [ordered]@{
                    SchemaVersion = '1.1.0'
                    RunId = $RunId
                    ServerId = $ServerId
                    InstanceId = $InstanceId
                    CollectionMode = 'Direct'
                    CapturedAtUtc = [DateTime]::UtcNow.ToString('o')
                    Status = 'Succeeded'
                    Counters = @()
                    Samples = @()
                } | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $path 'performance-counters.json')
                [pscustomobject]@{ Status = 'Succeeded' }
            }
            $packageRoot = Join-Path $TestDrive 'DirectBaselinePartial'

            $result = Invoke-SsasHealthDirectBaseline `
                -Server 'synthetic-ssas' `
                -ComputerName 'synthetic-host' `
                -ServerId 'SYN-DIRECT-02' `
                -InstanceId 'SYN-DIRECT-02\TABULAR' `
                -Platform OnPremises `
                -RunId 'direct-002' `
                -PackageRoot $packageRoot `
                -RulesPath (Join-Path $PSScriptRoot '../config/rules/baseline.json')

            $result.Status | Should -Be 'Partial'
            ($result.Collectors | Where-Object Collector -eq 'SSASDmv').Status | Should -Be 'Failed'
            ($result.Collectors | Where-Object Collector -eq 'SSASDmv').ErrorCode | Should -Be 'System.InvalidOperationException'
            ($result.Collectors | Where-Object Collector -eq 'WindowsHost').Status | Should -Be 'Succeeded'
            $runStatus = Get-Content -LiteralPath (Join-Path $packageRoot 'runs/direct-002/SYN-DIRECT-02/collection-status.json') -Raw |
                ConvertFrom-Json
            $runStatus.Status | Should -Be 'Partial'
            ($runStatus.Collectors | Where-Object Collector -eq 'SSASDmv').ErrorCode |
                Should -Be 'System.InvalidOperationException'
            Test-Path (Join-Path $packageRoot 'manifest.json') | Should -BeTrue
        }

        It 'does not initialize a package or call collectors under WhatIf' {
            Mock -CommandName Get-SsasHealthSSASDmvEvidence -ModuleName SSAS.HealthCheck
            Mock -CommandName Get-SsasHealthWindowsHostEvidence -ModuleName SSAS.HealthCheck
            Mock -CommandName Get-SsasHealthWindowsPerfCounterEvidence -ModuleName SSAS.HealthCheck
            Mock -CommandName Get-SsasHealthSqlAgentEvidence -ModuleName SSAS.HealthCheck
            $packageRoot = Join-Path $TestDrive 'DirectBaselineWhatIf'

            $result = Invoke-SsasHealthDirectBaseline `
                -Server 'synthetic-ssas' `
                -ComputerName 'synthetic-host' `
                -ServerId 'SYN-DIRECT-03' `
                -InstanceId 'SYN-DIRECT-03\TABULAR' `
                -Platform OnPremises `
                -RunId 'direct-003' `
                -PackageRoot $packageRoot `
                -RulesPath (Join-Path $PSScriptRoot '../config/rules/baseline.json') `
                -WhatIf

            $result.Status | Should -Be 'NotStarted'
            Should -Invoke -CommandName Get-SsasHealthSSASDmvEvidence -ModuleName SSAS.HealthCheck -Times 0
            Should -Invoke -CommandName Get-SsasHealthWindowsHostEvidence -ModuleName SSAS.HealthCheck -Times 0
            Should -Invoke -CommandName Get-SsasHealthWindowsPerfCounterEvidence -ModuleName SSAS.HealthCheck -Times 0
            Should -Invoke -CommandName Get-SsasHealthSqlAgentEvidence -ModuleName SSAS.HealthCheck -Times 0
            Test-Path $packageRoot | Should -BeFalse
        }

        Context 'Estate baseline orchestration' {
            BeforeAll {
                $script:EstateDmvFailureServer = $null
            }

            BeforeEach {
                Mock -CommandName Get-SsasHealthSSASDmvEvidence -ModuleName SSAS.HealthCheck {
                    param($Server, $ServerId, $InstanceId, $RunId, $OutputRoot)
                    if ($ServerId -eq $script:EstateDmvFailureServer) {
                        throw [System.InvalidOperationException]::new('Synthetic DMV failure.')
                    }
                    $path = Join-Path $OutputRoot "runs/$RunId/$ServerId/ssas/dmv"
                    $null = New-Item -ItemType Directory -Path $path -Force
                    [pscustomobject]@{ Status = 'Succeeded' }
                }
                Mock -CommandName Get-SsasHealthWindowsHostEvidence -ModuleName SSAS.HealthCheck {
                    param($ComputerName, $ServerId, $InstanceId, $RunId, $OutputRoot)
                    $path = Join-Path $OutputRoot "runs/$RunId/$ServerId/host"
                    $null = New-Item -ItemType Directory -Path $path -Force
                    Write-SyntheticHostConfig -Path (Join-Path $path 'host-config.json') -RunId $RunId -ServerId $ServerId -InstanceId $InstanceId
                    [pscustomobject]@{ Status = 'Succeeded' }
                }
                Mock -CommandName Get-SsasHealthWindowsPerfCounterEvidence -ModuleName SSAS.HealthCheck {
                    param($ComputerName, $ServerId, $InstanceId, $RunId, $OutputRoot)
                    $path = Join-Path $OutputRoot "runs/$RunId/$ServerId/perf"
                    $null = New-Item -ItemType Directory -Path $path -Force
                    [ordered]@{
                        SchemaVersion = '1.1.0'
                        RunId = $RunId
                        ServerId = $ServerId
                        InstanceId = $InstanceId
                        CollectionMode = 'Direct'
                        CapturedAtUtc = [DateTime]::UtcNow.ToString('o')
                        Status = 'Succeeded'
                        Counters = @()
                        Samples = @()
                    } | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $path 'performance-counters.json')
                    [pscustomobject]@{ Status = 'Succeeded' }
                }
            }

            AfterEach {
                $script:EstateDmvFailureServer = $null
            }

            It 'collects multiple servers into one package and skips hash-verified completed servers on resume' {
                $estateRoot = Join-Path $TestDrive 'EstateBaseline'
                $inventoryPath = Join-Path $TestDrive 'estate-inventory.csv'
                New-SyntheticEstateInventory -Path $inventoryPath

                $result = Invoke-SsasHealthEstateBaseline `
                    -InventoryPath $inventoryPath `
                    -RunId 'estate-run-001' `
                    -PackageRoot $estateRoot `
                    -RulesPath (Join-Path $PSScriptRoot '../config/rules/baseline.json') `
                    -Confirm:$false

                $result.Status | Should -Be 'Partial'
                $result.ServerCount | Should -Be 2
                $result.SkippedServerCount | Should -Be 0
                $result.Servers.Count | Should -Be 2
                $completeness = Get-Content -LiteralPath (Join-Path $estateRoot 'normalized/1.0.0/completeness.json') -Raw | ConvertFrom-Json
                @($completeness.Servers).Count | Should -Be 2
                $estateComparison = Get-Content -LiteralPath (Join-Path $estateRoot 'reports/estate-comparison.json') -Raw | ConvertFrom-Json
                @($estateComparison.Profiles | Where-Object { $_.CompletenessStatus -ne 'Incomplete' -or $_.TriageStatus -eq 'Healthy' }).Count |
                    Should -Be 0
                Test-Json -LiteralPath $result.ResumeStatePath -SchemaFile (Join-Path $PSScriptRoot '../schemas/raw/estate-run-state.schema.json') |
                    Should -BeTrue
                $manifest = Get-Content -LiteralPath (Join-Path $estateRoot 'manifest.json') -Raw | ConvertFrom-Json
                @($manifest.Artifacts | Where-Object ServerId -eq 'SYN-ESTATE-01').Count | Should -BeGreaterThan 0
                @($manifest.Artifacts | Where-Object ServerId -eq 'SYN-ESTATE-02').Count | Should -BeGreaterThan 0
                (Get-Content -LiteralPath $result.ResumeStatePath -Raw) | Should -Not -Match 'Credential|Password|Secret'

                $resumed = Invoke-SsasHealthEstateBaseline `
                    -InventoryPath $inventoryPath `
                    -RunId 'estate-run-001' `
                    -PackageRoot $estateRoot `
                    -RulesPath (Join-Path $PSScriptRoot '../config/rules/baseline.json') `
                    -Resume `
                    -Confirm:$false

                $resumed.SkippedServerCount | Should -Be 2
                Should -Invoke -CommandName Get-SsasHealthSSASDmvEvidence -ModuleName SSAS.HealthCheck -Times 2

                $artifact = $manifest.Artifacts | Where-Object { $_.ServerId -eq 'SYN-ESTATE-01' -and $_.RelativePath -like '*/host-config.json' } |
                    Select-Object -First 1
                'changed synthetic data' | Set-Content -LiteralPath (Join-Path $estateRoot $artifact.RelativePath)
                {
                    Invoke-SsasHealthEstateBaseline `
                        -InventoryPath $inventoryPath `
                        -RunId 'estate-run-001' `
                        -PackageRoot $estateRoot `
                        -RulesPath (Join-Path $PSScriptRoot '../config/rules/baseline.json') `
                        -Resume `
                        -Confirm:$false
                } | Should -Throw '*Resume artifact changed*'

                $changedInventoryPath = Join-Path $TestDrive 'estate-inventory-changed.csv'
                New-SyntheticEstateInventory -Path $changedInventoryPath
                $changedRows = Import-Csv -LiteralPath $changedInventoryPath
                $changedRows[0].HostName = 'synthetic-changed-host'
                $changedRows | Export-Csv -LiteralPath $changedInventoryPath -Encoding utf8
                {
                    Invoke-SsasHealthEstateBaseline `
                        -InventoryPath $changedInventoryPath `
                        -RunId 'estate-run-001' `
                        -PackageRoot $estateRoot `
                        -RulesPath (Join-Path $PSScriptRoot '../config/rules/baseline.json') `
                        -Resume `
                        -Confirm:$false
                } | Should -Throw '*inventory, or rules differ*'
            }

            It 'continues to later servers and safely retries a failed server from its verified snapshot' {
                $script:EstateDmvFailureServer = 'SYN-ESTATE-02'
                $estateRoot = Join-Path $TestDrive 'EstateRetry'
                $inventoryPath = Join-Path $TestDrive 'estate-retry-inventory.csv'
                New-SyntheticEstateInventory -Path $inventoryPath

                $firstRun = Invoke-SsasHealthEstateBaseline `
                    -InventoryPath $inventoryPath `
                    -RunId 'estate-run-002' `
                    -PackageRoot $estateRoot `
                    -RulesPath (Join-Path $PSScriptRoot '../config/rules/baseline.json') `
                    -Confirm:$false

                $firstRun.Servers[0].Status | Should -Be 'Succeeded'
                $firstRun.Servers[1].Status | Should -Be 'Partial'
                $firstRun.Status | Should -Be 'Partial'
                $script:EstateDmvFailureServer = $null

                $resumed = Invoke-SsasHealthEstateBaseline `
                    -InventoryPath $inventoryPath `
                    -RunId 'estate-run-002' `
                    -PackageRoot $estateRoot `
                    -RulesPath (Join-Path $PSScriptRoot '../config/rules/baseline.json') `
                    -Resume `
                    -Confirm:$false

                $resumed.SkippedServerCount | Should -Be 1
                ($resumed.Servers | Where-Object ServerId -eq 'SYN-ESTATE-02').Status | Should -Be 'Succeeded'
                Should -Invoke -CommandName Get-SsasHealthSSASDmvEvidence -ModuleName SSAS.HealthCheck -Times 3
            }

            It 'validates a 17-server estate, rejects later-server tampering, and resumes only the failed server' {
                $estateRoot = Join-Path $TestDrive 'EstateSeventeen'
                $inventoryPath = Join-Path $TestDrive 'estate-seventeen-inventory.csv'
                $serverIds = @(1..17 | ForEach-Object { 'SYN-SCALE-{0:D2}' -f $_ })
                New-SyntheticEstateInventory -Path $inventoryPath -ServerIds $serverIds
                $rulesPath = Join-Path $PSScriptRoot '../config/rules/baseline.json'
                $script:EstateDmvFailureServer = 'SYN-SCALE-03'

                $first = Invoke-SsasHealthEstateBaseline `
                    -InventoryPath $inventoryPath -RunId 'estate-scale-001' `
                    -PackageRoot $estateRoot -RulesPath $rulesPath -Confirm:$false

                $first.ServerCount | Should -Be 17
                $first.Status | Should -Be 'Partial'
                @($first.Servers | Where-Object Status -eq 'Succeeded').Count | Should -Be 16
                ($first.Servers | Where-Object ServerId -eq 'SYN-SCALE-03').Status | Should -Be 'Partial'
                ($first.Servers | Where-Object ServerId -eq 'SYN-SCALE-17').Status | Should -Be 'Succeeded'
                Should -Invoke -CommandName Get-SsasHealthSSASDmvEvidence -ModuleName SSAS.HealthCheck -Times 17 -Exactly
                $comparison = Get-Content -LiteralPath (Join-Path $estateRoot 'reports/estate-comparison.json') -Raw | ConvertFrom-Json
                @($comparison.Profiles).Count | Should -Be 17
                @($comparison.Profiles | Where-Object { $_.CompletenessStatus -ne 'Incomplete' -or $_.TriageStatus -eq 'Healthy' }).Count |
                    Should -Be 0

                $laterArtifact = Join-Path $estateRoot 'runs/estate-scale-001/SYN-SCALE-17/host/host-config.json'
                $originalBytes = [System.IO.File]::ReadAllBytes($laterArtifact)
                $manifestPath = Join-Path $estateRoot 'manifest.json'
                $manifestHash = (Get-FileHash -LiteralPath $manifestPath -Algorithm SHA256).Hash
                $failedArtifact = Join-Path $estateRoot 'runs/estate-scale-001/SYN-SCALE-03/host/host-config.json'
                $failedHash = (Get-FileHash -LiteralPath $failedArtifact -Algorithm SHA256).Hash
                try {
                    [System.IO.File]::WriteAllText($laterArtifact, '{"Synthetic":"tampered"}')
                    {
                        Invoke-SsasHealthEstateBaseline `
                            -InventoryPath $inventoryPath -RunId 'estate-scale-001' `
                            -PackageRoot $estateRoot -RulesPath $rulesPath -Resume -Confirm:$false
                    } | Should -Throw "*Resume artifact changed for server 'SYN-SCALE-17'*"
                    (Get-FileHash -LiteralPath $manifestPath -Algorithm SHA256).Hash | Should -Be $manifestHash
                    (Get-FileHash -LiteralPath $failedArtifact -Algorithm SHA256).Hash | Should -Be $failedHash
                    Should -Invoke -CommandName Get-SsasHealthSSASDmvEvidence -ModuleName SSAS.HealthCheck -Times 17 -Exactly
                }
                finally {
                    [System.IO.File]::WriteAllBytes($laterArtifact, $originalBytes)
                }

                $script:EstateDmvFailureServer = $null
                $resumed = Invoke-SsasHealthEstateBaseline `
                    -InventoryPath $inventoryPath -RunId 'estate-scale-001' `
                    -PackageRoot $estateRoot -RulesPath $rulesPath -Resume -Confirm:$false
                $resumed.ServerCount | Should -Be 17
                $resumed.SkippedServerCount | Should -Be 16
                @($resumed.Servers | Where-Object Status -ne 'Succeeded').Count | Should -Be 0
                $resumed.Status | Should -Be 'Partial'
                Should -Invoke -CommandName Get-SsasHealthSSASDmvEvidence -ModuleName SSAS.HealthCheck -Times 18 -Exactly
                $null = Import-SsasHealthOfflineEvidence -PackageRoot $estateRoot

                $again = Invoke-SsasHealthEstateBaseline `
                    -InventoryPath $inventoryPath -RunId 'estate-scale-001' `
                    -PackageRoot $estateRoot -RulesPath $rulesPath -Resume -Confirm:$false
                $again.SkippedServerCount | Should -Be 17
                Should -Invoke -CommandName Get-SsasHealthSSASDmvEvidence -ModuleName SSAS.HealthCheck -Times 18 -Exactly
            }

            It 'does not write or collect under WhatIf and rejects inventories without explicit targets' {
                $estateRoot = Join-Path $TestDrive 'EstateWhatIf'
                $inventoryPath = Join-Path $TestDrive 'estate-whatif-inventory.csv'
                New-SyntheticEstateInventory -Path $inventoryPath

                $whatIfResult = Invoke-SsasHealthEstateBaseline `
                    -InventoryPath $inventoryPath `
                    -RunId 'estate-run-003' `
                    -PackageRoot $estateRoot `
                    -RulesPath (Join-Path $PSScriptRoot '../config/rules/baseline.json') `
                    -WhatIf

                $whatIfResult.Status | Should -Be 'NotStarted'
                Test-Path -LiteralPath $estateRoot | Should -BeFalse
                Should -Invoke -CommandName Get-SsasHealthSSASDmvEvidence -ModuleName SSAS.HealthCheck -Times 0

                $invalidInventoryPath = Join-Path $TestDrive 'estate-invalid-inventory.csv'
                "ServerId,InstanceId,Platform`nSYN-ESTATE-03,SYN-ESTATE-03\TABULAR,OnPremises" |
                    Set-Content -LiteralPath $invalidInventoryPath
                {
                    Invoke-SsasHealthEstateBaseline `
                        -InventoryPath $invalidInventoryPath `
                        -RunId 'estate-run-004' `
                        -PackageRoot (Join-Path $TestDrive 'EstateInvalidInventory') `
                        -RulesPath (Join-Path $PSScriptRoot '../config/rules/baseline.json') `
                        -Confirm:$false
                } | Should -Throw "*missing required target column 'HostName'*"
            }

            It 'rejects a concurrent resume lock and allows a later resume after the lock is released' {
                $estateRoot = Join-Path $TestDrive 'EstateLock'
                $inventoryPath = Join-Path $TestDrive 'estate-lock-inventory.csv'
                New-SyntheticEstateInventory -Path $inventoryPath
                $null = Invoke-SsasHealthEstateBaseline `
                    -InventoryPath $inventoryPath `
                    -RunId 'estate-run-005' `
                    -PackageRoot $estateRoot `
                    -RulesPath (Join-Path $PSScriptRoot '../config/rules/baseline.json') `
                    -Confirm:$false
                $lockPath = Join-Path $estateRoot 'logs/estate-run.lock'
                $lockStream = [System.IO.File]::Open($lockPath, [System.IO.FileMode]::OpenOrCreate, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
                try {
                    {
                        Invoke-SsasHealthEstateBaseline `
                            -InventoryPath $inventoryPath `
                            -RunId 'estate-run-005' `
                            -PackageRoot $estateRoot `
                            -RulesPath (Join-Path $PSScriptRoot '../config/rules/baseline.json') `
                            -Resume `
                            -Confirm:$false
                    } | Should -Throw '*Another estate process holds the run lock*'
                }
                finally {
                    $lockStream.Dispose()
                }

                $resumed = Invoke-SsasHealthEstateBaseline `
                    -InventoryPath $inventoryPath `
                    -RunId 'estate-run-005' `
                    -PackageRoot $estateRoot `
                    -RulesPath (Join-Path $PSScriptRoot '../config/rules/baseline.json') `
                    -Resume `
                    -Confirm:$false
                $resumed.SkippedServerCount | Should -Be 2
            }

            It 'collects Azure evidence only for explicitly selected AzureVM rows' {
                $estateRoot = Join-Path $TestDrive 'EstateAzure'
                $inventoryPath = Join-Path $TestDrive 'estate-azure-inventory.csv'
                $resourceId = '/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/synthetic/providers/Microsoft.Compute/virtualMachines/syn-estate-azure-01'
                @(
                    [pscustomobject]@{
                        ServerId = 'SYN-ESTATE-AZURE-01'
                        InstanceId = 'SYN-ESTATE-AZURE-01\TABULAR'
                        Platform = 'azurevm'
                        HostName = 'synthetic-estate-azure-01'
                        SSASInstance = 'synthetic-estate-azure-01\TABULAR'
                        SqlAgentServer = ''
                        AzureResourceId = $resourceId
                    }
                    [pscustomobject]@{
                        ServerId = 'SYN-ESTATE-ONPREM-01'
                        InstanceId = 'SYN-ESTATE-ONPREM-01\TABULAR'
                        Platform = 'OnPremises'
                        HostName = 'synthetic-estate-onprem-01'
                        SSASInstance = 'synthetic-estate-onprem-01\TABULAR'
                        SqlAgentServer = ''
                        AzureResourceId = ''
                    }
                ) | Export-Csv -LiteralPath $inventoryPath -Encoding utf8
                $token = ConvertTo-SecureString 'synthetic-azure-token' -AsPlainText -Force
                $windowEnd = [DateTimeOffset]::UtcNow.AddMinutes(-5)
                $windowStart = $windowEnd.AddHours(-2)
                $script:EstateAzureCalls = [System.Collections.Generic.List[string]]::new()
                $script:EstateAzureObservedToken = $null
                $script:EstateAzureExpectedToken = $token
                Mock -CommandName Get-SsasHealthAzureVMEvidence -ModuleName SSAS.HealthCheck {
                    param($ServerId, $ResourceId, $AccessToken, $ApproveAzureRead, $MetricsStartUtc, $MetricsEndUtc, $CancellationToken)
                    $script:EstateAzureCalls.Add($ServerId)
                    $script:EstateAzureObservedToken = $AccessToken
                    if (-not $ApproveAzureRead -or
                        -not [object]::ReferenceEquals($AccessToken, $script:EstateAzureExpectedToken) -or
                        -not $CancellationToken.CanBeCanceled -or
                        $MetricsStartUtc -ne $script:EstateAzureExpectedWindowStart -or
                        $MetricsEndUtc -ne $script:EstateAzureExpectedWindowEnd) {
                        throw [System.InvalidOperationException]::new('Synthetic estate Azure collector parameter contract mismatch.')
                    }
                    [pscustomobject]@{ Status = 'Partial' }
                }
                $script:EstateAzureExpectedWindowStart = $windowStart
                $script:EstateAzureExpectedWindowEnd = $windowEnd
                $cancellationSource = [System.Threading.CancellationTokenSource]::new()
                try {
                    $result = Invoke-SsasHealthEstateBaseline `
                        -InventoryPath $inventoryPath `
                        -RunId 'estate-azure-001' `
                        -PackageRoot $estateRoot `
                        -RulesPath (Join-Path $PSScriptRoot '../config/rules/baseline.json') `
                        -ApproveAzureEvidence `
                        -AzureAccessToken $token `
                        -AzureMetricsStartUtc $windowStart `
                        -AzureMetricsEndUtc $windowEnd `
                        -CancellationToken $cancellationSource.Token `
                        -Confirm:$false
                }
                finally {
                    $cancellationSource.Dispose()
                }

                $result.Status | Should -Be 'Partial'
                $script:EstateAzureCalls | Should -Be @('SYN-ESTATE-AZURE-01')
                [object]::ReferenceEquals($script:EstateAzureObservedToken, $token) | Should -BeTrue
                $comparison = Get-Content -LiteralPath (Join-Path $estateRoot 'reports/estate-comparison.json') -Raw | ConvertFrom-Json
                $comparison.Profiles[0].Platform | Should -Be 'AzureVM'
                $packageContents = Get-ChildItem -LiteralPath $estateRoot -File -Recurse |
                    Select-String -SimpleMatch 'synthetic-azure-token'
                @($packageContents).Count | Should -Be 0
                Test-Json -LiteralPath $result.ResumeStatePath -SchemaFile (Join-Path $PSScriptRoot '../schemas/raw/estate-run-state.schema.json') |
                    Should -BeTrue
            }

            It 'records an Azure collector failure and retries the partial server on resume' {
                $estateRoot = Join-Path $TestDrive 'EstateAzureRetry'
                $inventoryPath = Join-Path $TestDrive 'estate-azure-retry.csv'
                [pscustomobject]@{
                    ServerId = 'SYN-ESTATE-AZURE-RETRY'
                    InstanceId = 'SYN-ESTATE-AZURE-RETRY\TABULAR'
                    Platform = 'AzureVM'
                    HostName = 'synthetic-estate-azure-retry'
                    SSASInstance = 'synthetic-estate-azure-retry\TABULAR'
                    SqlAgentServer = ''
                    AzureResourceId = '/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/synthetic/providers/Microsoft.Compute/virtualMachines/syn-estate-azure-retry'
                } | Export-Csv -LiteralPath $inventoryPath -Encoding utf8
                $token = ConvertTo-SecureString 'synthetic-azure-token' -AsPlainText -Force
                $script:EstateAzureRetryCount = 0
                Mock -CommandName Get-SsasHealthAzureVMEvidence -ModuleName SSAS.HealthCheck {
                    $script:EstateAzureRetryCount++
                    if ($script:EstateAzureRetryCount -eq 1) {
                        throw [System.InvalidOperationException]::new('Synthetic Azure request failure.')
                    }
                    [pscustomobject]@{ Status = 'Partial' }
                }

                $result = Invoke-SsasHealthEstateBaseline `
                    -InventoryPath $inventoryPath `
                    -RunId 'estate-azure-retry' `
                    -PackageRoot $estateRoot `
                    -RulesPath (Join-Path $PSScriptRoot '../config/rules/baseline.json') `
                    -ApproveAzureEvidence `
                    -AzureAccessToken $token `
                    -Confirm:$false
                $result.Status | Should -Be 'Partial'
                ($result.Servers[0].Collectors | Where-Object Collector -eq 'AzureEvidence').Status | Should -Be 'Failed'

                $resumed = Invoke-SsasHealthEstateBaseline `
                    -InventoryPath $inventoryPath `
                    -RunId 'estate-azure-retry' `
                    -PackageRoot $estateRoot `
                    -RulesPath (Join-Path $PSScriptRoot '../config/rules/baseline.json') `
                    -ApproveAzureEvidence `
                    -AzureAccessToken $token `
                    -Resume `
                    -Confirm:$false
                $resumed.Status | Should -Be 'Partial'
                $script:EstateAzureRetryCount | Should -Be 2
                Should -Invoke -CommandName Get-SsasHealthAzureVMEvidence -ModuleName SSAS.HealthCheck -Times 2
            }

            It 'rejects invalid Azure estate approval, inventory, token, and metric windows before package creation' {
                $rulesPath = Join-Path $PSScriptRoot '../config/rules/baseline.json'
                $onPremInventoryPath = Join-Path $TestDrive 'estate-azure-no-vm.csv'
                New-SyntheticEstateInventory -Path $onPremInventoryPath -ServerIds @('SYN-ESTATE-NO-AZURE')
                $token = ConvertTo-SecureString 'synthetic-azure-token' -AsPlainText -Force

                {
                    Invoke-SsasHealthEstateBaseline `
                        -InventoryPath $onPremInventoryPath `
                        -RunId 'estate-azure-no-vm' `
                        -PackageRoot (Join-Path $TestDrive 'EstateAzureNoVm') `
                        -RulesPath $rulesPath `
                        -ApproveAzureEvidence `
                        -AzureAccessToken $token `
                        -Confirm:$false
                } | Should -Throw '*requires at least one AzureVM inventory row*'

                {
                    Invoke-SsasHealthEstateBaseline `
                        -InventoryPath $onPremInventoryPath `
                        -RunId 'estate-azure-unapproved-token' `
                        -PackageRoot (Join-Path $TestDrive 'EstateAzureUnapprovedToken') `
                        -RulesPath $rulesPath `
                        -AzureAccessToken $token `
                        -Confirm:$false
                } | Should -Throw '*requires explicit -ApproveAzureEvidence*'

                $azureInventoryPath = Join-Path $TestDrive 'estate-azure-invalid-id.csv'
                $validResourceId = '/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/synthetic/providers/Microsoft.Compute/virtualMachines/syn-valid'
                [pscustomobject]@{
                    ServerId = 'SYN-ESTATE-AZURE-VALID'
                    InstanceId = 'SYN-ESTATE-AZURE-VALID\TABULAR'
                    Platform = 'AzureVM'
                    HostName = 'synthetic-estate-azure-valid'
                    SSASInstance = 'synthetic-estate-azure-valid\TABULAR'
                    SqlAgentServer = ''
                    AzureResourceId = $validResourceId
                } | Export-Csv -LiteralPath $azureInventoryPath -Encoding utf8
                {
                    Invoke-SsasHealthEstateBaseline `
                        -InventoryPath $azureInventoryPath `
                        -RunId 'estate-azure-missing-token' `
                        -PackageRoot (Join-Path $TestDrive 'EstateAzureMissingToken') `
                        -RulesPath $rulesPath `
                        -ApproveAzureEvidence `
                        -Confirm:$false
                } | Should -Throw '*requires an in-memory SecureString AzureAccessToken*'

                $missingResourceInventoryPath = Join-Path $TestDrive 'estate-azure-missing-resource.csv'
                [pscustomobject]@{
                    ServerId = 'SYN-ESTATE-AZURE-NO-ID'
                    InstanceId = 'SYN-ESTATE-AZURE-NO-ID\TABULAR'
                    Platform = 'AzureVM'
                    HostName = 'synthetic-estate-azure-no-id'
                    SSASInstance = 'synthetic-estate-azure-no-id\TABULAR'
                    SqlAgentServer = ''
                } | Export-Csv -LiteralPath $missingResourceInventoryPath -Encoding utf8
                {
                    Invoke-SsasHealthEstateBaseline `
                        -InventoryPath $missingResourceInventoryPath `
                        -RunId 'estate-azure-missing-resource' `
                        -PackageRoot (Join-Path $TestDrive 'EstateAzureMissingResource') `
                        -RulesPath $rulesPath `
                        -ApproveAzureEvidence `
                        -AzureAccessToken $token `
                        -Confirm:$false
                } | Should -Throw '*must include an AzureResourceId column*'

                [pscustomobject]@{
                    ServerId = 'SYN-ESTATE-AZURE-BAD'
                    InstanceId = 'SYN-ESTATE-AZURE-BAD\TABULAR'
                    Platform = 'AzureVM'
                    HostName = 'synthetic-estate-azure-bad'
                    SSASInstance = 'synthetic-estate-azure-bad\TABULAR'
                    SqlAgentServer = ''
                    AzureResourceId = '/subscriptions/not-a-guid/resourceGroups/synthetic/providers/Microsoft.Compute/virtualMachines/bad'
                } | Export-Csv -LiteralPath $azureInventoryPath -Encoding utf8
                {
                    Invoke-SsasHealthEstateBaseline `
                        -InventoryPath $azureInventoryPath `
                        -RunId 'estate-azure-invalid-id' `
                        -PackageRoot (Join-Path $TestDrive 'EstateAzureInvalidId') `
                        -RulesPath $rulesPath `
                        -ApproveAzureEvidence `
                        -AzureAccessToken $token `
                        -Confirm:$false
                } | Should -Throw '*must contain a valid Azure VM resource ID*'

                [pscustomobject]@{
                    ServerId = 'SYN-ESTATE-AZURE-WINDOW'
                    InstanceId = 'SYN-ESTATE-AZURE-WINDOW\TABULAR'
                    Platform = 'AzureVM'
                    HostName = 'synthetic-estate-azure-window'
                    SSASInstance = 'synthetic-estate-azure-window\TABULAR'
                    SqlAgentServer = ''
                    AzureResourceId = $validResourceId
                } | Export-Csv -LiteralPath $azureInventoryPath -Encoding utf8
                {
                    Invoke-SsasHealthEstateBaseline `
                        -InventoryPath $azureInventoryPath `
                        -RunId 'estate-azure-invalid-window' `
                        -PackageRoot (Join-Path $TestDrive 'EstateAzureInvalidWindow') `
                        -RulesPath $rulesPath `
                        -ApproveAzureEvidence `
                        -AzureAccessToken $token `
                        -AzureMetricsStartUtc ([DateTimeOffset]::UtcNow) `
                        -AzureMetricsEndUtc ([DateTimeOffset]::UtcNow.AddHours(-1)) `
                        -Confirm:$false
                } | Should -Throw '*Azure metrics window must be ordered*'
                {
                    Invoke-SsasHealthEstateBaseline `
                        -InventoryPath $azureInventoryPath `
                        -RunId 'estate-azure-long-window' `
                        -PackageRoot (Join-Path $TestDrive 'EstateAzureLongWindow') `
                        -RulesPath $rulesPath `
                        -ApproveAzureEvidence `
                        -AzureAccessToken $token `
                        -AzureMetricsStartUtc ([DateTimeOffset]::UtcNow.AddHours(-25)) `
                        -AzureMetricsEndUtc ([DateTimeOffset]::UtcNow) `
                        -Confirm:$false
                } | Should -Throw '*Azure metrics window must be ordered*'
                {
                    Invoke-SsasHealthEstateBaseline `
                        -InventoryPath $azureInventoryPath `
                        -RunId 'estate-azure-future-window' `
                        -PackageRoot (Join-Path $TestDrive 'EstateAzureFutureWindow') `
                        -RulesPath $rulesPath `
                        -ApproveAzureEvidence `
                        -AzureAccessToken $token `
                        -AzureMetricsStartUtc ([DateTimeOffset]::UtcNow.AddMinutes(10)) `
                        -AzureMetricsEndUtc ([DateTimeOffset]::UtcNow.AddMinutes(15)) `
                        -Confirm:$false
                } | Should -Throw '*Azure metrics window must be ordered*'

                Mock -CommandName Get-SsasHealthAzureVMEvidence -ModuleName SSAS.HealthCheck
                $whatIfRoot = Join-Path $TestDrive 'EstateAzureWhatIf'
                $whatIfResult = Invoke-SsasHealthEstateBaseline `
                    -InventoryPath $azureInventoryPath `
                    -RunId 'estate-azure-whatif' `
                    -PackageRoot $whatIfRoot `
                    -RulesPath $rulesPath `
                    -ApproveAzureEvidence `
                    -AzureAccessToken $token `
                    -WhatIf
                $whatIfResult.Status | Should -Be 'NotStarted'
                Test-Path -LiteralPath $whatIfRoot | Should -BeFalse
                Should -Invoke -CommandName Get-SsasHealthAzureVMEvidence -ModuleName SSAS.HealthCheck -Times 0
                @(
                    'EstateAzureNoVm',
                    'EstateAzureUnapprovedToken',
                    'EstateAzureMissingToken',
                    'EstateAzureMissingResource',
                    'EstateAzureInvalidId',
                    'EstateAzureInvalidWindow',
                    'EstateAzureLongWindow',
                    'EstateAzureFutureWindow'
                ) | ForEach-Object {
                    Test-Path -LiteralPath (Join-Path $TestDrive $_) | Should -BeFalse
                }
            }

            It 'checkpoints a cancelled Azure server and resumes before collecting later servers' {
                $estateRoot = Join-Path $TestDrive 'EstateAzureCancellation'
                $inventoryPath = Join-Path $TestDrive 'estate-azure-cancellation.csv'
                $resourceIds = @(
                    '/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/synthetic/providers/Microsoft.Compute/virtualMachines/syn-estate-azure-01',
                    '/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/synthetic/providers/Microsoft.Compute/virtualMachines/syn-estate-azure-02'
                )
                $rows = foreach ($index in 1..2) {
                    [pscustomobject]@{
                        ServerId = "SYN-ESTATE-AZURE-0$index"
                        InstanceId = "SYN-ESTATE-AZURE-0$index\TABULAR"
                        Platform = 'AzureVM'
                        HostName = "synthetic-estate-azure-0$index"
                        SSASInstance = "synthetic-estate-azure-0$index\TABULAR"
                        SqlAgentServer = ''
                        AzureResourceId = $resourceIds[$index - 1]
                    }
                }
                $rows | Export-Csv -LiteralPath $inventoryPath -Encoding utf8
                $token = ConvertTo-SecureString 'synthetic-azure-token' -AsPlainText -Force
                $script:EstateAzureCancellationCalls = [System.Collections.Generic.List[string]]::new()
                $script:EstateAzureCancellationPending = $true
                $script:EstateAzureCancellationRoot = $estateRoot
                $cancellationSource = [System.Threading.CancellationTokenSource]::new()
                $script:EstateAzureCancellationSource = $cancellationSource
                Mock -CommandName Get-SsasHealthAzureVMEvidence -ModuleName SSAS.HealthCheck {
                    param($ServerId, $CancellationToken)
                    $script:EstateAzureCancellationCalls.Add($ServerId)
                    if ($script:EstateAzureCancellationPending) {
                        if (-not $CancellationToken.CanBeCanceled) {
                            throw [System.InvalidOperationException]::new('Estate cancellation token was not propagated.')
                        }
                        $script:EstateAzureCancellationPending = $false
                        $script:EstateAzureCancellationSource.Cancel()
                        throw [System.OperationCanceledException]::new('Synthetic Azure cancellation.')
                    }
                    if (Test-Path -LiteralPath (Join-Path $script:EstateAzureCancellationRoot 'manifest.json')) {
                        throw [System.InvalidOperationException]::new('Estate manifest remained sealed during Azure resume.')
                    }
                    [pscustomobject]@{ Status = 'Partial' }
                }
                try {
                    {
                        Invoke-SsasHealthEstateBaseline `
                            -InventoryPath $inventoryPath `
                            -RunId 'estate-azure-cancel' `
                            -PackageRoot $estateRoot `
                            -RulesPath (Join-Path $PSScriptRoot '../config/rules/baseline.json') `
                            -ApproveAzureEvidence `
                            -AzureAccessToken $token `
                            -CancellationToken $cancellationSource.Token `
                            -Confirm:$false
                    } | Should -Throw '*Synthetic Azure cancellation*'
                }
                finally {
                    $cancellationSource.Dispose()
                }

                $statePath = Join-Path $estateRoot 'logs/estate-state.json'
                Test-Json -LiteralPath $statePath -SchemaFile (Join-Path $PSScriptRoot '../schemas/raw/estate-run-state.schema.json') |
                    Should -BeTrue
                $state = Get-Content -LiteralPath $statePath -Raw | ConvertFrom-Json
                ($state.Servers | Where-Object ServerId -eq 'SYN-ESTATE-AZURE-01').Status | Should -Be 'Partial'
                @(($state.Servers | Where-Object ServerId -eq 'SYN-ESTATE-AZURE-01').Artifacts).Count | Should -BeGreaterThan 0
                ($state.Servers | Where-Object ServerId -eq 'SYN-ESTATE-AZURE-02').Status | Should -Be 'Pending'
                $script:EstateAzureCancellationCalls | Should -Be @('SYN-ESTATE-AZURE-01')

                $resumed = Invoke-SsasHealthEstateBaseline `
                    -InventoryPath $inventoryPath `
                    -RunId 'estate-azure-cancel' `
                    -PackageRoot $estateRoot `
                    -RulesPath (Join-Path $PSScriptRoot '../config/rules/baseline.json') `
                    -ApproveAzureEvidence `
                    -AzureAccessToken $token `
                    -Resume `
                    -Confirm:$false
                $resumed.Status | Should -Be 'Partial'
                $script:EstateAzureCancellationCalls | Should -Be @(
                    'SYN-ESTATE-AZURE-01',
                    'SYN-ESTATE-AZURE-01',
                    'SYN-ESTATE-AZURE-02'
                )

                $resumedAgain = Invoke-SsasHealthEstateBaseline `
                    -InventoryPath $inventoryPath `
                    -RunId 'estate-azure-cancel' `
                    -PackageRoot $estateRoot `
                    -RulesPath (Join-Path $PSScriptRoot '../config/rules/baseline.json') `
                    -ApproveAzureEvidence `
                    -AzureAccessToken $token `
                    -Resume `
                    -Confirm:$false
                $resumedAgain.Status | Should -Be 'Partial'
                $script:EstateAzureCancellationCalls | Should -Be @(
                    'SYN-ESTATE-AZURE-01',
                    'SYN-ESTATE-AZURE-01',
                    'SYN-ESTATE-AZURE-02',
                    'SYN-ESTATE-AZURE-01',
                    'SYN-ESTATE-AZURE-02'
                )
            }
        }

        Describe 'Read-only SQL Agent evidence collector' {
            BeforeAll {
                function global:Invoke-Sqlcmd {
                    [CmdletBinding()]
                    param(
                        [string] $ServerInstance,
                        [string] $Database,
                        [string] $Query,
                        [int] $QueryTimeout,
                        [System.Management.Automation.PSCredential] $Credential
                    )
                }
            }

            It 'collects allowlisted job metadata, schedules, and latest outcomes without serializing excluded fields' {
                Mock -CommandName Invoke-Sqlcmd -ModuleName SSAS.HealthCheck {
                    param($ServerInstance, $Database, $Query, $QueryTimeout, $Credential)
                    if ($Database -ne 'msdb' -or $ServerInstance -ne 'synthetic-engine' -or $QueryTimeout -ne 30) {
                        throw [System.InvalidOperationException]::new('Synthetic invocation contract mismatch.')
                    }
                    if ($Query -notmatch '^\s*SELECT' -or
                        $Query -match '(?i)\b(INSERT|UPDATE|DELETE|EXEC|MERGE|DROP|ALTER|TRUNCATE|command|message|owner_sid|owner_name)\b') {
                        throw [System.InvalidOperationException]::new('Synthetic query safety contract mismatch.')
                    }
                    if ($Query -match 'FROM msdb\.dbo\.sysjobschedules') {
                        return [pscustomobject]@{
                            JobId = '11111111-2222-3333-4444-555555555555'; JobName = 'Synthetic ETL'
                            ScheduleName = 'Synthetic Daily'; Enabled = $true; FrequencyType = 4
                            FrequencyInterval = 1; SubdayFrequencyType = 1; SubdayFrequencyInterval = 0
                            RecurrenceFactor = 0; ActiveStartDate = 20260101; ActiveStartTime = 10000
                            NextRunDate = 20260102; NextRunTime = 10000
                            StepCommand = 'SYNTHETIC-EXCLUDED-COMMAND'
                        }
                    }
                    if ($Query -match 'OUTER APPLY') {
                        return [pscustomobject]@{
                            JobId = '11111111-2222-3333-4444-555555555555'; JobName = 'Synthetic ETL'
                            LastRunStatus = 0; LastRunDate = 20260101; LastRunTime = 10000
                            LastRunDuration = 30; RetriesAttempted = 0; Message = 'SYNTHETIC-EXCLUDED-MESSAGE'
                        }
                    }
                    return [pscustomobject]@{
                        JobId = '11111111-2222-3333-4444-555555555555'; JobName = 'Synthetic ETL'
                        Enabled = $true; CategoryName = 'Synthetic'; CreatedAtLocal = '2026-01-01T00:00:00'
                        ModifiedAtLocal = '2026-01-01T00:00:00'; OwnerName = 'SYNTHETIC-EXCLUDED-OWNER'
                    }
                }
                $credential = [System.Management.Automation.PSCredential]::new(
                    'synthetic-user',
                    (ConvertTo-SecureString 'synthetic-secret' -AsPlainText -Force)
                )
                $outputRoot = Join-Path $TestDrive 'SqlAgentEvidence'

                $result = Get-SsasHealthSqlAgentEvidence `
                    -SqlServerInstance 'synthetic-engine' `
                    -ServerId 'SYN-SQL-01' `
                    -InstanceId 'SYN-SQL-01\TABULAR' `
                    -RunId 'synthetic-sql-001' `
                    -OutputRoot $outputRoot `
                    -Credential $credential `
                    -Confirm:$false

                $result.Status | Should -Be 'Succeeded'
                $result.Queries.Count | Should -Be 3
                $evidencePath = Join-Path $outputRoot 'runs/synthetic-sql-001/SYN-SQL-01/jobs/sql-agent.json'
                $evidenceText = Get-Content -LiteralPath $evidencePath -Raw
                $evidenceText | Should -Not -Match 'SYNTHETIC-EXCLUDED|synthetic-secret|synthetic-user'
                Test-Json -LiteralPath $evidencePath -SchemaFile (Join-Path $PSScriptRoot '../schemas/raw/sql-agent-evidence.schema.json') |
                    Should -BeTrue
                Should -Invoke -CommandName Invoke-Sqlcmd -ModuleName SSAS.HealthCheck -Times 3
            }

            It 'isolates a query failure and marks the collector Partial' {
                Mock -CommandName Invoke-Sqlcmd -ModuleName SSAS.HealthCheck {
                    param($Query)
                    if ($Query -match 'FROM msdb\.dbo\.sysjobschedules') {
                        throw [System.InvalidOperationException]::new('SYNTHETIC-DO-NOT-SERIALIZE')
                    }
                    if ($Query -match 'OUTER APPLY') {
                        return [pscustomobject]@{
                            JobId = '11111111-2222-3333-4444-555555555555'; JobName = 'Synthetic ETL'
                            LastRunStatus = $null; LastRunDate = $null; LastRunTime = $null
                            LastRunDuration = $null; RetriesAttempted = $null
                        }
                    }
                    return [pscustomobject]@{
                        JobId = '11111111-2222-3333-4444-555555555555'; JobName = 'Synthetic ETL'
                        Enabled = $true; CategoryName = $null; CreatedAtLocal = '2026-01-01T00:00:00'
                        ModifiedAtLocal = '2026-01-01T00:00:00'
                    }
                }

                $collectorErrors = @()
                $result = Get-SsasHealthSqlAgentEvidence `
                    -SqlServerInstance 'synthetic-engine' `
                    -ServerId 'SYN-SQL-02' `
                    -InstanceId 'SYN-SQL-02\TABULAR' `
                    -RunId 'synthetic-sql-002' `
                    -OutputRoot (Join-Path $TestDrive 'PartialSqlAgentEvidence') `
                    -Confirm:$false `
                    -ErrorVariable collectorErrors `
                    -ErrorAction Continue

                $result.Status | Should -Be 'Partial'
                ($result.Queries | Where-Object QueryId -eq 'schedules').Status | Should -Be 'Failed'
                $collectorErrors.Count | Should -BeGreaterThan 0
                $evidencePath = Join-Path (Join-Path $TestDrive 'PartialSqlAgentEvidence') 'runs/synthetic-sql-002/SYN-SQL-02/jobs/sql-agent.json'
                (Get-Content -LiteralPath $evidencePath -Raw) | Should -Not -Match 'SYNTHETIC-DO-NOT-SERIALIZE'
                Test-Json -LiteralPath $evidencePath -SchemaFile (Join-Path $PSScriptRoot '../schemas/raw/sql-agent-evidence.schema.json') |
                    Should -BeTrue
            }

            It 'does not query or create files under WhatIf' {
                Mock -CommandName Invoke-Sqlcmd -ModuleName SSAS.HealthCheck
                $outputRoot = Join-Path $TestDrive 'WhatIfSqlAgentEvidence'

                $result = Get-SsasHealthSqlAgentEvidence `
                    -SqlServerInstance 'synthetic-engine' `
                    -ServerId 'SYN-SQL-03' `
                    -InstanceId 'SYN-SQL-03\TABULAR' `
                    -RunId 'synthetic-sql-003' `
                    -OutputRoot $outputRoot `
                    -WhatIf

                $result.Status | Should -Be 'NotCollected'
                Should -Invoke -CommandName Invoke-Sqlcmd -ModuleName SSAS.HealthCheck -Times 0
                Test-Path $outputRoot | Should -BeFalse
            }

            It 'rejects a modified query catalog before invoking SQL' {
                InModuleScope SSAS.HealthCheck {
                    $invalidCatalog = @{
                        QueryLibraryVersion = '1.0.0'
                        Queries = @(
                            @{ QueryId = 'jobs'; Required = $true }
                            @{ QueryId = 'jobs'; Required = $true }
                            @{ QueryId = 'latest-history'; Required = $false }
                        )
                    }
                    {
                        Assert-SsasHealthSqlAgentQueryCatalog -Catalog $invalidCatalog
                    } | Should -Throw '*unsupported, duplicate, or incorrectly configured*'
                }
            }

            AfterAll {
                Remove-Item Function:\global:Invoke-Sqlcmd -ErrorAction SilentlyContinue
            }
        }
    }

    Context 'Windows performance counter collector' {
        It 'records a fixed one-second delta and isolates unavailable counters' {
            Mock -CommandName Get-Counter -ModuleName SSAS.HealthCheck {
                param($Counter, $ComputerName, $SampleInterval, $MaxSamples, $ErrorAction)
                if ($Counter -eq '\Memory\Pages/sec') {
                    throw [System.InvalidOperationException]::new('Synthetic unsupported counter.')
                }
                $now = [DateTime]::UtcNow
                [pscustomobject]@{
                    CounterSamples = @(
                        [pscustomobject]@{ CookedValue = 0.1; Timestamp = $now.AddSeconds(-1); InstanceName = '_Total' },
                        [pscustomobject]@{ CookedValue = 2.5; Timestamp = $now; InstanceName = '_Total' }
                    )
                }
            }
            $outputRoot = Join-Path $TestDrive 'PerfCounterEvidence'

            $result = Get-SsasHealthWindowsPerfCounterEvidence `
                -ComputerName . `
                -ServerId SYN-PERF-01 `
                -InstanceId 'SYN-PERF-01\TABULAR' `
                -RunId perf-001 `
                -OutputRoot $outputRoot `
                -Confirm:$false

            $result.Status | Should -Be 'Partial'
            $result.CounterCount | Should -Be 7
            $result.SampleCount | Should -Be 6
            $evidencePath = Join-Path $outputRoot 'runs/perf-001/SYN-PERF-01/perf/performance-counters.json'
            $evidence = Get-Content -LiteralPath $evidencePath -Raw | ConvertFrom-Json
            $evidence.Status | Should -Be 'Partial'
            ($evidence.Counters | Where-Object CounterId -eq 'memory-pages-per-second').Status | Should -Be 'Failed'
            ($evidence.Samples | Where-Object CounterId -eq 'processor-total').SampleWindowSeconds |
                Should -BeGreaterThan 0
            Test-Json -LiteralPath $evidencePath -SchemaFile (Join-Path $PSScriptRoot '../schemas/raw/windows-perf-evidence.schema.json') |
                Should -BeTrue
            Should -Invoke -CommandName Get-Counter -ModuleName SSAS.HealthCheck -Times 7
        }

        It 'does not query or write under WhatIf' {
            Mock -CommandName Get-Counter -ModuleName SSAS.HealthCheck
            $outputRoot = Join-Path $TestDrive 'PerfCounterWhatIf'

            $result = Get-SsasHealthWindowsPerfCounterEvidence `
                -ComputerName . `
                -ServerId SYN-PERF-02 `
                -InstanceId 'SYN-PERF-02\TABULAR' `
                -RunId perf-002 `
                -OutputRoot $outputRoot `
                -WhatIf

            $result.Status | Should -Be 'NotCollected'
            Should -Invoke -CommandName Get-Counter -ModuleName SSAS.HealthCheck -Times 0
            Test-Path $outputRoot | Should -BeFalse
        }
    }

    Context 'Windows Deep Dive PerfMon collector' {
        BeforeEach {
            $deepDiveRoot = Join-Path $TestDrive "DeepDivePerfMonPackage-$([guid]::NewGuid().ToString('N'))"
            $null = New-Item -ItemType Directory -Path $deepDiveRoot -Force
            [pscustomobject]@{
                ServerId = 'SYN-DD-01'
                InstanceId = 'instance-0001'
                Platform = 'OnPremises'
            } | Export-Csv -LiteralPath (Join-Path $deepDiveRoot 'inventory.csv') -Encoding utf8
            [ordered]@{
                PackageSchemaVersion = '1.0.0'
                PackageVersion = '0.1.0'
                RunId = 'deep-run-001'
                CollectionMode = 'Direct'
                CreatedAtUtc = [DateTime]::UtcNow.ToString('o')
            } | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $deepDiveRoot 'package.json') -Encoding utf8
        }

        It 'captures schema-valid samples and verifies the sealed artifact' {
            Mock -CommandName Wait-SsasHealthDeepDiveInterval -ModuleName SSAS.HealthCheck {}
            Mock -CommandName Get-Counter -ModuleName SSAS.HealthCheck {
                param($Counter, $ComputerName, $ErrorAction)
                [pscustomobject]@{
                    CounterSamples = @(
                        [pscustomobject]@{
                            CookedValue = 2.5
                            Timestamp = [DateTime]::UtcNow
                            InstanceName = '_Total'
                        }
                    )
                }
            }

            $result = Get-SsasHealthWindowsDeepDivePerfMonEvidence `
                -ComputerName . `
                -ServerId SYN-DD-01 `
                -InstanceId 'SYN-DD-01\TABULAR' `
                -RunId deep-run-001 `
                -OutputRoot $deepDiveRoot `
                -ApproveDeepDive `
                -DurationSeconds 2 `
                -SampleIntervalSeconds 1 `
                -Confirm:$false

            $result.Status | Should -Be 'Succeeded'
            $result.SampleRoundCount | Should -Be 3
            $result.SampleCount | Should -Be 21
            $evidence = Get-Content -LiteralPath $result.EvidencePath -Raw | ConvertFrom-Json
            $evidence.CaptureId | Should -Match '^[0-9a-f]{32}$'
            $evidence.Samples.Count | Should -Be 21
            Test-Json -LiteralPath $result.EvidencePath -SchemaFile (Join-Path $PSScriptRoot '../schemas/raw/windows-deep-dive-perfmon.schema.json') |
                Should -BeTrue
            New-SsasHealthEvidenceManifest -PackageRoot $deepDiveRoot -RunId deep-run-001 -CollectionMode Direct -Confirm:$false |
                Out-Null
            (Import-SsasHealthOfflineEvidence -PackageRoot $deepDiveRoot).ArtifactCount | Should -Be 2
        }

        It 'requires explicit approval and performs no sampling without it' {
            Mock -CommandName Get-Counter -ModuleName SSAS.HealthCheck

            {
                Get-SsasHealthWindowsDeepDivePerfMonEvidence `
                    -ComputerName . `
                    -ServerId SYN-DD-01 `
                    -InstanceId 'SYN-DD-01\TABULAR' `
                    -RunId deep-run-001 `
                    -OutputRoot $deepDiveRoot `
                    -Confirm:$false
            } | Should -Throw '*ApproveDeepDive*'

            Should -Invoke -CommandName Get-Counter -ModuleName SSAS.HealthCheck -Times 0
            Test-Path (Join-Path $deepDiveRoot 'runs') | Should -BeFalse
        }

        It 'honors WhatIf without requiring approval or creating output' {
            Mock -CommandName Get-Counter -ModuleName SSAS.HealthCheck

            $result = Get-SsasHealthWindowsDeepDivePerfMonEvidence `
                -ComputerName . `
                -ServerId SYN-DD-01 `
                -InstanceId 'SYN-DD-01\TABULAR' `
                -RunId deep-run-001 `
                -OutputRoot $deepDiveRoot `
                -WhatIf

            $result.Status | Should -Be 'NotCollected'
            Should -Invoke -CommandName Get-Counter -ModuleName SSAS.HealthCheck -Times 0
            Test-Path (Join-Path $deepDiveRoot 'runs') | Should -BeFalse
        }

        It 'rejects unaligned duration and cleans temporary files when cancelled before publish' {
            {
                Get-SsasHealthWindowsDeepDivePerfMonEvidence `
                    -ComputerName . `
                    -ServerId SYN-DD-01 `
                    -InstanceId 'SYN-DD-01\TABULAR' `
                    -RunId deep-run-001 `
                    -OutputRoot $deepDiveRoot `
                    -ApproveDeepDive `
                    -DurationSeconds 3 `
                    -SampleIntervalSeconds 2 `
                    -Confirm:$false
            } | Should -Throw '*evenly divisible*'

            $cancellationSource = [System.Threading.CancellationTokenSource]::new()
            $global:DeepDiveCancellationSource = $cancellationSource
            Mock -CommandName Wait-SsasHealthDeepDiveInterval -ModuleName SSAS.HealthCheck {}
            Mock -CommandName Get-Counter -ModuleName SSAS.HealthCheck {
                param($Counter, $ComputerName, $ErrorAction)
                [pscustomobject]@{
                    CounterSamples = @(
                        [pscustomobject]@{
                            CookedValue = 2.5
                            Timestamp = [DateTime]::UtcNow
                            InstanceName = '_Total'
                        }
                    )
                }
            }
            Mock -CommandName Test-Json -ModuleName SSAS.HealthCheck {
                param($LiteralPath, $SchemaFile, $ErrorAction)
                if ($LiteralPath -like '*.tmp') {
                    $global:DeepDiveCancellationSource.Cancel()
                }
                $true
            }
            try {
                {
                    Get-SsasHealthWindowsDeepDivePerfMonEvidence `
                        -ComputerName . `
                        -ServerId SYN-DD-01 `
                        -InstanceId 'SYN-DD-01\TABULAR' `
                        -RunId deep-run-001 `
                        -OutputRoot $deepDiveRoot `
                        -ApproveDeepDive `
                        -DurationSeconds 2 `
                        -SampleIntervalSeconds 1 `
                        -CancellationToken $cancellationSource.Token `
                        -Confirm:$false
                } | Should -Throw
            }
            finally {
                Remove-Variable -Name DeepDiveCancellationSource -Scope Global -ErrorAction SilentlyContinue
                $cancellationSource.Dispose()
            }
            $outputDirectory = Join-Path $deepDiveRoot 'runs/deep-run-001/SYN-DD-01/perf/deep-dive'
            Test-Path $outputDirectory | Should -BeTrue
            @(Get-ChildItem -LiteralPath $outputDirectory -File).Count | Should -Be 0
            Should -Invoke -CommandName Get-Counter -ModuleName SSAS.HealthCheck -Times 21
        }

        It 'records an isolated counter failure as partial evidence' {
            Mock -CommandName Wait-SsasHealthDeepDiveInterval -ModuleName SSAS.HealthCheck {}
            Mock -CommandName Get-Counter -ModuleName SSAS.HealthCheck {
                param($Counter, $ComputerName, $ErrorAction)
                if ($Counter -eq '\Memory\Pages/sec') {
                    throw [System.InvalidOperationException]::new('Synthetic failure with private detail.')
                }
                [pscustomobject]@{
                    CounterSamples = @(
                        [pscustomobject]@{
                            CookedValue = 2.5
                            Timestamp = [DateTime]::UtcNow
                            InstanceName = '_Total'
                        }
                    )
                }
            }

            $result = Get-SsasHealthWindowsDeepDivePerfMonEvidence `
                -ComputerName . `
                -ServerId SYN-DD-01 `
                -InstanceId 'SYN-DD-01\TABULAR' `
                -RunId deep-run-001 `
                -OutputRoot $deepDiveRoot `
                -ApproveDeepDive `
                -DurationSeconds 2 `
                -SampleIntervalSeconds 1 `
                -Confirm:$false

            $result.Status | Should -Be 'Partial'
            $result.FailureCount | Should -Be 3
            $evidence = Get-Content -LiteralPath $result.EvidencePath -Raw | ConvertFrom-Json
            @($evidence.Failures | Where-Object ErrorCode -match 'InvalidOperationException').Count | Should -Be 3
            $evidence | ConvertTo-Json -Depth 20 | Should -Not -Match 'private detail'
        }

        It 'rejects oversized output before creating a capture artifact' {
            Mock -CommandName Wait-SsasHealthDeepDiveInterval -ModuleName SSAS.HealthCheck {}
            Mock -CommandName Get-Counter -ModuleName SSAS.HealthCheck {
                param($Counter, $ComputerName, $ErrorAction)
                [pscustomobject]@{
                    CounterSamples = @(
                        [pscustomobject]@{
                            CookedValue = 2.5
                            Timestamp = [DateTime]::UtcNow
                            InstanceName = 'x' * 256
                        }
                    )
                }
            }

            {
                Get-SsasHealthWindowsDeepDivePerfMonEvidence `
                    -ComputerName . `
                    -ServerId SYN-DD-01 `
                    -InstanceId 'SYN-DD-01\TABULAR' `
                    -RunId deep-run-001 `
                    -OutputRoot $deepDiveRoot `
                    -ApproveDeepDive `
                    -DurationSeconds 50 `
                    -SampleIntervalSeconds 1 `
                    -MaximumOutputBytes 65536 `
                    -Confirm:$false
            } | Should -Throw '*exceeds MaximumOutputBytes*'

            Test-Path (Join-Path $deepDiveRoot 'runs') | Should -BeFalse
        }
    }

    Context 'Read-only Windows host collector' {
            It 'writes allowlisted host and storage evidence without service accounts or IP addresses' {
                Mock -CommandName Get-CimInstance -ModuleName SSAS.HealthCheck {
                    param($ClassName, $ComputerName, $Filter, $Credential)
                    switch ($ClassName) {
                        'Win32_OperatingSystem' {
                            return [pscustomobject]@{
                                CSName = 'SYN-WIN-01'; Caption = 'Windows Server Synthetic'; Version = '10.0'
                                BuildNumber = '99999'; OSArchitecture = '64-bit'; LastBootUpTime = '2026-01-01T00:00:00Z'
                                TotalVisibleMemorySize = 16777216
                            }
                        }
                        'Win32_ComputerSystem' {
                            return [pscustomobject]@{
                                Name = 'SYN-WIN-01'; Manufacturer = 'Synthetic'; Model = 'Virtual'
                                SystemType = 'x64-based PC'; NumberOfProcessors = 2; NumberOfLogicalProcessors = 8
                                TotalPhysicalMemory = 17179869184; HypervisorPresent = $true; PCSystemType = 1
                                Domain = 'sensitive.example.invalid'
                            }
                        }
                        'Win32_Processor' {
                            return [pscustomobject]@{
                                Name = 'Synthetic CPU'; Manufacturer = 'Synthetic'; Family = 1
                                NumberOfCores = 4; NumberOfLogicalProcessors = 8; MaxClockSpeed = 3000
                                SocketDesignation = 'CPU0'
                            }
                        }
                        'Win32_LogicalDisk' {
                            return [pscustomobject]@{ DeviceID = 'C:'; FileSystem = 'NTFS'; DriveType = 3; Size = 100000; FreeSpace = 50000 }
                        }
                        'Win32_PageFileUsage' {
                            return [pscustomobject]@{ Name = 'C:\pagefile.sys'; AllocatedBaseSize = 4096; CurrentUsage = 100; PeakUsage = 200 }
                        }
                        'Win32_Service' {
                            return [pscustomobject]@{
                                Name = 'MSSQLServerOLAPService'; DisplayName = 'SSAS'; State = 'Running'
                                StartMode = 'Auto'; DelayedAutoStart = $false; StartName = 'DOMAIN\do-not-store'
                            }
                        }
                        'Win32_NetworkAdapter' {
                            return [pscustomobject]@{
                                Name = 'Synthetic NIC'; Manufacturer = 'Synthetic'; NetConnectionID = 'Ethernet'
                                NetEnabled = $true; NetConnectionStatus = 2; Speed = 1000000000; PhysicalAdapter = $true
                                MACAddress = '00:11:22:33:44:55'
                            }
                        }
                        'Win32_TimeZone' {
                            return [pscustomobject]@{ Caption = 'Synthetic time zone'; Bias = 0; StandardName = 'UTC'; DaylightName = 'UTC' }
                        }
                    }
                }

                $windowsPackageRoot = Join-Path $TestDrive 'WindowsEvidence'
                $result = Get-SsasHealthWindowsHostEvidence `
                    -ComputerName '.' `
                    -ServerId 'SYN-WIN-01' `
                    -InstanceId 'SYN-WIN-01\TABULAR' `
                    -RunId 'synthetic-host-001' `
                    -OutputRoot $windowsPackageRoot `
                    -Confirm:$false

                $result.Status | Should -Be 'Succeeded'
                $hostConfigPath = Join-Path $windowsPackageRoot 'runs/synthetic-host-001/SYN-WIN-01/host/host-config.json'
                $storageConfigPath = Join-Path $windowsPackageRoot 'runs/synthetic-host-001/SYN-WIN-01/host/storage-config.json'
                Test-Path $hostConfigPath | Should -BeTrue
                Test-Path $storageConfigPath | Should -BeTrue
                $hostText = Get-Content -LiteralPath $hostConfigPath -Raw
                $hostText | Should -Not -Match 'StartName|do-not-store|sensitive\.example|MACAddress|00:11:22:33:44:55'
                $null = Test-Json -LiteralPath $hostConfigPath -SchemaFile (Join-Path $PSScriptRoot '../schemas/raw/windows-host-config.schema.json')
                $null = Test-Json -LiteralPath $storageConfigPath -SchemaFile (Join-Path $PSScriptRoot '../schemas/raw/windows-storage-config.schema.json')
                Should -Invoke Get-CimInstance -ModuleName SSAS.HealthCheck -Times 8
                "ServerId,InstanceId,Platform`nSYN-WIN-01,instance-0001,OnPremises" |
                    Set-Content -LiteralPath (Join-Path $windowsPackageRoot 'inventory.csv')
                [ordered]@{
                    PackageSchemaVersion = '1.0.0'
                    PackageVersion = '0.1.0'
                    RunId = 'synthetic-host-001'
                    CollectionMode = 'Direct'
                    CreatedAtUtc = [DateTime]::UtcNow.ToString('o')
                } | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $windowsPackageRoot 'package.json')
                $null = New-SsasHealthEvidenceManifest -PackageRoot $windowsPackageRoot -RunId 'synthetic-host-001'
                (Import-SsasHealthOfflineEvidence -PackageRoot $windowsPackageRoot).Status | Should -Be 'Succeeded'
            }

            It 'reports component failures as Partial and surfaces sanitized errors' {
                Mock -CommandName Get-CimInstance -ModuleName SSAS.HealthCheck {
                    param($ClassName, $ComputerName, $Filter, $Credential)
                    if ($ClassName -eq 'Win32_Processor') {
                        throw [System.InvalidOperationException]::new('Synthetic CIM failure.')
                    }
                    if ($ClassName -eq 'Win32_OperatingSystem') {
                        return [pscustomobject]@{ CSName = 'SYN-WIN-02'; Caption = 'Synthetic'; Version = '1'; BuildNumber = '1'; OSArchitecture = '64-bit'; TotalVisibleMemorySize = 1 }
                    }
                    if ($ClassName -eq 'Win32_ComputerSystem') {
                        return [pscustomobject]@{ Name = 'SYN-WIN-02'; Manufacturer = 'Synthetic'; Model = 'Virtual'; SystemType = 'x64'; NumberOfProcessors = 1; NumberOfLogicalProcessors = 1; TotalPhysicalMemory = 1 }
                    }
                    if ($ClassName -eq 'Win32_LogicalDisk') {
                        return [pscustomobject]@{ DeviceID = 'C:'; FileSystem = 'NTFS'; DriveType = 3; Size = 10; FreeSpace = 5 }
                    }
                    return @()
                }

                $collectorErrors = @()
                $result = Get-SsasHealthWindowsHostEvidence `
                    -ComputerName 'synthetic-remote' `
                    -ServerId 'SYN-WIN-02' `
                    -InstanceId 'SYN-WIN-02\TABULAR' `
                    -RunId 'synthetic-host-002' `
                    -OutputRoot (Join-Path $TestDrive 'PartialWindowsEvidence') `
                    -Confirm:$false `
                    -ErrorVariable collectorErrors `
                    -ErrorAction Continue

                $result.Status | Should -Be 'Partial'
                ($result.Components | Where-Object Component -eq 'processors').Status | Should -Be 'Failed'
                $collectorErrors.Count | Should -BeGreaterThan 0
                $hostConfigPath = Join-Path (Join-Path $TestDrive 'PartialWindowsEvidence') 'runs/synthetic-host-002/SYN-WIN-02/host/host-config.json'
                (Get-Content -LiteralPath $hostConfigPath -Raw) | Should -Not -Match 'Synthetic CIM failure'
            }

            It 'does not query CIM or write files under WhatIf' {
                Mock -CommandName Get-CimInstance -ModuleName SSAS.HealthCheck
                $outputRoot = Join-Path $TestDrive 'WhatIfWindowsEvidence'
                $result = Get-SsasHealthWindowsHostEvidence `
                    -ComputerName '.' `
                    -ServerId 'SYN-WIN-03' `
                    -InstanceId 'SYN-WIN-03\TABULAR' `
                    -RunId 'synthetic-host-003' `
                    -OutputRoot $outputRoot `
                    -WhatIf

                $result.Status | Should -Be 'NotCollected'
                Test-Path $outputRoot | Should -BeFalse
                Should -Invoke Get-CimInstance -ModuleName SSAS.HealthCheck -Times 0
            }

            It 'marks empty required classes Failed instead of treating absent host evidence as success' {
                Mock -CommandName Get-CimInstance -ModuleName SSAS.HealthCheck { return @() }
                $result = Get-SsasHealthWindowsHostEvidence `
                    -ComputerName '.' `
                    -ServerId 'SYN-WIN-04' `
                    -InstanceId 'SYN-WIN-04\TABULAR' `
                    -RunId 'synthetic-host-004' `
                    -OutputRoot (Join-Path $TestDrive 'EmptyWindowsEvidence') `
                    -Confirm:$false `
                    -ErrorAction SilentlyContinue

                $result.Status | Should -Be 'Failed'
                @($result.Components | Where-Object { $_.Required -and $_.Status -eq 'Failed' }).Count | Should -Be 4
            }
    }

    AfterAll {
        Remove-Item Function:\global:Invoke-ASCmd -ErrorAction SilentlyContinue
    }

    It 'discovers rowsets, writes raw and normalized outputs, and marks unsupported rowsets NotApplicable' {
        Mock -CommandName Invoke-ASCmd -ModuleName SSAS.HealthCheck {
            param($Server, $Query)
            if ($Query -like '*DISCOVER_SCHEMA_ROWSETS*') {
                return '<root><row><SchemaName>DBSCHEMA_CATALOGS</SchemaName></row><row><SchemaName>DISCOVER_PROPERTIES</SchemaName></row></root>'
            }
            if ($Query -eq 'SELECT CATALOG_NAME FROM $SYSTEM.DBSCHEMA_CATALOGS') {
                return '<root><row><CATALOG_NAME>SyntheticModel</CATALOG_NAME></row></root>'
            }
            if ($Query -eq "SELECT PropertyName, Value FROM `$SYSTEM.DISCOVER_PROPERTIES WHERE PropertyName IN ('ProductVersion', 'ProductLevel', 'Edition', 'ServerMode', 'ServerType')") {
                return '<root><row><PropertyName>ProductVersion</PropertyName><Value>16.0.synthetic</Value></row></root>'
            }
            throw "Unexpected query in test: $Query"
        }

        $result = Get-SsasHealthSSASDmvEvidence `
            -Server 'synthetic-server' `
            -ServerId 'SYN-SSAS-01' `
            -InstanceId 'SYN-SSAS-01\TABULAR' `
            -RunId 'synthetic-dmv-001' `
            -OutputRoot (Join-Path $TestDrive 'DmvPackage') `
            -Confirm:$false

        $result.Status | Should -Be 'Succeeded'
        ($result.Rowsets | Where-Object Rowset -eq 'DBSCHEMA_CATALOGS').RowCount | Should -Be 1
        ($result.Rowsets | Where-Object Rowset -eq 'TMSCHEMA_TABLES').Status | Should -Be 'NotApplicable'
        $dmvEvidencePath = Join-Path $TestDrive 'DmvPackage/runs/synthetic-dmv-001/SYN-SSAS-01/ssas/dmv'
        Test-Path (Join-Path $dmvEvidencePath 'DBSCHEMA_CATALOGS.xml') | Should -BeTrue
        Test-Path (Join-Path $dmvEvidencePath 'DBSCHEMA_CATALOGS.json') | Should -BeTrue
        Test-Path (Join-Path $dmvEvidencePath 'DBSCHEMA_CATALOGS.csv') | Should -BeTrue
        Should -Invoke Invoke-ASCmd -ModuleName SSAS.HealthCheck -Times 3

        $packageRoot = Join-Path $TestDrive 'DmvPackage'
        "ServerId,InstanceId,Platform`nSYN-SSAS-01,instance-0001,OnPremises" |
            Set-Content -LiteralPath (Join-Path $packageRoot 'inventory.csv') -Encoding utf8
        [ordered]@{
            PackageSchemaVersion = '1.0.0'
            PackageVersion = '0.1.0'
            RunId = 'synthetic-dmv-001'
            CollectionMode = 'Direct'
            CreatedAtUtc = [DateTime]::UtcNow.ToString('o')
        } | ConvertTo-Json | Set-Content (Join-Path $packageRoot 'package.json')
        $null = New-SsasHealthEvidenceManifest -PackageRoot $packageRoot -RunId 'synthetic-dmv-001'
        $manifest = Get-Content (Join-Path $packageRoot 'manifest.json') -Raw | ConvertFrom-Json
        $manifestRawArtifact = $manifest.Artifacts | Where-Object RelativePath -like '*/DBSCHEMA_CATALOGS.xml'
        $manifestRawArtifact.EvidenceId | Should -Be ($result.Rowsets | Where-Object Rowset -eq 'DBSCHEMA_CATALOGS').EvidenceId
        $manifestRawArtifact.CollectionMode | Should -Be 'Direct'
        $manifestRawArtifact.RedactionState | Should -Be 'Applied'
        $manifestRawArtifact.SourceCommandId | Should -Be 'DMV-DBSCHEMA_CATALOGS-v1'
        (Import-SsasHealthOfflineEvidence -PackageRoot $packageRoot).Status | Should -Be 'Succeeded'
    }

    It 'preserves raw XML and reports a partial result when a supported DMV query fails' {
        Mock -CommandName Invoke-ASCmd -ModuleName SSAS.HealthCheck {
            param($Server, $Query)
            if ($Query -like '*DISCOVER_SCHEMA_ROWSETS*') {
                return '<root><row><SchemaName>DBSCHEMA_CATALOGS</SchemaName></row><row><SchemaName>DISCOVER_PROPERTIES</SchemaName></row></root>'
            }
            if ($Query -eq 'SELECT CATALOG_NAME FROM $SYSTEM.DBSCHEMA_CATALOGS') {
                return '<root><row><CATALOG_NAME>SyntheticModel</CATALOG_NAME></row></root>'
            }
            throw [System.InvalidOperationException]::new('Synthetic query failure.')
        }

        $collectorErrors = @()
        $result = Get-SsasHealthSSASDmvEvidence `
            -Server 'synthetic-server' `
            -ServerId 'SYN-SSAS-04' `
            -InstanceId 'SYN-SSAS-04\TABULAR' `
            -RunId 'synthetic-dmv-004' `
            -OutputRoot (Join-Path $TestDrive 'PartialDmv') `
            -Confirm:$false `
            -ErrorVariable collectorErrors `
            -ErrorAction Continue

        $result.Status | Should -Be 'Partial'
        ($result.Rowsets | Where-Object Rowset -eq 'DISCOVER_PROPERTIES').Status | Should -Be 'Failed'
        $collectorErrors.Count | Should -BeGreaterThan 0
        $dmvEvidencePath = Join-Path $TestDrive 'PartialDmv/runs/synthetic-dmv-004/SYN-SSAS-04/ssas/dmv'
        Test-Path (Join-Path $dmvEvidencePath 'DBSCHEMA_CATALOGS.xml') | Should -BeTrue
        Test-Path (Join-Path $dmvEvidencePath 'DISCOVER_PROPERTIES.xml') | Should -BeFalse
    }

    It 'rejects malformed response XML without persisting the unvalidated payload' {
        Mock -CommandName Invoke-ASCmd -ModuleName SSAS.HealthCheck {
            param($Server, $Query)
            if ($Query -like '*DISCOVER_SCHEMA_ROWSETS*') {
                return '<root><row><SchemaName>DBSCHEMA_CATALOGS</SchemaName></row></root>'
            }
            return '<root><row><CATALOG_NAME>'
        }

        $result = Get-SsasHealthSSASDmvEvidence `
            -Server 'synthetic-server' `
            -ServerId 'SYN-SSAS-05' `
            -InstanceId 'SYN-SSAS-05\TABULAR' `
            -RunId 'synthetic-dmv-005' `
            -OutputRoot (Join-Path $TestDrive 'MalformedDmv') `
            -Confirm:$false `
            -ErrorAction SilentlyContinue

        $rowset = $result.Rowsets | Where-Object Rowset -eq 'DBSCHEMA_CATALOGS'
        $rowset.Status | Should -Be 'Failed'
        $rowset.RedactionState | Should -Be 'Failed'
        $rowset.Sha256 | Should -BeNullOrEmpty
        $rowset.RawPath | Should -BeNullOrEmpty
    }

    It 'queries TMSCHEMA rowsets separately in each discovered catalog context' {
        Mock -CommandName Invoke-ASCmd -ModuleName SSAS.HealthCheck {
            param($Server, $Query, $Database)
            if ($Query -like '*DISCOVER_SCHEMA_ROWSETS*') {
                return '<root><row><SchemaName>DBSCHEMA_CATALOGS</SchemaName></row><row><SchemaName>DISCOVER_PROPERTIES</SchemaName></row><row><SchemaName>TMSCHEMA_TABLES</SchemaName></row></root>'
            }
            if ($Query -eq 'SELECT CATALOG_NAME FROM $SYSTEM.DBSCHEMA_CATALOGS') {
                return '<root><row><CATALOG_NAME>Model/One</CATALOG_NAME></row><row><CATALOG_NAME>Model Two</CATALOG_NAME></row></root>'
            }
            if ($Query -eq "SELECT PropertyName, Value FROM `$SYSTEM.DISCOVER_PROPERTIES WHERE PropertyName IN ('ProductVersion', 'ProductLevel', 'Edition', 'ServerMode', 'ServerType')") {
                return '<root><row><PropertyName>ProductVersion</PropertyName><Value>16.0.synthetic</Value></row></root>'
            }
            if ($Query -eq 'SELECT ID FROM $SYSTEM.TMSCHEMA_TABLES' -and $Database -eq 'Model/One') {
                return '<root><row><ID>1</ID></row></root>'
            }
            if ($Query -eq 'SELECT ID FROM $SYSTEM.TMSCHEMA_TABLES' -and $Database -eq 'Model Two') {
                return '<root><row><ID>2</ID></row></root>'
            }
            throw "Unexpected query or catalog context: $Query ($Database)"
        }

        $result = Get-SsasHealthSSASDmvEvidence `
            -Server 'synthetic-server' `
            -ServerId 'SYN-SSAS-06' `
            -InstanceId 'SYN-SSAS-06\TABULAR' `
            -RunId 'synthetic-dmv-006' `
            -OutputRoot (Join-Path $TestDrive 'CatalogScopedDmv') `
            -Confirm:$false

        $tableResults = @($result.Rowsets | Where-Object Rowset -eq 'TMSCHEMA_TABLES')
        $tableResults.Count | Should -Be 2
        @($tableResults.CatalogId | Sort-Object -Unique) | Should -Be @('catalog-0001', 'catalog-0002')
        @($tableResults | Where-Object Status -eq 'Succeeded').Count | Should -Be 2
        foreach ($tableResult in $tableResults) {
            $rawPath = Join-Path (Join-Path $TestDrive 'CatalogScopedDmv') "runs/synthetic-dmv-006/SYN-SSAS-06/ssas/dmv/$($tableResult.CatalogId)/TMSCHEMA_TABLES.xml"
            Test-Path $rawPath | Should -BeTrue
        }
        Should -Invoke Invoke-ASCmd -ModuleName SSAS.HealthCheck -Times 5
    }

    It 'projects DMV queries and redacts sensitive values before raw evidence is written' {
        Mock -CommandName Invoke-ASCmd -ModuleName SSAS.HealthCheck {
            param($Server, $Query, $Database)
            if ($Query -like '*DISCOVER_SCHEMA_ROWSETS*') {
                return '<root><row><SchemaName>DBSCHEMA_CATALOGS</SchemaName></row><row><SchemaName>DISCOVER_PROPERTIES</SchemaName></row></root>'
            }
            if ($Query -eq 'SELECT CATALOG_NAME FROM $SYSTEM.DBSCHEMA_CATALOGS') {
                return '<root><row><CATALOG_NAME>SYNTHETIC_CUSTOMER_NAME_CANARY</CATALOG_NAME></row></root>'
            }
            if ($Query -eq "SELECT PropertyName, Value FROM `$SYSTEM.DISCOVER_PROPERTIES WHERE PropertyName IN ('ProductVersion', 'ProductLevel', 'Edition', 'ServerMode', 'ServerType')") {
                return '<root><!--SYNTHETIC_COMMAND_CANARY--><row marker="SYNTHETIC_CUSTOMER_HOST_CANARY"><PropertyName>ProductVersion</PropertyName><Value><![CDATA[Data Source=synthetic;Password=do-not-store]]></Value></row><row><PropertyName>CustomerProperty</PropertyName><Value>secret-value</Value></row></root>'
            }
            throw "Unexpected query in redaction test: $Query"
        }

        $result = Get-SsasHealthSSASDmvEvidence `
            -Server 'synthetic-server' `
            -ServerId 'SYN-SSAS-07' `
            -InstanceId 'SYN-SSAS-07\TABULAR' `
            -RunId 'synthetic-dmv-007' `
            -OutputRoot (Join-Path $TestDrive 'RedactedDmv') `
            -Confirm:$false

        $propertyResult = $result.Rowsets | Where-Object Rowset -eq 'DISCOVER_PROPERTIES'
        $propertyResult.RedactionState | Should -Be 'Applied'
        $propertyResult.ExcludedFieldCount | Should -BeGreaterThan 0
        $propertyResult.RedactedFieldCount | Should -Be 1
        $propertyPath = Join-Path $TestDrive 'RedactedDmv/runs/synthetic-dmv-007/SYN-SSAS-07/ssas/dmv/DISCOVER_PROPERTIES'
        $rawText = Get-Content -LiteralPath ($propertyPath + '.xml') -Raw
        $jsonText = Get-Content -LiteralPath ($propertyPath + '.json') -Raw
        $rawText | Should -Not -Match 'do-not-store|secret-value|SYNTHETIC_COMMAND_CANARY|SYNTHETIC_CUSTOMER_HOST_CANARY'
        $jsonText | Should -Not -Match 'do-not-store|secret-value'
        $rawText | Should -Not -Match 'ConnectionString|secret-value|do-not-store'
        $rawText | Should -Not -Match 'SYNTHETIC_CUSTOMER_NAME_CANARY'
        $query = (Get-Content -LiteralPath (Join-Path $TestDrive 'RedactedDmv/runs/synthetic-dmv-007/SYN-SSAS-07/ssas/dmv/collector-status.json') -Raw |
            ConvertFrom-Json).Rowsets | Where-Object Rowset -eq 'DISCOVER_PROPERTIES'
        $query.Status | Should -Be 'Succeeded'
        $query.RedactionState | Should -Be 'Applied'
    }

    It 'does not connect or create output under WhatIf' {
        Mock -CommandName Invoke-ASCmd -ModuleName SSAS.HealthCheck
        $outputRoot = Join-Path $TestDrive 'WhatIfPackage'
        $result = Get-SsasHealthSSASDmvEvidence `
            -Server 'synthetic-server' `
            -ServerId 'SYN-SSAS-02' `
            -InstanceId 'SYN-SSAS-02\TABULAR' `
            -RunId 'synthetic-dmv-002' `
            -OutputRoot $outputRoot `
            -WhatIf

        $result.Status | Should -Be 'NotCollected'
        Test-Path $outputRoot | Should -BeFalse
        Should -Invoke Invoke-ASCmd -ModuleName SSAS.HealthCheck -Times 0
    }

    It 'rejects an unsupported rowset before it can form a query' {
        InModuleScope SSAS.HealthCheck {
            $invalidCatalog = @{
                QueryLibraryVersion = '1.0.0'
                DiscoveryQuery = 'DISCOVER_SCHEMA_ROWSETS'
                Rowsets = @(
                    @{ Rowset = 'UNSAFE_ROWSET; DROP'; Required = $true }
                )
            }
            {
                Assert-SsasHealthDmvQueryCatalog -Catalog $invalidCatalog
            } | Should -Throw '*unsupported or duplicate rowset*'
        }
    }
}

Describe 'Read-only Azure VM evidence collector' {
    BeforeAll {
        $script:AzureTestResourceId = '/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/synthetic/providers/Microsoft.Compute/virtualMachines/syn-azure-01'

        function New-SyntheticAzureDirectPackage {
            param(
                [Parameter(Mandatory)]
                [string] $Path,
                [Parameter(Mandatory)]
                [string] $RunId,
                [string] $ResourceId = $script:AzureTestResourceId
            )

            $null = New-Item -ItemType Directory -Path $Path -Force
            [pscustomobject]@{
                ServerId = 'SYN-AZURE-01'
                InstanceId = 'instance-0001'
                Platform = 'AzureVM'
            } | Export-Csv -LiteralPath (Join-Path $Path 'inventory.csv') -Encoding utf8
            [ordered]@{
                PackageSchemaVersion = '1.0.0'
                PackageVersion = '0.1.0'
                RunId = $RunId
                CollectionMode = 'Direct'
                CreatedAtUtc = [DateTime]::UtcNow.ToString('o')
            } | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $Path 'package.json')
        }
    }

    It 'requires explicit approval and WhatIf performs no ARM requests or writes' {
        $outputRoot = Join-Path $TestDrive 'AzureApprovalGate'
        New-SyntheticAzureDirectPackage -Path $outputRoot -RunId 'azure-approval-001'
        $token = ConvertTo-SecureString 'synthetic-token' -AsPlainText -Force
        Mock -CommandName Invoke-RestMethod -ModuleName SSAS.HealthCheck

        {
            Get-SsasHealthAzureVMEvidence `
                -ServerId 'SYN-AZURE-01' `
                -InstanceId 'instance-0001' `
                -RunId 'azure-approval-001' `
                -ResourceId $script:AzureTestResourceId `
                -OutputRoot $outputRoot `
                -AccessToken $token `
                -Confirm:$false
        } | Should -Throw '*Pass -ApproveAzureRead*'

        $whatIfResult = Get-SsasHealthAzureVMEvidence `
            -ServerId 'SYN-AZURE-01' `
            -InstanceId 'instance-0001' `
            -RunId 'azure-approval-001' `
            -ResourceId $script:AzureTestResourceId `
            -OutputRoot $outputRoot `
            -AccessToken $token `
            -ApproveAzureRead `
            -WhatIf

        $whatIfResult.Status | Should -Be 'NotCollected'
        Test-Path (Join-Path $outputRoot 'runs/azure-approval-001/SYN-AZURE-01/azure') | Should -BeFalse
        Should -Invoke -CommandName Invoke-RestMethod -ModuleName SSAS.HealthCheck -Times 0
    }

    It 'rejects malformed resource IDs and mismatched instance aliases before making requests' {
        $outputRoot = Join-Path $TestDrive 'AzureResourceValidation'
        New-SyntheticAzureDirectPackage -Path $outputRoot -RunId 'azure-resource-001'
        $token = ConvertTo-SecureString 'synthetic-token' -AsPlainText -Force
        Mock -CommandName Invoke-RestMethod -ModuleName SSAS.HealthCheck

        {
            Get-SsasHealthAzureVMEvidence `
                -ServerId 'SYN-AZURE-01' `
                -InstanceId 'instance-0001' `
                -RunId 'azure-resource-001' `
                -ResourceId '/subscriptions/not-a-guid/resourceGroups/synthetic/providers/Microsoft.Compute/virtualMachines/syn-azure-01' `
                -OutputRoot $outputRoot `
                -AccessToken $token `
                -ApproveAzureRead `
                -Confirm:$false
        } | Should -Throw '*valid Azure Compute virtual machine resource ID*'

        {
            Get-SsasHealthAzureVMEvidence `
                -ServerId 'SYN-AZURE-01' `
                -InstanceId 'instance-0002' `
                -RunId 'azure-resource-001' `
                -ResourceId $script:AzureTestResourceId `
                -OutputRoot $outputRoot `
                -AccessToken $token `
                -ApproveAzureRead `
                -Confirm:$false
        } | Should -Throw '*must match one inventory row*'

        Should -Invoke -CommandName Invoke-RestMethod -ModuleName SSAS.HealthCheck -Times 0
    }

    It 'rejects unordered and overlong metric windows before making requests' {
        $outputRoot = Join-Path $TestDrive 'AzureMetricWindowValidation'
        New-SyntheticAzureDirectPackage -Path $outputRoot -RunId 'azure-window-001'
        $token = ConvertTo-SecureString 'synthetic-token' -AsPlainText -Force
        $now = [DateTimeOffset]::UtcNow
        Mock -CommandName Invoke-RestMethod -ModuleName SSAS.HealthCheck

        {
            Get-SsasHealthAzureVMEvidence `
                -ServerId 'SYN-AZURE-01' `
                -InstanceId 'SYN-AZURE-01\TABULAR' `
                -RunId 'azure-window-001' `
                -ResourceId $script:AzureTestResourceId `
                -OutputRoot $outputRoot `
                -AccessToken $token `
                -ApproveAzureRead `
                -MetricsStartUtc $now.AddHours(-25) `
                -MetricsEndUtc $now `
                -Confirm:$false
        } | Should -Throw '*no longer than 24 hours*'

        {
            Get-SsasHealthAzureVMEvidence `
                -ServerId 'SYN-AZURE-01' `
                -InstanceId 'SYN-AZURE-01\TABULAR' `
                -RunId 'azure-window-001' `
                -ResourceId $script:AzureTestResourceId `
                -OutputRoot $outputRoot `
                -AccessToken $token `
                -ApproveAzureRead `
                -MetricsStartUtc $now `
                -MetricsEndUtc $now.AddMinutes(-1) `
                -Confirm:$false
        } | Should -Throw '*no longer than 24 hours*'

        Should -Invoke -CommandName Invoke-RestMethod -ModuleName SSAS.HealthCheck -Times 0
    }

    It 'normalizes fixed VM and metric responses without persisting the bearer token' {
        $outputRoot = Join-Path $TestDrive 'AzureEvidenceSuccess'
        New-SyntheticAzureDirectPackage -Path $outputRoot -RunId 'azure-success-001'
        $token = ConvertTo-SecureString 'synthetic-token' -AsPlainText -Force
        $script:AzureMockTimestamp = [DateTimeOffset]::UtcNow.ToString('o')
        Mock -CommandName Invoke-RestMethod -ModuleName SSAS.HealthCheck {
            param($Method, $Uri, $Headers, $TimeoutSec)
            if ($Method -ne 'Get' -or $Headers.Authorization -ne 'Bearer synthetic-token') {
                throw [System.InvalidOperationException]::new('Synthetic request contract mismatch.')
            }
            if ($Uri -match '/providers/Microsoft\.Insights/metrics\?') {
                $encodedName = [regex]::Match($Uri, '[?&]metricnames=([^&]+)').Groups[1].Value
                $metricName = [uri]::UnescapeDataString($encodedName)
                return [pscustomobject]@{
                    value = @(
                        [pscustomobject]@{
                            name = [pscustomobject]@{ value = $metricName }
                            unit = 'Bytes'
                            timeseries = @(
                                [pscustomobject]@{
                                    data = @(
                                        [pscustomobject]@{
                                            timeStamp = $script:AzureMockTimestamp
                                            average = 2.5
                                            total = 100
                                        }
                                    )
                                }
                            )
                        }
                    )
                }
            }
            [pscustomobject]@{
                id = $script:AzureTestResourceId
                location = 'synthetic-region'
                properties = @{
                    hardwareProfile = @{ vmSize = 'Standard_D4s_v5' }
                    storageProfile = @{ osDisk = @{ osType = 'Windows' } }
                    provisioningState = 'Succeeded'
                    instanceView = @{ statuses = @([pscustomobject]@{ code = 'PowerState/running' }) }
                }
            }
        }

        $result = Get-SsasHealthAzureVMEvidence `
            -ServerId 'SYN-AZURE-01' `
            -InstanceId 'SYN-AZURE-01\TABULAR' `
            -RunId 'azure-success-001' `
            -ResourceId $script:AzureTestResourceId `
            -OutputRoot $outputRoot `
            -AccessToken $token `
            -ApproveAzureRead `
            -Confirm:$false

        $result.Status | Should -Be 'Succeeded'
        $result.MetricCount | Should -Be 7
        $result.FailureCount | Should -Be 0
        $vmPath = Join-Path $outputRoot 'runs/azure-success-001/SYN-AZURE-01/azure/vm-inventory.json'
        $metricsPath = Join-Path $outputRoot 'runs/azure-success-001/SYN-AZURE-01/azure/monitor-metrics.json'
        Test-Json -LiteralPath $vmPath -SchemaFile (Join-Path $PSScriptRoot '../schemas/raw/azure-vm-evidence.schema.json') |
            Should -BeTrue
        Test-Json -LiteralPath $metricsPath -SchemaFile (Join-Path $PSScriptRoot '../schemas/raw/azure-monitor-metrics.schema.json') |
            Should -BeTrue
        (Get-Content -LiteralPath $metricsPath -Raw) | Should -Not -Match 'synthetic-token|SYNTHETIC-EXCLUDED'
        $metrics = Get-Content -LiteralPath $metricsPath -Raw | ConvertFrom-Json
        $metrics.Metrics.Count | Should -Be 7
        $metrics.Metrics[0].Samples[0].Value | Should -Be 2.5
        Test-Path $vmPath | Should -BeTrue
        Test-Path $metricsPath | Should -BeTrue
        Should -Invoke -CommandName Invoke-RestMethod -ModuleName SSAS.HealthCheck -Times 8
    }

    It 'isolates metric HTTP failures and keeps Azure completeness incomplete' {
        $outputRoot = Join-Path $TestDrive 'AzureEvidencePartial'
        New-SyntheticAzureDirectPackage -Path $outputRoot -RunId 'azure-partial-001'
        $token = ConvertTo-SecureString 'synthetic-token' -AsPlainText -Force
        $script:AzureMockTimestamp = [DateTimeOffset]::UtcNow.ToString('o')
        Mock -CommandName Invoke-RestMethod -ModuleName SSAS.HealthCheck {
            param($Method, $Uri)
            if ($Uri -match 'metricnames=Network In Total') {
                throw [System.InvalidOperationException]::new('SYNTHETIC-SECRET-DO-NOT-PERSIST')
            }
            if ($Uri -match '/providers/Microsoft\.Insights/metrics\?') {
                $encodedName = [regex]::Match($Uri, '[?&]metricnames=([^&]+)').Groups[1].Value
                $metricName = [uri]::UnescapeDataString($encodedName)
                return [pscustomobject]@{
                    value = @([pscustomobject]@{
                        name = [pscustomobject]@{ value = $metricName }
                        unit = 'Bytes'
                        timeseries = @([pscustomobject]@{
                            data = @([pscustomobject]@{
                                timeStamp = $script:AzureMockTimestamp
                                average = 2.5
                                total = 100
                            })
                        })
                    })
                }
            }
            [pscustomobject]@{
                id = $script:AzureTestResourceId
                location = 'synthetic-region'
                properties = @{
                    hardwareProfile = @{ vmSize = 'Standard_D4s_v5' }
                    storageProfile = @{ osDisk = @{ osType = 'Windows' } }
                    provisioningState = 'Succeeded'
                    instanceView = @{ statuses = @([pscustomobject]@{ code = 'PowerState/running' }) }
                }
            }
        }

        $result = Get-SsasHealthAzureVMEvidence `
            -ServerId 'SYN-AZURE-01' `
            -InstanceId 'SYN-AZURE-01\TABULAR' `
            -RunId 'azure-partial-001' `
            -ResourceId $script:AzureTestResourceId `
            -OutputRoot $outputRoot `
            -AccessToken $token `
            -ApproveAzureRead `
            -Confirm:$false

        $result.Status | Should -Be 'Partial'
        $metricsPath = Join-Path $outputRoot 'runs/azure-partial-001/SYN-AZURE-01/azure/monitor-metrics.json'
        $metricsText = Get-Content -LiteralPath $metricsPath -Raw
        $metricsText | Should -Not -Match 'SYNTHETIC-SECRET-DO-NOT-PERSIST'
        $metrics = $metricsText | ConvertFrom-Json
        $metrics.Status | Should -Be 'Partial'
        ($metrics.Metrics | Where-Object MetricName -eq 'Network In Total').Status | Should -Be 'Failed'
        $metrics.Failures[0].ErrorCode | Should -Be 'System.InvalidOperationException'

        New-SsasHealthEvidenceManifest -PackageRoot $outputRoot -RunId 'azure-partial-001' -CollectionMode Direct -Confirm:$false |
            Out-Null
        $imported = Import-SsasHealthOfflineEvidence -PackageRoot $outputRoot
        $imported.ExecutedContent | Should -BeFalse
        $completeness = Test-SsasHealthEvidenceCompleteness -PackageRoot $outputRoot
        $azureServer = $completeness.Servers | Where-Object ServerId -eq 'SYN-AZURE-01'
        $azureServer.Status | Should -Be 'Incomplete'
        $azureServer.MissingKinds | Should -Contain 'azure'
    }

    It 'does not publish files when cancellation is observed before the first request' {
        $outputRoot = Join-Path $TestDrive 'AzureEvidenceCancelled'
        New-SyntheticAzureDirectPackage -Path $outputRoot -RunId 'azure-cancelled-001'
        $token = ConvertTo-SecureString 'synthetic-token' -AsPlainText -Force
        $cancellation = [System.Threading.CancellationTokenSource]::new()
        $cancellation.Cancel()
        Mock -CommandName Invoke-RestMethod -ModuleName SSAS.HealthCheck

        {
            Get-SsasHealthAzureVMEvidence `
                -ServerId 'SYN-AZURE-01' `
                -InstanceId 'SYN-AZURE-01\TABULAR' `
                -RunId 'azure-cancelled-001' `
                -ResourceId $script:AzureTestResourceId `
                -OutputRoot $outputRoot `
                -AccessToken $token `
                -ApproveAzureRead `
                -CancellationToken $cancellation.Token `
                -Confirm:$false
        } | Should -Throw

        Test-Path (Join-Path $outputRoot 'runs/azure-cancelled-001/SYN-AZURE-01/azure') | Should -BeFalse
        Should -Invoke -CommandName Invoke-RestMethod -ModuleName SSAS.HealthCheck -Times 0
        $cancellation.Dispose()
    }

    It 'rejects Azure evidence with mismatched inventory provenance or paired capture IDs' {
        $resourceMismatchRoot = Join-Path $TestDrive 'AzureResourceProvenanceMismatch'
        & (Join-Path $PSScriptRoot '../tools/New-SyntheticEvidence.ps1') -OutputRoot $resourceMismatchRoot
        $vmPath = Join-Path $resourceMismatchRoot 'runs/synthetic-pilot-001/SYN-AZURE-01/azure/vm-inventory.json'
        $vmEvidence = Get-Content -LiteralPath $vmPath -Raw | ConvertFrom-Json
        $vmEvidence.InstanceId = 'instance-0003'
        $vmEvidence | ConvertTo-Json | Set-Content -LiteralPath $vmPath
        {
            New-SsasHealthEvidenceManifest -PackageRoot $resourceMismatchRoot -RunId 'synthetic-pilot-001' -CollectionMode OfflineExport -Confirm:$false
        } | Should -Throw '*Source status identity does not match the inventory*'

        $captureMismatchRoot = Join-Path $TestDrive 'AzureCaptureProvenanceMismatch'
        & (Join-Path $PSScriptRoot '../tools/New-SyntheticEvidence.ps1') -OutputRoot $captureMismatchRoot
        $metricsPath = Join-Path $captureMismatchRoot 'runs/synthetic-pilot-001/SYN-AZURE-01/azure/monitor-metrics.json'
        $metricsEvidence = Get-Content -LiteralPath $metricsPath -Raw | ConvertFrom-Json
        $metricsEvidence.CaptureId = 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb'
        $metricsEvidence | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $metricsPath
        New-SsasHealthEvidenceManifest -PackageRoot $captureMismatchRoot -RunId 'synthetic-pilot-001' -CollectionMode OfflineExport -Confirm:$false |
            Out-Null
        {
            Import-SsasHealthOfflineEvidence -PackageRoot $captureMismatchRoot
        } | Should -Throw '*do not share a capture ID*'

        $statusMismatchRoot = Join-Path $TestDrive 'AzureMetricStatusMismatch'
        & (Join-Path $PSScriptRoot '../tools/New-SyntheticEvidence.ps1') -OutputRoot $statusMismatchRoot
        $metricsPath = Join-Path $statusMismatchRoot 'runs/synthetic-pilot-001/SYN-AZURE-01/azure/monitor-metrics.json'
        $metricsEvidence = Get-Content -LiteralPath $metricsPath -Raw | ConvertFrom-Json
        $metricsEvidence.Status = 'Succeeded'
        $metricsEvidence.Metrics[0].Status = 'NotAvailable'
        $metricsEvidence.Metrics[0].Samples = @()
        $metricsEvidence | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $metricsPath
        New-SsasHealthEvidenceManifest -PackageRoot $statusMismatchRoot -RunId 'synthetic-pilot-001' -CollectionMode OfflineExport -Confirm:$false |
            Out-Null
        {
            Import-SsasHealthOfflineEvidence -PackageRoot $statusMismatchRoot
        } | Should -Throw '*does not match per-metric statuses*'
    }
}

Describe 'Azure direct collector orchestration' {
    It 'records an explicitly approved Azure collector in Direct status' {
        $outputRoot = Join-Path $TestDrive 'AzureDirectOrchestration'
        $null = New-Item -ItemType Directory -Path $outputRoot -Force
        $token = ConvertTo-SecureString 'synthetic-token' -AsPlainText -Force
        $resourceId = '/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/synthetic/providers/Microsoft.Compute/virtualMachines/syn-azure-01'

        InModuleScope SSAS.HealthCheck -Parameters @{
            TestOutputRoot = $outputRoot
            TestToken = $token
            TestResourceId = $resourceId
            TestStatusSchemaPath = (Join-Path $PSScriptRoot '../schemas/raw/direct-run-status.schema.json')
        } {
            Mock -CommandName Get-SsasHealthSSASDmvEvidence -ModuleName SSAS.HealthCheck {
                [pscustomobject]@{ Status = 'Succeeded' }
            }
            Mock -CommandName Get-SsasHealthWindowsHostEvidence -ModuleName SSAS.HealthCheck {
                [pscustomobject]@{ Status = 'Succeeded' }
            }
            Mock -CommandName Get-SsasHealthWindowsPerfCounterEvidence -ModuleName SSAS.HealthCheck {
                [pscustomobject]@{ Status = 'Succeeded' }
            }
            Mock -CommandName Get-SsasHealthAzureVMEvidence -ModuleName SSAS.HealthCheck {
                param($ResourceId, $AccessToken, $ApproveAzureRead)
                if ($ResourceId -cne $TestResourceId -or $AccessToken.Length -ne $TestToken.Length -or -not $ApproveAzureRead) {
                    throw [System.InvalidOperationException]::new('Synthetic Azure orchestration contract mismatch.')
                }
                [pscustomobject]@{ Status = 'Succeeded' }
            }

            $result = Invoke-SsasHealthDirectCollectorSet `
                -Server 'synthetic-ssas' `
                -ComputerName 'synthetic-host' `
                -ServerId 'SYN-AZURE-01' `
                -InstanceId 'SYN-AZURE-01\TABULAR' `
                -Platform AzureVM `
                -RunId 'azure-direct-001' `
                -OutputRoot $TestOutputRoot `
                -ApproveAzureEvidence `
                -AzureResourceId $TestResourceId `
                -AzureAccessToken $TestToken

            $result.Status | Should -Be 'Succeeded'
            ($result.Collectors | Where-Object Collector -eq 'AzureEvidence').Status | Should -Be 'Succeeded'
            Test-Json -LiteralPath (Join-Path $TestOutputRoot 'runs/azure-direct-001/SYN-AZURE-01/collection-status.json') `
                -SchemaFile $TestStatusSchemaPath |
                Should -BeTrue
            Should -Invoke -CommandName Get-SsasHealthAzureVMEvidence -ModuleName SSAS.HealthCheck -Times 1
        }
    }

    Describe 'Metadata-only XEvents collectors' {
        BeforeAll {
            function global:Invoke-ASCmd {
                [CmdletBinding()]
                param(
                    [string] $Server,
                    [string] $Query,
                    [int] $QueryTimeout,
                    [string] $Database,
                    [System.Management.Automation.PSCredential] $Credential
                )
            }
            function global:Invoke-Sqlcmd {
                [CmdletBinding()]
                param(
                    [string] $ServerInstance,
                    [string] $Database,
                    [string] $Query,
                    [int] $QueryTimeout,
                    [System.Management.Automation.PSCredential] $Credential
                )
            }
        }

        BeforeEach {
            function New-XEventTestPackage {
                param(
                    [Parameter(Mandatory)]
                    [string] $Name,
                    [Parameter(Mandatory)]
                    [string] $RunId
                )

                $root = Join-Path $TestDrive $Name
                $null = New-Item -ItemType Directory -Path $root -Force
                [ordered]@{
                    PackageSchemaVersion = '1.0.0'
                    PackageVersion = '0.1.0'
                    RunId = $RunId
                    CollectionMode = 'Direct'
                    CreatedAtUtc = [DateTime]::UtcNow.ToString('o')
                } | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $root 'package.json')
                [pscustomobject]@{
                    ServerId = 'SYN-XE-01'
                    InstanceId = 'instance-0001'
                    Platform = 'OnPremises'
                } | Export-Csv -LiteralPath (Join-Path $root 'inventory.csv')
                $root
            }
        }

        It 'rejects malformed SQL ring-buffer attributes explicitly' {
            InModuleScope SSAS.HealthCheck {
                {
                    ConvertFrom-SsasHealthSqlXEventTarget -TargetData '<UnexpectedRoot />'
                } | Should -Throw '*not a ring-buffer target*'

                {
                    ConvertFrom-SsasHealthSqlXEventTarget -TargetData '<RingBufferTarget truncated="unknown" />'
                } | Should -Throw '*truncated indicator is invalid*'

                {
                    ConvertFrom-SsasHealthSqlXEventTarget -TargetData '<RingBufferTarget><event timestamp="2026-03-16T12:00:00Z" /></RingBufferTarget>'
                } | Should -Throw '*missing its name or timestamp attribute*'

                {
                    ConvertFrom-SsasHealthSqlXEventTarget -TargetData @'
<RingBufferTarget>
  <event name="wait_info" timestamp="2026-03-16T12:00:00Z">
    <data><value>52</value><text>SOS_SCHEDULER_YIELD</text></data>
  </event>
</RingBufferTarget>
'@
                } | Should -Throw '*data field is missing its name attribute*'
            }
        }

        It 'captures only the SSAS event name and timestamp from its owned trace' {
            $script:SSASXEventSessionName = $null
            Mock -CommandName Wait-SsasHealthXEventCaptureDuration -ModuleName SSAS.HealthCheck {}
            Mock -CommandName Invoke-ASCmd -ModuleName SSAS.HealthCheck {
                param($Server, $Query, $QueryTimeout)
                $idMatch = [regex]::Match($Query, '<ID>(SsasHealth_XE_[A-F0-9]{32})</ID>')
                if ($idMatch.Success) {
                    $script:SSASXEventSessionName = $idMatch.Groups[1].Value
                    $Query | Should -Match 'ring_buffer'
                    $Query | Should -Match 'AuditServerStartsAndStops'
                    $Query | Should -Not -Match '<action'
                    return
                }
                if ($Query -match 'DISCOVER_RING_BUFFERS') {
                    $Query | Should -Be "SELECT SESSION_NAME, EVENT_NAME, EVENT_CREATION_TIME FROM `$SYSTEM.DISCOVER_RING_BUFFERS WHERE SESSION_NAME = '$script:SSASXEventSessionName'"
                    return @"
    <root>
      <row>
        <SESSION_NAME>$script:SSASXEventSessionName</SESSION_NAME>
        <EVENT_NAME>AuditServerStartsAndStops</EVENT_NAME>
        <EVENT_CREATION_TIME>2026-03-16T12:00:00Z</EVENT_CREATION_TIME>
        <TextData>SYNTHETIC-PRIVATE-QUERY-TEXT</TextData>
        <NTUserName>SYNTHETIC-PRIVATE-USER</NTUserName>
        <ObjectName>SYNTHETIC-PRIVATE-OBJECT</ObjectName>
      </row>
    </root>
"@
                }
                if ($Query -match '<Delete>') {
                    return
                }
                throw [System.InvalidOperationException]::new('Unexpected synthetic XMLA request.')
            }
            $root = New-XEventTestPackage -Name 'SSASXEventEvidence' -RunId 'ssas-xe-001'

            $result = Get-SsasHealthSSASXEventEvidence `
                -Server 'synthetic-ssas' `
                -ServerId 'SYN-XE-01' `
                -InstanceId 'SYN-XE-01\TABULAR' `
                -RunId 'ssas-xe-001' `
                -OutputRoot $root `
                -ApproveXEventCapture `
                -DurationSeconds 1 `
                -Confirm:$false

            $result.Status | Should -Be 'Succeeded'
            $result.EventCount | Should -Be 1
            $evidenceText = Get-Content -LiteralPath $result.OutputPath -Raw
            $evidenceText | Should -Not -Match 'SYNTHETIC-PRIVATE|TextData|NTUserName|ObjectName'
            Test-Json -LiteralPath $result.OutputPath -SchemaFile (Join-Path $PSScriptRoot '../schemas/raw/xevent-evidence.schema.json') |
                Should -BeTrue
            Should -Invoke -CommandName Invoke-ASCmd -ModuleName SSAS.HealthCheck -Times 3
        }

        It 'captures only allowlisted SQL wait metadata and stops and drops the owned session' {
            $script:SqlXEventQueries = [System.Collections.Generic.List[string]]::new()
            Mock -CommandName Wait-SsasHealthXEventCaptureDuration -ModuleName SSAS.HealthCheck {}
            Mock -CommandName Invoke-Sqlcmd -ModuleName SSAS.HealthCheck {
                param($ServerInstance, $Database, $Query, $QueryTimeout)
                $script:SqlXEventQueries.Add($Query)
                if ($Database -ne 'master' -or $ServerInstance -ne 'synthetic-engine' -or $QueryTimeout -ne 30) {
                    throw [System.InvalidOperationException]::new('Synthetic SQL invocation contract mismatch.')
                }
                if ($Query -match 'CREATE EVENT SESSION') {
                    $Query | Should -Match 'sqlos\.wait_info'
                    $Query | Should -Match 'duration\] >= 1000'
                    $Query | Should -Match 'package0\.ring_buffer'
                    $Query | Should -Not -Match 'ACTION\s*\(|sql_text|statement'
                    return
                }
                if ($Query -match 'STATE = START') {
                    return
                }
                if ($Query -match 'sys\.dm_xe_session_targets') {
                    return [pscustomobject]@{
                        TargetData = @'
    <RingBufferTarget truncated="0" droppedCount="0">
      <event name="wait_info" timestamp="2026-03-16T12:00:00Z">
        <data name="wait_type"><value>52</value><text>SOS_SCHEDULER_YIELD</text></data>
        <data name="duration"><value>1200</value></data>
        <data name="signal_duration"><value>10</value></data>
        <data name="opcode"><value>1</value></data>
        <data name="statement"><value>SYNTHETIC-PRIVATE-QUERY-TEXT</value></data>
        <action name="username"><value>SYNTHETIC-PRIVATE-USER</value></action>
      </event>
    </RingBufferTarget>
'@
                    }
                }
                if ($Query -match 'STATE = STOP' -or $Query -match 'DROP EVENT SESSION') {
                    return
                }
                throw [System.InvalidOperationException]::new('Unexpected synthetic SQL request.')
            }
            $root = New-XEventTestPackage -Name 'SqlXEventEvidence' -RunId 'sql-xe-001'

            $result = Get-SsasHealthSqlServerXEventEvidence `
                -SqlServerInstance 'synthetic-engine' `
                -ServerId 'SYN-XE-01' `
                -InstanceId 'SYN-XE-01\TABULAR' `
                -RunId 'sql-xe-001' `
                -OutputRoot $root `
                -ApproveXEventCapture `
                -DurationSeconds 1 `
                -Confirm:$false

            $result.Status | Should -Be 'Succeeded'
            $result.EventCount | Should -Be 1
            $evidenceText = Get-Content -LiteralPath $result.OutputPath -Raw
            $evidenceText | Should -Not -Match 'SYNTHETIC-PRIVATE|statement|username'
            $evidence = $evidenceText | ConvertFrom-Json
            $evidence.Events[0].WaitType | Should -Be 'SOS_SCHEDULER_YIELD'
            $evidence.Events[0].DurationMs | Should -Be 1200
            @($script:SqlXEventQueries | Where-Object { $_ -match 'STATE = STOP' }).Count | Should -Be 1
            @($script:SqlXEventQueries | Where-Object { $_ -match 'DROP EVENT SESSION' }).Count | Should -Be 1
            Test-Json -LiteralPath $result.OutputPath -SchemaFile (Join-Path $PSScriptRoot '../schemas/raw/xevent-evidence.schema.json') |
                Should -BeTrue
        }

        It 'does not contact targets without explicit runtime approval' {
            Mock -CommandName Invoke-ASCmd -ModuleName SSAS.HealthCheck
            Mock -CommandName Invoke-Sqlcmd -ModuleName SSAS.HealthCheck
            $root = New-XEventTestPackage -Name 'XEventNoApproval' -RunId 'xe-no-approval'

            {
                Get-SsasHealthSSASXEventEvidence `
                    -Server 'synthetic-ssas' `
                    -ServerId 'SYN-XE-01' `
                    -InstanceId 'SYN-XE-01\TABULAR' `
                    -RunId 'xe-no-approval' `
                    -OutputRoot $root `
                    -Confirm:$false
            } | Should -Throw '*Pass -ApproveXEventCapture*'
            Should -Invoke -CommandName Invoke-ASCmd -ModuleName SSAS.HealthCheck -Times 0

            {
            Get-SsasHealthSqlServerXEventEvidence `
                -SqlServerInstance 'synthetic-engine' `
                -ServerId 'SYN-XE-01' `
                -InstanceId 'SYN-XE-01\TABULAR' `
                -RunId 'xe-no-approval' `
                -OutputRoot $root `
                -Confirm:$false
            } | Should -Throw '*Pass -ApproveXEventCapture*'
            Should -Invoke -CommandName Invoke-Sqlcmd -ModuleName SSAS.HealthCheck -Times 0
        }

        It 'requires explicit SQL targets for approved Direct and estate captures' {
            $directRoot = New-XEventTestPackage -Name 'XEventMissingDirectSqlTarget' -RunId 'xe-no-sql-target'
            {
            Invoke-SsasHealthDirectBaseline `
                -Server 'synthetic-ssas' `
                -ComputerName 'synthetic-host' `
                -ServerId 'SYN-XE-01' `
                -InstanceId 'SYN-XE-01\TABULAR' `
                -Platform OnPremises `
                -RunId 'xe-no-sql-target' `
                -PackageRoot $directRoot `
                -RulesPath (Join-Path $PSScriptRoot '../config/rules/baseline.json') `
                -ApproveXEventCapture `
                -WhatIf
            } | Should -Throw '*valid explicit XEventSqlServerInstance target*'

            $inventoryPath = Join-Path $TestDrive 'XEventMissingEstateSqlTarget.csv'
            New-SyntheticEstateInventory -Path $inventoryPath -ServerIds @('SYN-XE-ESTATE-01')
            {
            Invoke-SsasHealthEstateBaseline `
                -InventoryPath $inventoryPath `
                -RunId 'xe-estate-no-sql-target' `
                -PackageRoot (Join-Path $TestDrive 'XEventMissingEstateSqlTarget') `
                -RulesPath (Join-Path $PSScriptRoot '../config/rules/baseline.json') `
                -ApproveXEventCapture `
                -WhatIf
            } | Should -Throw '*non-empty SqlAgentServer target for every estate inventory row*'
        }

        It 'records both approved XEvents collectors in schema-valid Direct status' {
            InModuleScope SSAS.HealthCheck -Parameters @{
                TestOutputRoot = (New-XEventTestPackage -Name 'XEventDirectStatus' -RunId 'xe-direct-status')
                TestStatusSchemaPath = (Join-Path $PSScriptRoot '../schemas/raw/direct-run-status.schema.json')
            } {
                foreach ($collectorName in @(
                        'Get-SsasHealthSSASDmvEvidence',
                        'Get-SsasHealthWindowsHostEvidence',
                        'Get-SsasHealthWindowsPerfCounterEvidence'
                    )) {
                    Mock -CommandName $collectorName -ModuleName SSAS.HealthCheck {
                        [pscustomobject]@{ Status = 'Succeeded' }
                    }
                }
                Mock -CommandName Get-SsasHealthSSASXEventEvidence -ModuleName SSAS.HealthCheck {
                    [pscustomobject]@{ Status = 'Succeeded' }
                }
                Mock -CommandName Get-SsasHealthSqlServerXEventEvidence -ModuleName SSAS.HealthCheck {
                    [pscustomobject]@{ Status = 'Partial' }
                }

                $result = Invoke-SsasHealthDirectCollectorSet `
                    -Server 'synthetic-ssas' `
                    -ComputerName 'synthetic-host' `
                    -ServerId 'SYN-XE-01' `
                    -InstanceId 'SYN-XE-01\TABULAR' `
                    -Platform OnPremises `
                    -RunId 'xe-direct-status' `
                    -OutputRoot $TestOutputRoot `
                    -ApproveXEventCapture `
                    -XEventDurationSeconds 1 `
                    -XEventSqlServerInstance 'synthetic-engine'

                $result.Status | Should -Be 'Partial'
                @($result.Collectors | Where-Object Collector -in @('SSASXEvents', 'SqlServerXEvents')).Count | Should -Be 2
                Test-Json -LiteralPath $result.StatusPath -SchemaFile $TestStatusSchemaPath | Should -BeTrue
                $status = Get-Content -LiteralPath $result.StatusPath -Raw | ConvertFrom-Json
                @($status.Collectors | Where-Object Collector -eq 'SSASXEvents').Status | Should -Be 'Succeeded'
                @($status.Collectors | Where-Object Collector -eq 'SqlServerXEvents').Status | Should -Be 'Partial'
            }
        }

        It 'deletes the SSAS trace and stops and drops the SQL session on cancellation' {
            $script:SSASXEventSessionName = $null
            Mock -CommandName Wait-SsasHealthXEventCaptureDuration -ModuleName SSAS.HealthCheck {
                throw [System.OperationCanceledException]::new('Synthetic cancellation.')
            }
            Mock -CommandName Invoke-ASCmd -ModuleName SSAS.HealthCheck {
                param($Query)
                $idMatch = [regex]::Match($Query, '<ID>(SsasHealth_XE_[A-F0-9]{32})</ID>')
                if ($idMatch.Success) {
                    $script:SSASXEventSessionName = $idMatch.Groups[1].Value
                    return
                }
                if ($Query -match '<Delete>') {
                    return
                }
                throw [System.InvalidOperationException]::new('Unexpected XMLA request during cancellation test.')
            }
            $ssasRoot = New-XEventTestPackage -Name 'SSASXEventCancellation' -RunId 'ssas-xe-cancel'
            {
                Get-SsasHealthSSASXEventEvidence `
                    -Server 'synthetic-ssas' `
                    -ServerId 'SYN-XE-01' `
                    -InstanceId 'SYN-XE-01\TABULAR' `
                    -RunId 'ssas-xe-cancel' `
                    -OutputRoot $ssasRoot `
                    -ApproveXEventCapture `
                    -DurationSeconds 1 `
                    -Confirm:$false
            } | Should -Throw '*cancelled; the owned trace was deleted*'
            Should -Invoke -CommandName Invoke-ASCmd -ModuleName SSAS.HealthCheck -Times 2

            $script:SqlXEventQueries = [System.Collections.Generic.List[string]]::new()
            Mock -CommandName Invoke-Sqlcmd -ModuleName SSAS.HealthCheck {
                param($Query)
                $script:SqlXEventQueries.Add($Query)
            }
            $sqlRoot = New-XEventTestPackage -Name 'SqlXEventCancellation' -RunId 'sql-xe-cancel'
            {
                Get-SsasHealthSqlServerXEventEvidence `
                    -SqlServerInstance 'synthetic-engine' `
                    -ServerId 'SYN-XE-01' `
                    -InstanceId 'SYN-XE-01\TABULAR' `
                    -RunId 'sql-xe-cancel' `
                    -OutputRoot $sqlRoot `
                    -ApproveXEventCapture `
                    -DurationSeconds 1 `
                    -Confirm:$false
            } | Should -Throw '*cancelled; the owned session was stopped and dropped*'
            @($script:SqlXEventQueries | Where-Object { $_ -match 'STATE = STOP' }).Count | Should -Be 1
            @($script:SqlXEventQueries | Where-Object { $_ -match 'DROP EVENT SESSION' }).Count | Should -Be 1
        }

        It 'attempts owned-session cleanup after read failures and blocks evidence on cleanup failure' {
            $script:SSASXEventSessionName = $null
            Mock -CommandName Wait-SsasHealthXEventCaptureDuration -ModuleName SSAS.HealthCheck {}
            Mock -CommandName Invoke-ASCmd -ModuleName SSAS.HealthCheck {
                param($Query)
                if ($Query -match '<ID>(SsasHealth_XE_[A-F0-9]{32})</ID>') {
                    return
                }
                if ($Query -match 'DISCOVER_RING_BUFFERS') {
                    throw [System.InvalidOperationException]::new('Synthetic read failure.')
                }
                if ($Query -match '<Delete>') {
                    throw [System.InvalidOperationException]::new('Synthetic cleanup failure.')
                }
            }
            $ssasRoot = New-XEventTestPackage -Name 'SSASXEventCleanupFailure' -RunId 'ssas-xe-cleanup-failure'
            {
                Get-SsasHealthSSASXEventEvidence `
                    -Server 'synthetic-ssas' `
                    -ServerId 'SYN-XE-01' `
                    -InstanceId 'SYN-XE-01\TABULAR' `
                    -RunId 'ssas-xe-cleanup-failure' `
                    -OutputRoot $ssasRoot `
                    -ApproveXEventCapture `
                    -DurationSeconds 1 `
                    -Confirm:$false
            } | Should -Throw '*owned trace cleanup failed*'
            Should -Invoke -CommandName Invoke-ASCmd -ModuleName SSAS.HealthCheck -Times 1 -ParameterFilter { $Query -match '<Delete>' }
            Test-Path -LiteralPath (Join-Path $ssasRoot 'runs/ssas-xe-cleanup-failure/SYN-XE-01/xevents/ssas-xevents.json') |
                Should -BeFalse

            $script:SqlXEventQueries = [System.Collections.Generic.List[string]]::new()
            Mock -CommandName Invoke-Sqlcmd -ModuleName SSAS.HealthCheck {
                param($Query)
                $script:SqlXEventQueries.Add($Query)
                if ($Query -match 'sys\.dm_xe_session_targets') {
                    throw [System.InvalidOperationException]::new('Synthetic read failure.')
                }
                if ($Query -match 'STATE = STOP') {
                    throw [System.InvalidOperationException]::new('Synthetic stop failure.')
                }
            }
            $sqlRoot = New-XEventTestPackage -Name 'SqlXEventCleanupFailure' -RunId 'sql-xe-cleanup-failure'
            {
                Get-SsasHealthSqlServerXEventEvidence `
                    -SqlServerInstance 'synthetic-engine' `
                    -ServerId 'SYN-XE-01' `
                    -InstanceId 'SYN-XE-01\TABULAR' `
                    -RunId 'sql-xe-cleanup-failure' `
                    -OutputRoot $sqlRoot `
                    -ApproveXEventCapture `
                    -DurationSeconds 1 `
                    -Confirm:$false
            } | Should -Throw '*owned session cleanup failed*'
            @($script:SqlXEventQueries | Where-Object { $_ -match 'STATE = STOP' }).Count | Should -Be 1
            @($script:SqlXEventQueries | Where-Object { $_ -match 'DROP EVENT SESSION' }).Count | Should -Be 1
            Test-Path -LiteralPath (Join-Path $sqlRoot 'runs/sql-xe-cleanup-failure/SYN-XE-01/xevents/sqlserver-xevents.json') |
                Should -BeFalse
        }
    }
}
