BeforeAll {
    $script:root = (Resolve-Path (Join-Path $PSScriptRoot '../..')).Path
    Import-Module (Join-Path $script:root 'src/SSAS.HealthCheck/SSAS.HealthCheck.psd1') -Force
    $script:module = Get-Module SSAS.HealthCheck
    function New-Phase4Package {
        param([string] $Suffix = [guid]::NewGuid().ToString('N'))
        $path = Join-Path $TestDrive "phase4-$Suffix"
        $null = & (Join-Path $script:root 'tools/New-SyntheticEvidence.ps1') -OutputRoot $path
        $path
    }
    function Install-ExporterCollector {
        & $script:module {
            function Invoke-SsasHealthDirectCollectorSet {
                [CmdletBinding()]
                param($Server, $ComputerName, $ServerId, $InstanceId, $Platform, $RunId, $OutputRoot,
                    $SSASCredential, $WindowsCredential, $SqlAgentServer, $SqlAgentCredential,
                    $SqlAgentTimeZoneId, $SqlAgentHistoryStartDate, $SqlAgentHistoryEndDate,
                    $SqlAgentHistoryMaximumRows, $AzureResourceId, $AzureAccessToken,
                    $ApproveAzureEvidence, $AzureMetricsStartUtc, $AzureMetricsEndUtc, $TrackingScope)
                $directory = Join-Path $OutputRoot "runs/$RunId/$ServerId"
                $null = New-Item -ItemType Directory -Path $directory -Force
                $path = Join-Path $directory 'collection-status.json'
                [ordered]@{
                    SchemaVersion = '1.0.0'; RunId = $RunId; ServerId = $ServerId; InstanceId = $InstanceId
                    CollectionMode = 'Direct'; StartedAtUtc = [DateTime]::UtcNow.AddSeconds(-1).ToString('o')
                    EndedAtUtc = [DateTime]::UtcNow.ToString('o'); Status = 'Partial'
                    Collectors = @([ordered]@{ Collector = 'Synthetic'; Status = 'NotCollected'; ErrorCode = $null })
                } | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $path
                if ($RunId -ceq 'bounded') {
                    [IO.File]::WriteAllBytes((Join-Path $directory 'bounded.bin'), [byte[]]::new(2097152))
                }
                [pscustomobject]@{ Status = 'Partial'; RunId = $RunId; ServerId = $ServerId; InstanceId = $InstanceId }
            }
        }
    }
}

Describe 'Canonical evidence entities' {
    It 'normalizes a verified package into versioned source-linked entity collections' {
        $package = New-Phase4Package
        $result = ConvertTo-SsasHealthCanonicalEvidence -PackageRoot $package
        $result.EntitySchemaVersion | Should -BeExactly '2.0.0'
        $schema = Join-Path $script:root 'schemas/canonical/canonical-entities-v2.schema.json'
        Test-Json -LiteralPath $result.EntitySetPath -SchemaFile $schema | Should -BeTrue
        $entities = Get-Content -Raw $result.EntitySetPath | ConvertFrom-Json
        $entities.Server.Count | Should -BeGreaterThan 0
        $entities.Platform.Count | Should -BeGreaterThan 0
        $entities.Instance.Count | Should -BeGreaterThan 0
        @($entities.Server + $entities.Platform + $entities.Instance | ForEach-Object EvidenceIds).Count |
            Should -BeGreaterThan 0
        foreach ($entity in @($entities.Server + $entities.Platform + $entities.Instance)) {
            $entity.Provenance.SourceSha256 | Should -Match '^[0-9a-f]{64}$'
            $entity.SourceIdentity.CollectionMode | Should -BeIn @('Direct', 'OfflineExport')
        }
    }

    It 'rejects edited canonical entities and preserves the verified raw evidence' {
        $package = New-Phase4Package
        $result = ConvertTo-SsasHealthCanonicalEvidence -PackageRoot $package
        $document = Get-Content -Raw $result.EntitySetPath | ConvertFrom-Json
        $document.Server[0].Attributes.ServerId = 'tampered'
        $document | ConvertTo-Json -Depth 100 | Set-Content -LiteralPath $result.EntitySetPath
        { & $script:module { param($p) Read-SsasHealthVerifiedCanonicalEntitySet -Path $p } $result.EntitySetPath } |
            Should -Throw '*does not match*'
        Test-Path -LiteralPath (Join-Path $package 'runs') | Should -BeTrue
    }

    It 'compares direct and offline semantics while excluding volatile package provenance' {
        $direct = New-Phase4Package direct
        $offline = "$direct-offline"
        Copy-Item -LiteralPath $direct -Destination $offline -Recurse
        $packagePath = Join-Path $offline 'package.json'
        $manifestPath = Join-Path $offline 'manifest.json'
        $package = Get-Content -Raw $packagePath | ConvertFrom-Json
        $manifest = Get-Content -Raw $manifestPath | ConvertFrom-Json
        $package.CollectionMode = 'OfflineExport'
        foreach ($artifact in $manifest.Artifacts) { $artifact.CollectionMode = 'OfflineExport' }
        $manifest | ConvertTo-Json -Depth 100 | Set-Content -LiteralPath $manifestPath
        $package.ManifestSha256 = (Get-FileHash -LiteralPath $manifestPath -Algorithm SHA256).Hash.ToLowerInvariant()
        $package | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $packagePath
        $left = ConvertTo-SsasHealthCanonicalEvidence -PackageRoot $direct
        $right = ConvertTo-SsasHealthCanonicalEvidence -PackageRoot $offline
        $comparison = Test-SsasHealthEvidenceEquivalence -CanonicalPath $left.EntitySetPath -ComparisonCanonicalPath $right.EntitySetPath
        $comparison.Equivalent | Should -BeTrue
    }
}

Describe 'Offline evidence export and import hardening' {
    It 'uses the direct collector path, seals a portable package, and writes no credentials' {
        Install-ExporterCollector
        $root = Join-Path $TestDrive 'offline-export'
        $token = ConvertTo-SecureString 'never-persist-this' -AsPlainText -Force
        $result = Export-SsasHealthOfflineEvidence -Server 'synthetic\TABULAR' -ComputerName synthetic-host `
            -ServerId SYN-EXPORT-01 -InstanceId 'SYN-EXPORT-01\TABULAR' -Platform AzureVM `
            -RunId export-phase4 -PackageRoot $root -AzureResourceId '/subscriptions/000/resourceGroups/r/providers/Microsoft.Compute/virtualMachines/vm' `
            -AzureAccessToken $token -ApproveAzureEvidence -Confirm:$false
        $result.Status | Should -BeExactly 'Succeeded'
        (Get-Content -Raw (Join-Path $root 'package.json')) | Should -Not -Match 'never-persist-this'
        (Get-Content -Raw (Join-Path $root 'manifest.json')) | Should -Not -Match 'never-persist-this'
        (Import-SsasHealthOfflineEvidence -PackageRoot $root).Status | Should -BeExactly 'Succeeded'
    }

    It 'rejects duplicate logical evidence and future collection timestamps' {
        $package = New-Phase4Package duplicate
        $manifestPath = Join-Path $package 'manifest.json'
        $packagePath = Join-Path $package 'package.json'
        $manifest = Get-Content -Raw $manifestPath | ConvertFrom-Json
        $source = $manifest.Artifacts | Where-Object RelativePath -Match '/catalog-[0-9]+/.+\.xml$' | Select-Object -First 1
        $duplicateRelative = $source.RelativePath -replace '/catalog-[0-9]+/', '/catalog-999999/'
        $duplicatePath = Join-Path $package $duplicateRelative
        $null = New-Item -ItemType Directory -Path (Split-Path -Parent $duplicatePath) -Force
        Copy-Item -LiteralPath (Join-Path $package $source.RelativePath) -Destination $duplicatePath
        $duplicate = $source | ConvertTo-Json -Depth 20 | ConvertFrom-Json
        $duplicate.RelativePath = $duplicateRelative
        $duplicate.EvidenceId = 'ev-' + [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData(
            [Text.Encoding]::UTF8.GetBytes("$duplicateRelative`n$($duplicate.Sha256)"))).ToLowerInvariant().Substring(0, 20)
        $manifest.Artifacts = @($manifest.Artifacts) + $duplicate
        $manifest.ArtifactCount = $manifest.Artifacts.Count
        $manifest | ConvertTo-Json -Depth 100 | Set-Content $manifestPath
        $metadata = Get-Content -Raw $packagePath | ConvertFrom-Json
        $metadata.ManifestSha256 = (Get-FileHash $manifestPath).Hash.ToLowerInvariant()
        $metadata | ConvertTo-Json -Depth 20 | Set-Content $packagePath
        { Import-SsasHealthOfflineEvidence -PackageRoot $package } | Should -Throw '*Duplicate logical source evidence*'

        $future = New-Phase4Package future
        $manifestPath = Join-Path $future 'manifest.json'
        $packagePath = Join-Path $future 'package.json'
        $manifest = Get-Content -Raw $manifestPath | ConvertFrom-Json
        $artifact = $manifest.Artifacts | Where-Object CollectedAtUtc -ne $null | Select-Object -First 1
        $futureTimestamp = [DateTimeOffset]::UtcNow.AddDays(1)
        $artifact.CollectedAtUtc = $futureTimestamp.UtcDateTime.ToString('o')
        $artifact.OriginalTimestamp = $futureTimestamp.ToString('o', [Globalization.CultureInfo]::InvariantCulture)
        $artifact.OriginalUtcOffset = '+00:00'
        $manifest | ConvertTo-Json -Depth 100 | Set-Content $manifestPath
        $metadata = Get-Content -Raw $packagePath | ConvertFrom-Json
        $metadata.ManifestSha256 = (Get-FileHash $manifestPath).Hash.ToLowerInvariant()
        $metadata | ConvertTo-Json -Depth 20 | Set-Content $packagePath
        { Import-SsasHealthOfflineEvidence -PackageRoot $future } | Should -Throw '*future*'
    }

    It 'enforces the exporter output bound before sealing' {
        $root = Join-Path $TestDrive 'bounded-export'
        $null = New-Item -ItemType Directory -Path $root -Force
        [IO.File]::WriteAllBytes((Join-Path $root 'bounded.bin'), [byte[]]::new(2097152))
        {
            & $script:module { param($root) Assert-SsasHealthEvidenceSizeBound -Path $root -MaximumBytes 1MB } $root
        } | Should -Throw '*exceeds*'
    }
}
