BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '../../src/SSAS.HealthCheck/SSAS.HealthCheck.psd1') -Force
    $script:repositoryRoot = Join-Path $PSScriptRoot '../..'
    $script:logSchema = Join-Path $script:repositoryRoot 'schemas/raw/assessment-log.schema.json'
}

Describe 'Assessment JSONL logging' {
    It 'records schema-valid success and sanitized failure without modifying evidence' {
        $root = Join-Path $TestDrive 'LoggingEvidence'
        & (Join-Path $script:repositoryRoot 'tools/New-SyntheticEvidence.ps1') -OutputRoot $root
        $manifestPath = Join-Path $root 'manifest.json'
        $beforeHash = (Get-FileHash -LiteralPath $manifestPath -Algorithm SHA256).Hash
        $rules = Join-Path $script:repositoryRoot 'config/rules/baseline.json'
        $result = Invoke-SsasHealthBaseline -PackageRoot $root -RulesPath $rules
        $result.Status | Should -Be 'Succeeded'
        $sensitiveMarker = 'synthetic-private-rule-path'
        { Invoke-SsasHealthBaseline -PackageRoot $root -RulesPath (Join-Path $TestDrive $sensitiveMarker) } | Should -Throw
        $lines = @(Get-Content -LiteralPath (Join-Path $root 'logs/assessment.jsonl'))
        $lines.Count | Should -Be 4
        foreach ($line in $lines) {
            Test-Json -Json $line -SchemaFile $script:logSchema | Should -BeTrue
            $line | Should -Not -Match $sensitiveMarker
        }
        @($lines | ForEach-Object { (ConvertFrom-Json $_).Event }) |
            Should -Be @('BaselineStarted', 'BaselineCompleted', 'BaselineStarted', 'BaselineFailed')
        (Get-FileHash -LiteralPath $manifestPath -Algorithm SHA256).Hash | Should -Be $beforeHash
        { Import-SsasHealthOfflineEvidence -PackageRoot $root } | Should -Not -Throw
    }

    It 'rejects a non-file assessment log before running the baseline' {
        $root = Join-Path $TestDrive 'UnsafeLoggingEvidence'
        & (Join-Path $script:repositoryRoot 'tools/New-SyntheticEvidence.ps1') -OutputRoot $root
        $null = New-Item -ItemType Directory -Path (Join-Path $root 'logs/assessment.jsonl') -Force
        {
            Invoke-SsasHealthBaseline -PackageRoot $root -RulesPath (Join-Path $script:repositoryRoot 'config/rules/baseline.json')
        } | Should -Throw '*Assessment log must be a regular non-link file*'
        Test-Path -LiteralPath (Join-Path $root 'normalized/1.0.0/canonical-evidence.json') | Should -BeFalse
    }

    It 'logs failure rather than completion when generated outputs fail privacy validation' {
        $root = Join-Path $TestDrive 'PrivacyValidationLoggingEvidence'
        & (Join-Path $script:repositoryRoot 'tools/New-SyntheticEvidence.ps1') -OutputRoot $root
        Mock -CommandName Assert-SsasHealthPrivacyOutputTree -ModuleName SSAS.HealthCheck {
            throw [System.IO.InvalidDataException]::new('Synthetic privacy validation failure.')
        }

        {
            Invoke-SsasHealthBaseline -PackageRoot $root -RulesPath (Join-Path $script:repositoryRoot 'config/rules/baseline.json')
        } | Should -Throw '*Synthetic privacy validation failure*'
        $events = @(Get-Content -LiteralPath (Join-Path $root 'logs/assessment.jsonl') |
            ForEach-Object { (ConvertFrom-Json $_).Event })
        $events | Should -Be @('BaselineStarted', 'BaselineFailed')
    }

    It 'does not append to an incomplete JSONL record' {
        $root = Join-Path $TestDrive 'TruncatedLoggingEvidence'
        & (Join-Path $script:repositoryRoot 'tools/New-SyntheticEvidence.ps1') -OutputRoot $root
        $logs = Join-Path $root 'logs'
        $null = New-Item -ItemType Directory -Path $logs -Force
        $path = Join-Path $logs 'assessment.jsonl'
        [System.IO.File]::WriteAllText($path, '{"incomplete":')
        {
            Invoke-SsasHealthBaseline -PackageRoot $root -RulesPath (Join-Path $script:repositoryRoot 'config/rules/baseline.json')
        } | Should -Throw '*incomplete final JSONL record*'
        [System.IO.File]::ReadAllText($path) | Should -Be '{"incomplete":'
    }
}
