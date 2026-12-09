BeforeAll {
    $script:repositoryRoot = Join-Path $PSScriptRoot '../..'
    Import-Module (Join-Path $script:repositoryRoot 'src/SSAS.HealthCheck/SSAS.HealthCheck.psd1') -Force
    $script:rulesPath = Join-Path $script:repositoryRoot 'config/rules/baseline.json'

    function Get-ServerDocument {
        param(
            [Parameter(Mandatory)]
            [string] $Path,
            [Parameter(Mandatory)]
            [string] $Collection,
            [Parameter(Mandatory)]
            [string] $ServerId
        )

        $document = Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json -AsHashtable
        @($document.$Collection | Where-Object ServerId -eq $ServerId |
            Sort-Object RuleId, FindingId, RecommendationId, RelativePath)
    }

    function Get-ServerAssessmentSnapshot {
        param(
            [Parameter(Mandatory)]
            [string] $PackageRoot,
            [Parameter(Mandatory)]
            [string] $ServerId
        )

        $files = @(
            @{ Path = 'normalized/1.0.0/completeness.json'; Collection = 'Servers' },
            @{ Path = 'normalized/1.0.0/rule-results.json'; Collection = 'Results' },
            @{ Path = 'normalized/1.0.0/triage.json'; Collection = 'Decisions' },
            @{ Path = 'normalized/1.0.0/findings.json'; Collection = 'Findings' },
            @{ Path = 'normalized/1.0.0/recommendations.json'; Collection = 'Recommendations' }
        )
        $snapshot = [ordered]@{}
        foreach ($file in $files) {
            $snapshot[$file.Path] = Get-ServerDocument `
                -Path (Join-Path $PackageRoot $file.Path) `
                -Collection $file.Collection `
                -ServerId $ServerId
        }
        $snapshot | ConvertTo-Json -Depth 100 -Compress
    }
}

Describe 'Server-isolated assessment partitioning' {
    It 'keeps one server assessment unchanged when another server payload changes' {
        $root = Join-Path $TestDrive 'IsolationChanged'
        & (Join-Path $script:repositoryRoot 'tools/New-SyntheticEvidence.ps1') -OutputRoot $root
        Invoke-SsasHealthBaseline -PackageRoot $root -RulesPath $script:rulesPath | Out-Null

        $comparisons = @(
            @{ File = 'normalized/1.0.0/canonical-evidence.json'; Collection = 'Evidence' },
            @{ File = 'normalized/1.0.0/completeness.json'; Collection = 'Servers' },
            @{ File = 'normalized/1.0.0/rule-results.json'; Collection = 'Results' },
            @{ File = 'normalized/1.0.0/triage.json'; Collection = 'Decisions' },
            @{ File = 'normalized/1.0.0/findings.json'; Collection = 'Findings' },
            @{ File = 'normalized/1.0.0/recommendations.json'; Collection = 'Recommendations' },
            @{ File = 'reports/assessment-summary.json'; Collection = 'Decisions' },
            @{ File = 'reports/assessment-summary.json'; Collection = 'Findings' },
            @{ File = 'reports/assessment-summary.json'; Collection = 'Recommendations' }
        )
        $before = @{}
        foreach ($comparison in $comparisons) {
            $key = "$($comparison.File)|$($comparison.Collection)"
            $before[$key] = Get-ServerDocument `
                -Path (Join-Path $root $comparison.File) `
                -Collection $comparison.Collection `
                -ServerId 'SYN-ONPREM-01'
        }

        $hostPath = Join-Path $root 'runs/synthetic-pilot-001/SYN-AZURE-01/host/host-config.json'
        $hostDocument = Get-Content -LiteralPath $hostPath -Raw | ConvertFrom-Json -AsHashtable
        $hostDocument.OperatingSystem[0].Version = '99.0.synthetic-changed'
        $hostDocument | ConvertTo-Json -Depth 50 | Set-Content -LiteralPath $hostPath -Encoding utf8
        New-SsasHealthEvidenceManifest `
            -PackageRoot $root `
            -RunId 'synthetic-pilot-001' `
            -Confirm:$false | Out-Null
        Invoke-SsasHealthBaseline -PackageRoot $root -RulesPath $script:rulesPath | Out-Null

        foreach ($comparison in $comparisons) {
            $key = "$($comparison.File)|$($comparison.Collection)"
            $expected = $before[$key]
            $actual = Get-ServerDocument `
                -Path (Join-Path $root $comparison.File) `
                -Collection $comparison.Collection `
                -ServerId 'SYN-ONPREM-01'
            ($actual | ConvertTo-Json -Depth 100 -Compress) |
                Should -Be ($expected | ConvertTo-Json -Depth 100 -Compress)
        }
    }

    It 'rejects completeness, rule, and triage records bound to another server partition' {
        $root = Join-Path $TestDrive 'IsolationTampering'
        & (Join-Path $script:repositoryRoot 'tools/New-SyntheticEvidence.ps1') -OutputRoot $root
        Invoke-SsasHealthBaseline -PackageRoot $root -RulesPath $script:rulesPath | Out-Null
        $normalized = Join-Path $root 'normalized/1.0.0'
        $completenessPath = Join-Path $normalized 'completeness.json'
        $ruleResultsPath = Join-Path $normalized 'rule-results.json'
        $triagePath = Join-Path $normalized 'triage.json'

        $originalCompleteness = Get-Content -LiteralPath $completenessPath -Raw
        $completeness = $originalCompleteness | ConvertFrom-Json -AsHashtable
        ($completeness.Servers | Where-Object ServerId -eq 'SYN-AZURE-01').InstanceId = 'instance-0001'
        $completeness | ConvertTo-Json -Depth 50 | Set-Content -LiteralPath $completenessPath -Encoding utf8
        { Get-SsasHealthTriageStatus -CompletenessPath $completenessPath -RuleResultsPath $ruleResultsPath } |
            Should -Throw '*verified per-server evidence partitions*'
        $originalCompleteness | Set-Content -LiteralPath $completenessPath -Encoding utf8

        $originalRules = Get-Content -LiteralPath $ruleResultsPath -Raw
        $ruleResults = $originalRules | ConvertFrom-Json -AsHashtable
        $onPremEvidenceIds = @(
            $ruleResults.Results | Where-Object ServerId -eq 'SYN-ONPREM-01' | Select-Object -First 1
        ).EvidenceIds
        foreach ($result in @($ruleResults.Results | Where-Object ServerId -eq 'SYN-AZURE-01')) {
            $result.EvidenceIds = @($onPremEvidenceIds)
        }
        $ruleResults | ConvertTo-Json -Depth 50 | Set-Content -LiteralPath $ruleResultsPath -Encoding utf8
        { Get-SsasHealthTriageStatus -CompletenessPath $completenessPath -RuleResultsPath $ruleResultsPath } |
            Should -Throw '*server partition*'
        $originalRules | Set-Content -LiteralPath $ruleResultsPath -Encoding utf8

        $triage = Get-Content -LiteralPath $triagePath -Raw | ConvertFrom-Json -AsHashtable
        $decision = $triage.Decisions | Where-Object ServerId -eq 'SYN-ONPREM-01'
        $decision.Score = if ($null -eq $decision.Score) { 0 } elseif ($decision.Score -eq 1) { 2 } else { 1 }
        $triage | ConvertTo-Json -Depth 50 | Set-Content -LiteralPath $triagePath -Encoding utf8
        { Publish-SsasHealthHealthReport -PackageRoot $root } |
            Should -Throw '*triage decisions do not match their verified server partitions*'
    }

    It 'rejects a finding associated with the wrong server instance' {
        $root = Join-Path $TestDrive 'IsolationFinding'
        & (Join-Path $script:repositoryRoot 'tools/New-SyntheticEvidence.ps1') `
            -OutputRoot $root `
            -OmitOnPremModel
        Invoke-SsasHealthBaseline -PackageRoot $root -RulesPath $script:rulesPath | Out-Null
        $findingPath = Join-Path $root 'normalized/1.0.0/findings.json'
        $findings = Get-Content -LiteralPath $findingPath -Raw | ConvertFrom-Json -AsHashtable
        $finding = @($findings.Findings | Where-Object ServerId -eq 'SYN-ONPREM-01') | Select-Object -First 1
        $finding.InstanceId = 'instance-0002'
        $findings | ConvertTo-Json -Depth 50 | Set-Content -LiteralPath $findingPath -Encoding utf8

        { Publish-SsasHealthHealthReport -PackageRoot $root } |
            Should -Throw '*Finding does not match its verified server rule result*'
    }

    It 'is invariant to server order and to adding or removing an unrelated server' {
        $fullRoot = Join-Path $TestDrive 'OrderAndMembershipFull'
        $reorderedRoot = Join-Path $TestDrive 'OrderAndMembershipReordered'
        $isolatedRoot = Join-Path $TestDrive 'OrderAndMembershipIsolated'
        foreach ($root in @($fullRoot, $isolatedRoot)) {
            & (Join-Path $script:repositoryRoot 'tools/New-SyntheticEvidence.ps1') -OutputRoot $root
        }
        Copy-Item -LiteralPath $fullRoot -Destination $reorderedRoot -Recurse

        Invoke-SsasHealthBaseline -PackageRoot $fullRoot -RulesPath $script:rulesPath | Out-Null
        Invoke-SsasHealthBaseline -PackageRoot $reorderedRoot -RulesPath $script:rulesPath | Out-Null
        $inventory = Import-Csv -LiteralPath (Join-Path $isolatedRoot 'inventory.csv') |
            Where-Object ServerId -eq 'SYN-AZURE-01'
        $inventory | Export-Csv -LiteralPath (Join-Path $isolatedRoot 'inventory.csv') -Encoding utf8
        Remove-Item `
            -LiteralPath (Join-Path $isolatedRoot 'runs/synthetic-pilot-001/SYN-ONPREM-01') `
            -Recurse `
            -Force
        New-SsasHealthEvidenceManifest `
            -PackageRoot $isolatedRoot `
            -RunId 'synthetic-pilot-001' `
            -Confirm:$false | Out-Null
        Invoke-SsasHealthBaseline -PackageRoot $isolatedRoot -RulesPath $script:rulesPath | Out-Null

        $expected = Get-ServerAssessmentSnapshot -PackageRoot $fullRoot -ServerId 'SYN-AZURE-01'
        Get-ServerAssessmentSnapshot -PackageRoot $isolatedRoot -ServerId 'SYN-AZURE-01' |
            Should -Be $expected

        $reorderedInventory = @(Import-Csv -LiteralPath (Join-Path $reorderedRoot 'inventory.csv')) |
            Sort-Object ServerId -Descending
        $reorderedInventory | Export-Csv -LiteralPath (Join-Path $reorderedRoot 'inventory.csv') -Encoding utf8
        New-SsasHealthEvidenceManifest `
            -PackageRoot $reorderedRoot `
            -RunId 'synthetic-pilot-001' `
            -Confirm:$false | Out-Null
        Invoke-SsasHealthBaseline -PackageRoot $reorderedRoot -RulesPath $script:rulesPath | Out-Null
        Get-ServerAssessmentSnapshot -PackageRoot $reorderedRoot -ServerId 'SYN-AZURE-01' |
            Should -Be $expected
    }

    It 'isolates missing required evidence in either direction' {
        $onPremMissingRoot = Join-Path $TestDrive 'OnPremMissingIsolation'
        $azureMissingRoot = Join-Path $TestDrive 'AzureMissingIsolation'
        & (Join-Path $script:repositoryRoot 'tools/New-SyntheticEvidence.ps1') `
            -OutputRoot $onPremMissingRoot `
            -OmitOnPremModel
        & (Join-Path $script:repositoryRoot 'tools/New-SyntheticEvidence.ps1') `
            -OutputRoot $azureMissingRoot `
            -OmitAzureEvidence
        Invoke-SsasHealthBaseline -PackageRoot $onPremMissingRoot -RulesPath $script:rulesPath | Out-Null
        Invoke-SsasHealthBaseline -PackageRoot $azureMissingRoot -RulesPath $script:rulesPath | Out-Null

        $onPremMissing = Get-Content `
            -LiteralPath (Join-Path $onPremMissingRoot 'normalized/1.0.0/triage.json') `
            -Raw | ConvertFrom-Json -AsHashtable
        ($onPremMissing.Decisions | Where-Object ServerId -eq 'SYN-ONPREM-01').Status |
            Should -Be 'Incomplete'
        ($onPremMissing.Decisions | Where-Object ServerId -eq 'SYN-AZURE-01').EvidenceComplete |
            Should -BeTrue
        ($onPremMissing.Decisions | Where-Object ServerId -eq 'SYN-AZURE-01').Status |
            Should -Be 'Healthy'

        $azureMissing = Get-Content `
            -LiteralPath (Join-Path $azureMissingRoot 'normalized/1.0.0/triage.json') `
            -Raw | ConvertFrom-Json -AsHashtable
        ($azureMissing.Decisions | Where-Object ServerId -eq 'SYN-AZURE-01').Status |
            Should -Be 'Incomplete'
        ($azureMissing.Decisions | Where-Object ServerId -eq 'SYN-ONPREM-01').EvidenceComplete |
            Should -BeTrue
        ($azureMissing.Decisions | Where-Object ServerId -eq 'SYN-ONPREM-01').Status |
            Should -Be 'Healthy'
    }

    It 'rejects missing, unknown, and whitespace server ownership in rule results' {
        $root = Join-Path $TestDrive 'IsolationServerOwnership'
        & (Join-Path $script:repositoryRoot 'tools/New-SyntheticEvidence.ps1') -OutputRoot $root
        Invoke-SsasHealthBaseline -PackageRoot $root -RulesPath $script:rulesPath | Out-Null
        $ruleResultsPath = Join-Path $root 'normalized/1.0.0/rule-results.json'
        $original = Get-Content -LiteralPath $ruleResultsPath -Raw
        foreach ($case in @(
                @{ Name = 'missing'; Change = { param($Result) $Result.Remove('ServerId') } },
                @{ Name = 'whitespace'; Change = { param($Result) $Result.ServerId = ' ' } },
                @{ Name = 'unknown'; Change = { param($Result) $Result.ServerId = 'SYN-UNKNOWN-01' } }
            )) {
            $document = $original | ConvertFrom-Json -AsHashtable
            & $case.Change $document.Results[0]
            $document | ConvertTo-Json -Depth 50 | Set-Content -LiteralPath $ruleResultsPath -Encoding utf8
            if ($case.Name -eq 'unknown') {
                { Get-SsasHealthTriageStatus `
                        -CompletenessPath (Join-Path $root 'normalized/1.0.0/completeness.json') `
                        -RuleResultsPath $ruleResultsPath } | Should -Throw '*unknown server*'
            }
            else {
                { Get-SsasHealthTriageStatus `
                        -CompletenessPath (Join-Path $root 'normalized/1.0.0/completeness.json') `
                        -RuleResultsPath $ruleResultsPath } | Should -Throw '*Rule results do not match their schema*'
            }
        }
    }

    It 'requires explicit empty-evidence semantics and rejects mixed, unknown, and cross-server IDs' {
        $root = Join-Path $TestDrive 'IsolationEvidenceAssociation'
        & (Join-Path $script:repositoryRoot 'tools/New-SyntheticEvidence.ps1') -OutputRoot $root
        Invoke-SsasHealthBaseline -PackageRoot $root -RulesPath $script:rulesPath | Out-Null
        $normalized = Join-Path $root 'normalized/1.0.0'
        $ruleResultsPath = Join-Path $normalized 'rule-results.json'
        $original = Get-Content -LiteralPath $ruleResultsPath -Raw
        $canonical = Get-Content -LiteralPath (Join-Path $normalized 'canonical-evidence.json') -Raw |
            ConvertFrom-Json -AsHashtable
        $onPremEvidence = @(
            $canonical.Evidence | Where-Object ServerId -eq 'SYN-ONPREM-01' | ForEach-Object EvidenceId
        )
        $azureEvidence = @(
            $canonical.Evidence | Where-Object ServerId -eq 'SYN-AZURE-01' | ForEach-Object EvidenceId
        )

        $document = $original | ConvertFrom-Json -AsHashtable
        $azureResult = $document.Results | Where-Object ServerId -eq 'SYN-AZURE-01' | Select-Object -First 1
        $azureResult.EvidenceAssociation = 'ServerBoundMissingEvidence'
        $document | ConvertTo-Json -Depth 50 | Set-Content -LiteralPath $ruleResultsPath -Encoding utf8
        { Get-SsasHealthTriageStatus `
                -CompletenessPath (Join-Path $normalized 'completeness.json') `
                -RuleResultsPath $ruleResultsPath } | Should -Throw '*invalid empty-evidence semantics*'

        foreach ($ids in @(
                @($azureEvidence[0], $onPremEvidence[0]),
                @('ev-unknown0000000000000'),
                @($azureEvidence[0], $azureEvidence[0])
            )) {
            $document = $original | ConvertFrom-Json -AsHashtable
            $azureResult = $document.Results | Where-Object ServerId -eq 'SYN-AZURE-01' | Select-Object -First 1
            $azureResult.EvidenceIds = @($ids)
            $document | ConvertTo-Json -Depth 50 | Set-Content -LiteralPath $ruleResultsPath -Encoding utf8
            { Get-SsasHealthTriageStatus `
                    -CompletenessPath (Join-Path $normalized 'completeness.json') `
                    -RuleResultsPath $ruleResultsPath } | Should -Throw
        }
    }
}
