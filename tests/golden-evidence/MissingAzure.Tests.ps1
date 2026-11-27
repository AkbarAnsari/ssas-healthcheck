BeforeAll {
    $script:repositoryRoot = Join-Path $PSScriptRoot '../..'
    Import-Module (Join-Path $script:repositoryRoot 'src/ABFRL.SSAS.HealthCheck/ABFRL.SSAS.HealthCheck.psd1') -Force
    $script:expected = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'missing-azure.expected.json') -Raw | ConvertFrom-Json
}

Describe 'Synthetic golden evidence' {
    It 'keeps the expected missing Azure evidence incomplete rather than healthy' {
        $root = Join-Path $TestDrive 'GoldenMissingAzure'
        & (Join-Path $script:repositoryRoot 'tools/New-SyntheticEvidence.ps1') -OutputRoot $root -OmitAzureEvidence
        $result = Invoke-ABFRLBaseline -PackageRoot $root -RulesPath (Join-Path $script:repositoryRoot 'config/rules/baseline.json')
        $triage = Get-Content -LiteralPath (Join-Path $root 'normalized/1.0.0/triage.json') -Raw | ConvertFrom-Json
        $completeness = Get-Content -LiteralPath (Join-Path $root 'normalized/1.0.0/completeness.json') -Raw | ConvertFrom-Json
        $decision = $triage.Decisions | Where-Object ServerId -eq $script:expected.AzureServerId
        $server = $completeness.Servers | Where-Object ServerId -eq $script:expected.AzureServerId
        $result.RunId | Should -Be $script:expected.RunId
        $result.Completeness | Should -Be $script:expected.Completeness
        $decision.Status | Should -Be $script:expected.AzureTriageStatus
        $decision.Score | Should -Be $script:expected.AzureScore
        $server.MissingKinds | Should -Contain $script:expected.MissingKind
    }
}
