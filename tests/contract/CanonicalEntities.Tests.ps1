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
}
