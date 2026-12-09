BeforeAll {
    $modulePath = Join-Path $PSScriptRoot '../../src/SSAS.HealthCheck/SSAS.HealthCheck.psd1'
    Import-Module $modulePath -Force
}

Describe 'SSAS DMV WhatIf behavior' {
    It 'avoids endpoint calls and evidence or execution-log writes' {
        $outputRoot = Join-Path $TestDrive 'package'
        $operationalOutputRoot = Join-Path $TestDrive 'operations'

        $result = Get-SsasHealthSSASDmvEvidence `
            -Server 'ssas-whatif.invalid' `
            -ServerId 'SYN-WHATIF-01' `
            -InstanceId 'SYN-WHATIF-01\TABULAR' `
            -RunId 'whatif-001' `
            -OutputRoot $outputRoot `
            -OperationalOutputRoot $operationalOutputRoot `
            -WhatIf

        $result.Status | Should -Be 'NotCollected'
        $result.Rowsets | Should -BeNullOrEmpty
        Test-Path -LiteralPath $outputRoot | Should -BeFalse
        Test-Path -LiteralPath $operationalOutputRoot | Should -BeFalse
    }
}
