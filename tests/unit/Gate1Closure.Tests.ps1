BeforeAll {
    $script:repositoryRoot = Join-Path $PSScriptRoot '../..'
}

Describe 'Gate 1 closure validation assets' {
    It 'has a unique schema-valid requirement registry' {
        $registryPath = Join-Path $script:repositoryRoot 'config/closure/gate1-requirements.json'
        $schemaPath = Join-Path $script:repositoryRoot 'schemas/closure/requirement-registry.schema.json'
        Test-Json -LiteralPath $registryPath -SchemaFile $schemaPath | Should -BeTrue
        $requirements = Get-Content -LiteralPath $registryPath -Raw | ConvertFrom-Json -AsHashtable
        $ids = @($requirements.Requirements | ForEach-Object RequirementId)
        $ids.Count | Should -Be @($ids | Sort-Object -Unique).Count
    }

    It 'generates the same audit twice from the same registry' {
        $first = Join-Path $TestDrive 'audit-a.md'
        $second = Join-Path $TestDrive 'audit-b.md'
        & (Join-Path $script:repositoryRoot 'tools/New-Gate1CoverageAudit.ps1') -OutputPath $first
        & (Join-Path $script:repositoryRoot 'tools/New-Gate1CoverageAudit.ps1') -OutputPath $second
        (Get-Content -LiteralPath $first -Raw) | Should -BeExactly (Get-Content -LiteralPath $second -Raw)
        $audit = Get-Content -LiteralPath $first -Raw
        $summaryLine = @($audit -split "`r?`n" | Where-Object { $_ -match '^\| [0-9]+ \| [0-9]+ \|' })[0]
        $summaryLine | Should -Not -BeNullOrEmpty
        $values = @($summaryLine -split '\|' | ForEach-Object Trim | Where-Object { $_ -match '^[0-9]+$' })
        $values.Count | Should -Be 6
        @(
            [int]$values[1],
            [int]$values[2],
            [int]$values[3],
            [int]$values[4],
            [int]$values[5]
        ) | Measure-Object -Sum | Select-Object -ExpandProperty Sum |
            Should -Be ([int]$values[0])
    }

    It 'uses immutable actions and no suppressed required checks' {
        $workflow = Get-Content -LiteralPath (Join-Path $script:repositoryRoot '.github/workflows/ci.yml') -Raw
        $workflow | Should -Match 'actions/checkout@[0-9a-f]{40}'
        $workflow | Should -Match 'actions/upload-artifact@[0-9a-f]{40}'
        $workflow | Should -Not -Match 'continue-on-error'
        $workflow | Should -Match 'Invoke-Gate1Validation\.ps1'
        $workflow | Should -Match 'if-no-files-found: error'
    }
}
