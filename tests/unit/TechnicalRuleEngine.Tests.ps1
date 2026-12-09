BeforeAll {
    $script:root = (Resolve-Path (Join-Path $PSScriptRoot '../..')).Path
    Import-Module (Join-Path $script:root 'src/SSAS.HealthCheck/SSAS.HealthCheck.psd1') -Force
    $script:module = Get-Module SSAS.HealthCheck
    $script:rules = Join-Path $script:root 'config/rules/baseline.json'
    function New-TechnicalPackage {
        $path = Join-Path $TestDrive "technical-$([guid]::NewGuid().ToString('N'))"
        $null = & (Join-Path $script:root 'tools/New-SyntheticEvidence.ps1') -OutputRoot $path
        $path
    }
    function New-TechnicalRule([string] $Operator, $Value, [string] $Field = 'Attributes.Value') {
        [ordered]@{
            RuleId = 'TECH-001'; Operator = $Operator; Entity = 'PerformanceSample'; Field = $Field
            Value = $Value; Aggregate = 'All'; Applicability = 'Always'
        }
    }
}

Describe 'Typed rule engine' {
    It 'implements exact comparison, set, missing, ratio and threshold operators at boundaries' {
        $cases = @(
            @{ Op = 'Equals'; Expected = 10; Values = @(10); Result = $true }
            @{ Op = 'NotEquals'; Expected = 11; Values = @(10); Result = $true }
            @{ Op = 'GreaterThan'; Expected = 10; Values = @(10); Result = $false }
            @{ Op = 'GreaterThanOrEqual'; Expected = 10; Values = @(10); Result = $true }
            @{ Op = 'LessThan'; Expected = 11; Values = @(10); Result = $true }
            @{ Op = 'LessThanOrEqual'; Expected = 10; Values = @(10); Result = $true }
            @{ Op = 'Between'; Expected = @(10, 20); Values = @(10, 20); Result = $true }
            @{ Op = 'In'; Expected = @(10, 20); Values = @(20); Result = $true }
            @{ Op = 'NotIn'; Expected = @(10, 20); Values = @(30); Result = $true }
            @{ Op = 'ThresholdGreaterThanOrEqual'; Expected = 10; Values = @(10); Result = $true }
        )
        foreach ($case in $cases) {
            & $script:module {
                param($operator, $expected, $values, $wanted)
                foreach ($value in $values) {
                    (Test-SsasHealthTypedComparison -Operator $operator -Observed $value -Expected $expected) |
                        Should -Be $wanted -Because $operator
                }
            } $case.Op $case.Expected $case.Values $case.Result
        }
        & $script:module {
            Test-SsasHealthTypedComparison -Operator Missing -Observed $null -Expected $null | Should -BeTrue
            Test-SsasHealthTypedComparison -Operator Exists -Observed 0 -Expected $null | Should -BeTrue
        }
    }

    It 'rejects unapproved canonical field paths' {
        $entitySet = [pscustomobject]@{ PerformanceSample = @() }
        $rule = New-TechnicalRule Equals 1 'Attributes.ArbitraryScript'
        & $script:module {
            param($rule, $set)
            { Invoke-SsasHealthTypedRule -Rule $rule -EntitySet $set `
                -Server ([pscustomobject]@{ ServerId = 'SYN-01'; Platform = 'OnPremises' }) `
                -EntitySetsByServer @{ 'SYN-01' = $set } `
                -FieldCatalog (Get-SsasHealthCanonicalRuleFieldCatalog) } | Should -Throw '*unapproved*'
        } $rule $entitySet
    }

    It 'distinguishes missing evidence and unsupported applicability from failures' {
        $empty = [pscustomobject]@{ PerformanceSample = @() }
        $rule = New-TechnicalRule GreaterThanOrEqual 1
        $result = & $script:module {
            param($rule, $set)
            Invoke-SsasHealthTypedRule -Rule $rule -EntitySet $set `
                -Server ([pscustomobject]@{ ServerId = 'SYN-01'; Platform = 'OnPremises' }) `
                -EntitySetsByServer @{ 'SYN-01' = $set } `
                -FieldCatalog (Get-SsasHealthCanonicalRuleFieldCatalog)
        } $rule $empty
        $result.AssessmentStatus | Should -BeExactly 'MissingEvidence'
        $result.Passed | Should -BeNullOrEmpty
        $rule.Applicability = 'Platform'
        $rule.Platforms = @('AzureVM')
        $notApplicable = & $script:module {
            param($rule, $set)
            Invoke-SsasHealthTypedRule -Rule $rule -EntitySet $set `
                -Server ([pscustomobject]@{ ServerId = 'SYN-01'; Platform = 'OnPremises' }) `
                -EntitySetsByServer @{ 'SYN-01' = $set } `
                -FieldCatalog (Get-SsasHealthCanonicalRuleFieldCatalog)
        } $rule $empty
        $notApplicable.AssessmentStatus | Should -BeExactly 'NotApplicable'
    }

    It 'evaluates ratios and estate peers without comparing missing values' {
        $catalog = & $script:module { Get-SsasHealthCanonicalRuleFieldCatalog }
        $entity = {
            param($ServerId, $Value)
            [pscustomobject]@{
                ServerId = $ServerId; CollectionStatus = 'Succeeded'; EvidenceIds = @('ev-0123456789abcdef0123'); Attributes = [pscustomobject]@{
                    Value = $Value; CounterId = 'processor-total'
                }
            }
        }
        $sets = @{
            A = [pscustomobject]@{ PerformanceSample = @(& $entity A 100) }
            B = [pscustomobject]@{ PerformanceSample = @(& $entity B 10) }
            C = [pscustomobject]@{ PerformanceSample = @(& $entity C 20) }
        }
        $ratioRule = New-TechnicalRule RatioLessThan 5 'Attributes.Value'
        $ratioRule.DenominatorField = 'Attributes.Value'
        $ratio = & $script:module {
            param($rule, $sets, $catalog)
            Invoke-SsasHealthTypedRule -Rule $rule -EntitySet $sets.A `
                -Server ([pscustomobject]@{ ServerId = 'A'; Platform = 'OnPremises' }) `
                -EntitySetsByServer $sets -FieldCatalog $catalog
        } $ratioRule $sets $catalog
        $ratio.Passed | Should -BeTrue

        $peerRule = New-TechnicalRule PeerGreaterThanRatio 4 'Attributes.Value'
        $peerRule.Applicability = 'PeerGroup'
        $peerRule.MinimumPeers = 2
        $peer = & $script:module {
            param($rule, $sets, $catalog)
            Invoke-SsasHealthTypedRule -Rule $rule -EntitySet $sets.A `
                -Server ([pscustomobject]@{ ServerId = 'A'; Platform = 'OnPremises' }) `
                -EntitySetsByServer $sets -FieldCatalog $catalog
        } $peerRule $sets $catalog
        $peer.Passed | Should -BeTrue
        [Math]::Abs([decimal]$peer.Observed - [decimal](20 / 3)) | Should -BeLessThan 0.000000000001
    }
}

Describe 'Technical assessment integration' {
    It 'evaluates canonical configuration and model values and produces traceable findings' {
        $package = New-TechnicalPackage
        $canonical = ConvertTo-SsasHealthCanonicalEvidence -PackageRoot $package
        $evaluation = Invoke-SsasHealthRuleEvaluation -CanonicalPath $canonical.OutputPath -RulesPath $script:rules
        $results = Get-Content -Raw $evaluation.OutputPath | ConvertFrom-Json
        $technical = @($results.Results | Where-Object RuleId -in @('CONFIG-LOGICAL-PROCESSORS', 'MODEL-DEFAULT-MODE'))
        $technical.Count | Should -Be 4
        @($technical | Where-Object AssessmentStatus -eq Evaluated).Count | Should -Be 4
        @($technical | Where-Object { -not $_.Passed }).Count | Should -Be 0
        $advisories = & $script:module {
            param($canonicalPath, $resultsPath, $rulesPath)
            New-SsasHealthAssessmentAdvisory -CanonicalPath $canonicalPath -RuleResultsPath $resultsPath -RulesPath $rulesPath -Confirm:$false
        } $canonical.OutputPath $evaluation.OutputPath $script:rules
        $advisories.Status | Should -BeExactly 'Succeeded'
    }

    It 'never reports a Healthy assessment when technical evidence is missing' {
        $complete = [pscustomobject]@{ ServerId = 'SYN-01'; InstanceId = 'instance-0001'; Status = 'Complete'; EvidenceIds = @('ev-a') }
        $technicalMissing = [pscustomobject]@{
            Passed = $null; AssessmentStatus = 'MissingEvidence'; Applicability = 'Applicable'
            RuleClass = 'Documented'; Severity = 'Medium'; Hypothesis = $false; HardTrigger = $false
            EvidenceGap = 'None'; RuleId = 'TECH-MISSING'; ReasonCode = 'RuleEvidenceMissing'
        }
        $decision = & $script:module {
            param($completeness, $rules)
            Get-SsasHealthTriageDecision -Completeness $completeness -RuleResults @($rules)
        } $complete $technicalMissing
        $decision.AssessmentOutcome | Should -BeExactly 'Incomplete'
        $decision.AssessmentComplete | Should -BeFalse
        $decision.ReasonCodes | Should -Contain 'TechnicalRuleEvidenceMissing'
    }
}
