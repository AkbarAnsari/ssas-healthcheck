BeforeAll {
    $script:root = (Resolve-Path (Join-Path $PSScriptRoot '../..')).Path
    Import-Module (Join-Path $script:root 'src/SSAS.HealthCheck/SSAS.HealthCheck.psd1') -Force
    $script:module = Get-Module SSAS.HealthCheck
    $script:catalog = Join-Path $script:root 'activities/catalog.json'
    $script:rules = Join-Path $script:root 'config/rules/baseline.json'

    function Read-TestWorkflowPlan($Activities, $Catalog = $script:catalog) {
        $path = Join-Path $TestDrive 'test.workflow.json'
        @{ SchemaVersion = '1.0.0'; WorkflowName = 'BaselineAssessment'; Activities = $Activities } |
            ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $path
        & $script:module { param($p, $c) Read-SsasHealthWorkflowPlan -Path $p -CatalogPath $c } $path $Catalog
    }
}

Describe 'Declarative workflow planning' {
    It 'resolves a shared dependency once and before its dependents' {
        $plan = Read-TestWorkflowPlan @(
            @{ Id = 'C'; Uses = 'Activity.AssessOffline'; DependsOn = @('A', 'B') }
            @{ Id = 'B'; Uses = 'Activity.AssessOffline'; DependsOn = @('A') }
            @{ Id = 'A'; Uses = 'Activity.AssessOffline' }
        )
        ($plan.Activities.Id -join ',') | Should -BeExactly 'A,B,C'
    }

    It 'reports the invalid dependency path for <dependency>' -ForEach @(
        @{ dependency = 'A'; expected = '*A -> B -> A*' }
        @{ dependency = 'Missing'; expected = '*A -> B -> Missing*' }
    ) {
        { Read-TestWorkflowPlan @(
                @{ Id = 'A'; Uses = 'Activity.AssessOffline'; DependsOn = @('B') }
                @{ Id = 'B'; Uses = 'Activity.AssessOffline'; DependsOn = @($dependency) }
            ) } | Should -Throw $expected
    }

    It 'rejects unknown fields, nonallowlisted activities, and duplicate IDs' {
        { Read-TestWorkflowPlan @(@{ Id = 'A'; Uses = 'Activity.AssessOffline'; ScriptBlock = 'throw 1' }) } | Should -Throw
        { Read-TestWorkflowPlan @(@{ Id = 'A'; Uses = 'Get-ChildItem' }) } | Should -Throw '*unknown catalog entry*'
        $duplicate = @{ Id = 'A'; Uses = 'Activity.AssessOffline' }
        { Read-TestWorkflowPlan @($duplicate, $duplicate) } | Should -Throw '*Duplicate activity ID*'
        $catalog = Join-Path $TestDrive 'invalid-catalog.json'
        '{"SchemaVersion":"1.0.0","Activities":["Get-ChildItem"]}' | Set-Content -LiteralPath $catalog
        { Read-TestWorkflowPlan @(@{ Id = 'A'; Uses = 'Get-ChildItem' }) -Catalog $catalog } | Should -Throw '*no installed handler*'
    }
}

Describe 'Tracked baseline workflow' {
    It 'matches the legacy offline canonical output and records a queryable job' {
        $package = Join-Path $TestDrive 'offline'
        $operations = Join-Path $TestDrive 'operations'
        & (Join-Path $script:root 'tools/New-SyntheticEvidence.ps1') -OutputRoot $package
        $legacy = Invoke-SsasHealthBaseline -PackageRoot $package -RulesPath $script:rules
        $canonicalHash = (Get-FileHash -LiteralPath $legacy.CanonicalEvidence.OutputPath).Hash
        $result = Invoke-SsasHealthWorkflow -WorkflowName BaselineAssessment.Offline -PackageRoot $package `
            -RulesPath $script:rules -OperationalOutputRoot $operations -Confirm:$false
        (Get-FileHash -LiteralPath $result.Result.CanonicalEvidence.OutputPath).Hash | Should -BeExactly $canonicalHash
        $result.Result.Status | Should -BeExactly $legacy.Status
        $result.State | Should -BeIn @('Completed', 'CompletedWithWarnings')
        $job = Get-SsasHealthJob -OperationalOutputRoot $operations -JobId $result.JobId
        $job.State | Should -BeExactly $result.State
        $executionAttempt = @($job.Workflows[0].Attempts | Where-Object Root)[-1]
        $executionAttempt.Root.Children[0].OperationCode | Should -BeExactly 'Activity.Execute'
        $executionAttempt.Root.Children[0].Children[0].OperationCode | Should -BeExactly 'Assess.Package'
    }

    It 'creates no job or evidence directory under WhatIf' {
        $operations = Join-Path $TestDrive 'preview-operations'
        $package = Join-Path $TestDrive 'preview-package'
        Invoke-SsasHealthWorkflow -WorkflowName BaselineAssessment -PackageRoot $package `
            -RulesPath $script:rules -OperationalOutputRoot $operations -InventoryPath 'synthetic.csv' -RunId 'preview' -WhatIf
        Test-Path -LiteralPath $operations | Should -BeFalse
        Test-Path -LiteralPath $package | Should -BeFalse
    }

    It 'journals a failed job and preserves the baseline error' {
        $operations = Join-Path $TestDrive 'failed-operations'
        { Invoke-SsasHealthWorkflow -WorkflowName BaselineAssessment.Offline -PackageRoot (Join-Path $TestDrive 'missing') `
                -RulesPath $script:rules -OperationalOutputRoot $operations -Confirm:$false } | Should -Throw
        $jobs = @(Get-SsasHealthJob -OperationalOutputRoot $operations -List)
        $jobs.Count | Should -Be 1
        $jobs[0].State | Should -BeExactly 'Failed'
    }
}
