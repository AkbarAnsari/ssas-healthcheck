BeforeAll {
    $catalog = Get-Content -LiteralPath (Join-Path $PSScriptRoot '../../schemas/canonical/entities.schema.json') -Raw |
        ConvertFrom-Json -AsHashtable
    $script:entityNames = @($catalog['$defs'].Keys)
    $script:entitySchema = @{
        '$schema' = 'https://json-schema.org/draft/2020-12/schema'
        '$defs' = $catalog['$defs']
        '$ref' = '#/$defs/ModelInventory'
    } | ConvertTo-Json -Depth 100 -Compress
}

Describe 'Canonical evidence provenance' {
    BeforeAll {
        $repoRoot = Join-Path $PSScriptRoot '..\..'
        $script:canonicalModule = Import-Module (Join-Path $repoRoot 'src\SSAS.HealthCheck\SSAS.HealthCheck.psd1') -Force -PassThru
        $script:numericRules = Join-Path $repoRoot 'config\rules\baseline.json'
        $script:numericRoot = Join-Path $TestDrive 'numeric-provenance'
        $null = & (Join-Path $repoRoot 'tools\New-SyntheticEvidence.ps1') -OutputRoot $script:numericRoot
        $metricsPath = Join-Path $script:numericRoot 'runs\synthetic-pilot-001\SYN-AZURE-01\azure\monitor-metrics.json'
        $metrics = Get-Content -LiteralPath $metricsPath -Raw | ConvertFrom-Json -AsHashtable
        $metrics.Metrics[0].Samples[0].Value = 1e-29
        $metrics.Metrics[1].Samples[0].Value = 1e27
        $metrics | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $metricsPath -Encoding utf8
        $null = New-SsasHealthEvidenceManifest -PackageRoot $script:numericRoot -RunId 'synthetic-pilot-001' -Confirm:$false
        $script:numericCanonicalPath = (ConvertTo-SsasHealthCanonicalEvidence -PackageRoot $script:numericRoot).OutputPath
        $script:originalCanonical = Get-Content -LiteralPath $script:numericCanonicalPath -Raw
    }

    It 'verifies unchanged small and large finite measurements and rejects a change to zero' {
        Invoke-SsasHealthRuleEvaluation -CanonicalPath $script:numericCanonicalPath -RulesPath $script:numericRules |
            Select-Object -ExpandProperty Status | Should -Be 'Succeeded'
        $canonical = $script:originalCanonical | ConvertFrom-Json -AsHashtable
        $record = $canonical.Evidence | Where-Object RelativePath -like '*/azure/monitor-metrics.json'
        $record.Payload.Metrics[0].Samples[0].Value = 0
        $priorRulesHash = (Get-FileHash -LiteralPath (Join-Path $script:numericRoot 'normalized\1.0.0\rule-results.json')).Hash
        $canonical | ConvertTo-Json -Depth 40 | Set-Content -LiteralPath $script:numericCanonicalPath -Encoding utf8

        { Invoke-SsasHealthRuleEvaluation -CanonicalPath $script:numericCanonicalPath -RulesPath $script:numericRules } |
            Should -Throw '*payload does not match its verified source file*'
        (Get-FileHash -LiteralPath (Join-Path $script:numericRoot 'normalized\1.0.0\rule-results.json')).Hash |
            Should -BeExactly $priorRulesHash
    }

    It 'rejects <Label> rather than evaluating rules from incomplete or substituted records' -ForEach @(
        @{ Label = 'an omitted record'; Edit = { param($Doc) $Doc.Evidence = @($Doc.Evidence | Select-Object -Skip 1) }
            Reason = '*verified package identity or artifact count*' }
        @{ Label = 'a substituted duplicate'; Edit = { param($Doc) $Doc.Evidence[1] = $Doc.Evidence[0] }
            Reason = '*duplicate EvidenceId*' }
        @{ Label = 'a changed collector name'; Edit = { param($Doc) $Doc.Evidence[0].CollectorName = 'synthetic-substitute' }
            Reason = "*field 'CollectorName' does not match*" }
        @{ Label = 'a nonexistent source record'; Edit = { param($Doc) $Doc.Evidence[0].EvidenceId = 'ev-00000000000000000000' }
            Reason = '*source does not match its verified manifest entry*' }
        @{ Label = 'a schema-invalid record'; Edit = { param($Doc) $Doc.Evidence[0].Status = 'Unexpected' }
            Reason = '*does not match its schema*' }
    ) {
        $canonical = $script:originalCanonical | ConvertFrom-Json -AsHashtable
        & $Edit $canonical
        $canonical | ConvertTo-Json -Depth 40 | Set-Content -LiteralPath $script:numericCanonicalPath -Encoding utf8
        { Invoke-SsasHealthRuleEvaluation -CanonicalPath $script:numericCanonicalPath -RulesPath $script:numericRules } |
            Should -Throw $Reason
    }

    It 'compares <Label> without rounding across numeric representations' -ForEach @(
        @{ Label = 'a near-zero float and integer zero'; Expected = 1e-29; Actual = 0; Equivalent = $false }
        @{ Label = 'adjacent doubles'; Expected = 0.12345678912345678; Actual = [Math]::BitIncrement(0.12345678912345678); Equivalent = $false }
        @{ Label = 'equal finite doubles outside the decimal range'; Expected = 1e30; Actual = 1e30; Equivalent = $true }
        @{ Label = 'an equivalent integral float'; Expected = 42; Actual = 42.0; Equivalent = $true }
        @{ Label = 'a fractional float and integer'; Expected = 42; Actual = 42.5; Equivalent = $false }
        @{ Label = 'integers beyond the floating exact range'; Expected = 9007199254740993L; Actual = 9007199254740992.0; Equivalent = $false }
        @{ Label = 'an equivalent integer beyond Int64'; Expected = [bigint]::Pow(10, 20); Actual = 1e20; Equivalent = $true }
        @{ Label = 'an equivalent integer and integral decimal'; Expected = 42L; Actual = 42d; Equivalent = $true }
        @{ Label = 'a fractional decimal and integer'; Expected = 4.5d; Actual = 4; Equivalent = $false }
        @{ Label = 'equivalent computed and parsed decimal scores'; Expected = 4.5d; Actual = 4.5; Equivalent = $true }
        @{ Label = 'an equivalent number at decimal minimum precision'; Expected = 1e-28d; Actual = 1e-28; Equivalent = $true }
        @{ Label = 'a double that would round to the minimum nonzero decimal'; Expected = 1e-28d; Actual = 1.01e-28; Equivalent = $false }
        @{ Label = 'distinct numbers near decimal underflow'; Expected = 0d; Actual = 1e-29; Equivalent = $false }
        @{ Label = 'a double beyond decimal maximum compared with a decimal'; Expected = [decimal]::MaxValue; Actual = 1e30; Equivalent = $false }
        @{ Label = 'nonfinite values'; Expected = [double]::PositiveInfinity; Actual = [double]::PositiveInfinity; Equivalent = $false }
        @{ Label = 'a number and text'; Expected = 42; Actual = '42'; Equivalent = $false }
    ) {
        $equal = {
            param($Left, $Right)
            Test-SsasHealthCanonicalValueEqual -Expected $Left -Actual $Right
        }
        (& $script:canonicalModule $equal $Expected $Actual) | Should -Be $Equivalent
        (& $script:canonicalModule $equal $Actual $Expected) | Should -Be $Equivalent
    }
}

Describe 'Canonical entity identity contract' {
    It 'defines every requested canonical entity in the catalog or manifest schema' {
        $names = @(
            'ServerInventory', 'CollectionRun', 'EvidenceCompleteness', 'HostConfig', 'StorageConfig',
            'SSASConfig', 'ModelInventory', 'TableInventory', 'PartitionInventory', 'RelationshipInventory',
            'MeasureInventory', 'ProcessingHistory', 'PerfSample', 'SessionCommandLockSnapshot',
            'AzureVMConfig', 'AzureMetricSample', 'XEventEvent', 'CorrelationTimelineEvent',
            'RuleResult', 'TriageDecision', 'Finding', 'Recommendation'
        )
        foreach ($name in $names) {
            $script:entityNames | Should -Contain $name
        }
        Test-Path -LiteralPath (Join-Path $PSScriptRoot '../../schemas/manifest/evidence-manifest.schema.json') |
            Should -BeTrue
    }

    It 'requires nonblank stable identity and evidence IDs' {
        $entity = @{
            ModelId = 'model-synthetic-001'
            ServerId = 'server-synthetic-001'
            EvidenceIds = @('ev-synthetic-001')
        }
        Test-Json -Json ($entity | ConvertTo-Json -Compress) -Schema $script:entitySchema | Should -BeTrue
        foreach ($field in @('ModelId', 'ServerId')) {
            $invalid = $entity.Clone()
            $invalid[$field] = ' '
            Test-Json -Json ($invalid | ConvertTo-Json -Compress) -Schema $script:entitySchema -ErrorAction SilentlyContinue |
                Should -BeFalse
        }
        $entity.EvidenceIds = @('')
        Test-Json -Json ($entity | ConvertTo-Json -Compress) -Schema $script:entitySchema -ErrorAction SilentlyContinue |
            Should -BeFalse
    }

    It 'enforces strict typed model inventory records' {
        $schemaPath = Join-Path $PSScriptRoot '../../schemas/canonical/model-inventory.schema.json'
        $inventory = @{
            SchemaVersion = '1.0.0'
            RunId = 'run-synthetic-001'
            Models = @(@{
                ModelId = 'model-synthetic-001'
                ServerId = 'server-synthetic-001'
                ModelName = $null
                CompatibilityLevel = 1600
                ModelMode = '1'
                EvidenceIds = @('ev-synthetic-001')
            })
            Tables = @()
            Measures = @()
            Partitions = @()
            Relationships = @()
        }
        Test-Json -Json ($inventory | ConvertTo-Json -Depth 20 -Compress) -SchemaFile $schemaPath |
            Should -BeTrue

        $inventory.Models[0].CompatibilityLevel = '1600'
        Test-Json -Json ($inventory | ConvertTo-Json -Depth 20 -Compress) -SchemaFile $schemaPath -ErrorAction SilentlyContinue |
            Should -BeFalse
        $inventory.Models[0].CompatibilityLevel = 1600
        $inventory.Models[0].Unexpected = 'not-allowed'
        Test-Json -Json ($inventory | ConvertTo-Json -Depth 20 -Compress) -SchemaFile $schemaPath -ErrorAction SilentlyContinue |
            Should -BeFalse
    }

    It 'enforces canonical processing-history identity, outcomes, and nullable UTC timestamps' {
        $processingHistorySchema = @{
            '$schema' = 'https://json-schema.org/draft/2020-12/schema'
            '$defs' = $catalog['$defs']
            '$ref' = '#/$defs/ProcessingHistory'
        } | ConvertTo-Json -Depth 100 -Compress
        $record = @{
            ProcessingId = 'processing-11111111111111111111'
            RunId = 'run-synthetic-001'
            ServerId = 'server-synthetic-001'
            InstanceId = 'instance-0001'
            JobAlias = 'job-0001'
            ModelAlias = $null
            StartedAtLocal = '2026-01-01T12:00:00'
            StartedAtUtc = $null
            EndedAtUtc = $null
            DurationSeconds = 30
            Outcome = 'Succeeded'
            RetriesAttempted = 0
            TimestampStatus = 'UnknownTimeZone'
            SourceTimeZoneId = $null
            EvidenceIds = @('ev-11111111111111111111')
        }

        Test-Json -Json ($record | ConvertTo-Json -Depth 20 -Compress) -Schema $processingHistorySchema |
            Should -BeTrue
        $record.DurationSeconds = '30'
        Test-Json -Json ($record | ConvertTo-Json -Depth 20 -Compress) -Schema $processingHistorySchema -ErrorAction SilentlyContinue |
            Should -BeFalse
    }
}
