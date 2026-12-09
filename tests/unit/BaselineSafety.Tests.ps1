BeforeAll {
    $script:repositoryRoot = (Resolve-Path (Join-Path $PSScriptRoot '../..')).Path
    $script:runner = Join-Path $script:repositoryRoot 'tools/Invoke-SsasHealthBaseline.ps1'
    $script:publicRoot = Join-Path $script:repositoryRoot 'src/SSAS.HealthCheck/Public'
    Import-Module (Join-Path $script:repositoryRoot 'src/SSAS.HealthCheck/SSAS.HealthCheck.psd1') -Force
}

# Phase 0 – requirement traceability: TA-02 (runner defect), R21-01/R21-02 (read-only baseline, explicit approval).
Describe 'Offline baseline runner' {
    It 'declares RulesPath as optional with a default (TA-02)' {
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($script:runner, [ref]$null, [ref]$null)
        $parameter = $ast.ParamBlock.Parameters | Where-Object { $_.Name.VariablePath.UserPath -eq 'RulesPath' }
        $parameter.DefaultValue | Should -Not -BeNullOrEmpty
        $mandatory = @($parameter.Attributes | Where-Object { $_.TypeName.Name -eq 'Parameter' } |
                ForEach-Object NamedArguments | Where-Object { $_.ArgumentName -eq 'Mandatory' })
        $mandatory.Count | Should -Be 0
    }

    It 'runs without -RulesPath using the shipped baseline rules (TA-02)' {
        $package = Join-Path $TestDrive 'RunnerDefault'
        & (Join-Path $script:repositoryRoot 'tools/New-SyntheticEvidence.ps1') -OutputRoot $package | Out-Null
        $pwsh = (Get-Process -Id $PID).Path
        $null = & $pwsh -NoProfile -NonInteractive -File $script:runner -PackageRoot $package 2>&1
        $LASTEXITCODE | Should -Be 0
        Test-Path -LiteralPath (Join-Path $package 'normalized/1.0.0/triage.json') | Should -BeTrue
    }
}

Describe 'Baseline collection is read-only unless explicitly approved' {
    BeforeAll {
        $script:mutating = @(
            'Get-SsasHealthWindowsDeepDivePerfMonEvidence'
            'Get-SsasHealthSSASXEventEvidence'
            'Get-SsasHealthSqlServerXEventEvidence'
        )
        $script:readOnly = @(
            'Get-SsasHealthSSASDmvEvidence'
            'Get-SsasHealthSSASConfigEvidence'
            'Get-SsasHealthWindowsHostEvidence'
            'Get-SsasHealthWindowsPerfCounterEvidence'
            'Get-SsasHealthSqlAgentEvidence'
        )
        foreach ($name in @($script:mutating + $script:readOnly + 'Get-SsasHealthAzureVMEvidence')) {
            Mock -ModuleName SSAS.HealthCheck -CommandName $name -MockWith { [pscustomobject]@{ Status = 'Succeeded' } }
        }
    }

    It 'does not call any mutating collector when no approval switch is supplied (R21-01)' {
        $output = Join-Path $TestDrive 'NoApproval'
        InModuleScope SSAS.HealthCheck -Parameters @{ Output = $output } {
            param($Output)
            Invoke-SsasHealthDirectCollectorSet -Server 'synthetic.invalid\TABULAR' -ComputerName 'synthetic.invalid' `
                -ServerId 'SYN-SAFE-01' -InstanceId 'instance-0001' -Platform OnPremises -RunId 'safety-001' `
                -OutputRoot $Output -SqlAgentServer 'synthetic.invalid' | Out-Null
        }
        foreach ($name in $script:mutating) {
            Should -Invoke -CommandName $name -ModuleName SSAS.HealthCheck -Times 0 -Exactly
        }
        foreach ($name in $script:readOnly) {
            Should -Invoke -CommandName $name -ModuleName SSAS.HealthCheck -Times 1 -Exactly
        }
    }

    It 'calls mutating collectors only for the approval that was supplied (R21-02)' {
        $output = Join-Path $TestDrive 'PerfMonApproved'
        InModuleScope SSAS.HealthCheck -Parameters @{ Output = $output } {
            param($Output)
            Invoke-SsasHealthDirectCollectorSet -Server 'synthetic.invalid\TABULAR' -ComputerName 'synthetic.invalid' `
                -ServerId 'SYN-SAFE-02' -InstanceId 'instance-0002' -Platform OnPremises -RunId 'safety-002' `
                -OutputRoot $Output -ApproveDeepDivePerfMon | Out-Null
        }
        Should -Invoke -CommandName 'Get-SsasHealthWindowsDeepDivePerfMonEvidence' -ModuleName SSAS.HealthCheck -Times 1 -Exactly
        Should -Invoke -CommandName 'Get-SsasHealthSSASXEventEvidence' -ModuleName SSAS.HealthCheck -Times 0 -Exactly
        Should -Invoke -CommandName 'Get-SsasHealthSqlServerXEventEvidence' -ModuleName SSAS.HealthCheck -Times 0 -Exactly
    }

    It 'requires an explicit approval switch on every resource-creating or sampling collector (R21-02)' {
        $approvalByCollector = @{
            'Get-SsasHealthWindowsDeepDivePerfMonEvidence' = 'ApproveDeepDive'
            'Get-SsasHealthSSASXEventEvidence' = 'ApproveXEventCapture'
            'Get-SsasHealthSqlServerXEventEvidence' = 'ApproveXEventCapture'
            'Get-SsasHealthSSASDmvSnapshotEvidence' = 'ApproveDeepDive'
            'Invoke-SsasHealthSSASXEventFileCapture' = 'ApproveXEventCapture'
            'Get-SsasHealthAzureVMEvidence' = 'ApproveAzureRead'
        }
        foreach ($name in $approvalByCollector.Keys) {
            # Inspect source rather than the (possibly mocked) command; some collectors are intentionally not exported.
            $path = Join-Path $script:publicRoot "$name.ps1"
            $ast = [System.Management.Automation.Language.Parser]::ParseFile($path, [ref]$null, [ref]$null)
            $function = $ast.Find({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $name }, $false)
            $parameter = $function.Body.ParamBlock.Parameters |
                Where-Object { $_.Name.VariablePath.UserPath -eq $approvalByCollector[$name] }
            $parameter | Should -Not -BeNullOrEmpty -Because "$name must expose $($approvalByCollector[$name])"
            $parameter.StaticType.Name | Should -Be 'SwitchParameter'
            $function.Body.ParamBlock.Attributes.Extent.Text -join ' ' |
                Should -Match "ConfirmImpact = 'High'" -Because "$name must confirm at High impact"
        }
    }
}
