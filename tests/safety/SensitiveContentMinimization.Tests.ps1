BeforeAll {
    $modulePath = Join-Path $PSScriptRoot '../../src/SSAS.HealthCheck/SSAS.HealthCheck.psd1'
    Import-Module $modulePath -Force
    $script:privacyModule = Get-Module SSAS.HealthCheck
}

Describe 'Evidence privacy policy and minimization' {
    It 'requires a documented decision for every DMV rowset field' {
        $check = {
            $bundle = Get-SsasHealthPrivacyPolicy
            foreach ($rowset in $bundle.Allowlists.Rowsets) {
                $fields = @($rowset.AllowedFields)
                $justified = @($rowset.FieldJustifications.Keys)
                $fields.Count | Should -Be $justified.Count
                @($rowset.ReportFields).Count | Should -Be 0
                @($rowset.LogFields).Count | Should -Be 0
                if ($fields.Count -eq 0) {
                    [string]::IsNullOrWhiteSpace([string]$rowset.ExclusionReason) | Should -BeFalse
                }
            }
        }
        & $script:privacyModule $check
    }

    It 'detects synthetic credential, identity, network, path, and query canaries by ID' {
        $canaries = @(
            @{ Id = 'PrivateKeyBlock'; Text = ('-----BEGIN ' + 'PRIVATE KEY-----synthetic-material-----END PRIVATE KEY-----') },
            @{ Id = 'BearerToken'; Text = 'Bearer synthetic.token.value' },
            @{ Id = 'JwtLike'; Text = 'eyJhbGciOiJ.eyJzdWIiOi.sigsynthetic' },
            @{ Id = 'ConnectionString'; Text = 'Data Source=synthetic-db;Password=synthetic-secret' },
            @{ Id = 'CredentialAssignment'; Text = 'client_secret=synthetic-secret' },
            @{ Id = 'CredentialAssignment'; Text = 'api_key=synthetic-api-key' },
            @{ Id = 'SasToken'; Text = '?sv=2026-01&sig=synthetic-signature' },
            @{ Id = 'CredentialUrl'; Text = 'https://synthetic-user:synthetic-pass@example.invalid' },
            @{ Id = 'EmailAddress'; Text = 'synthetic.operator@example.invalid' },
            @{ Id = 'Ipv4Address'; Text = '203.0.113.14' },
            @{ Id = 'Ipv6Address'; Text = '2001:db8::1' },
            @{ Id = 'UncPath'; Text = '\\synthetic-host\private-share' },
            @{ Id = 'SensitiveQueryCanary'; Text = 'SYNTHETIC_QUERY_CANARY' },
            @{ Id = 'SensitiveQueryCanary'; Text = 'SYNTHETIC_COMMAND_CANARY' },
            @{ Id = 'SensitiveHostnameCanary'; Text = 'SYNTHETIC_CUSTOMER_HOST_CANARY' },
            @{ Id = 'SensitiveCustomerNameCanary'; Text = 'SYNTHETIC_CUSTOMER_NAME_CANARY' }
        )
        $check = {
            param($Canaries)
            $policy = (Get-SsasHealthPrivacyPolicy).Policy
            foreach ($canary in $Canaries) {
                $detections = @(Get-SsasHealthPrivacyDetection -Text $canary.Text -Policy $policy)
                $detections.DetectorId | Should -Contain $canary.Id
            }
        }
        & $script:privacyModule $check $canaries
    }

    It 'reports safe detector and nested field context without echoing matched text' {
        $path = Join-Path $TestDrive 'nested-canary.json'
        $canary = 'SYNTHETIC_QUERY_CANARY'
        [ordered]@{ Parent = @(@{ Message = $canary }) } |
            ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $path -Encoding utf8
        $validate = {
            param($Path)
            Assert-SsasHealthPrivacyEvidence -Path $Path -RelativePath 'normalized/nested-canary.json'
        }
        $failure = $null
        try {
            & $script:privacyModule $validate $path
            throw 'Expected privacy validation to reject the synthetic canary.'
        }
        catch {
            $failure = $_.Exception.Message
        }

        $failure | Should -Match 'SensitiveQueryCanary'
        $failure | Should -Match '\$\.Parent\[0\]\.Message'
        $failure | Should -Not -Match ([regex]::Escape($canary))
    }

    It 'rejects canaries in artifact names without echoing the sensitive path' {
        $path = Join-Path $TestDrive 'path-canary.json'
        '{}' | Set-Content -LiteralPath $path -Encoding utf8
        $relativePath = 'runs/run-synthetic-001/server-synthetic-001/host/SYNTHETIC_CUSTOMER_HOST_CANARY.json'
        $validate = {
            param($Path, $RelativePath)
            Assert-SsasHealthPrivacyEvidence -Path $Path -RelativePath $RelativePath
        }
        $failure = $null
        try {
            & $script:privacyModule $validate $path $relativePath
            throw 'Expected privacy validation to reject the synthetic path canary.'
        }
        catch {
            $failure = $_.Exception.Message
        }

        $failure | Should -Match 'SensitiveHostnameCanary'
        $failure | Should -Match 'identifying artifact path'
        $failure | Should -Not -Match 'SYNTHETIC_CUSTOMER_HOST_CANARY'
    }

    It 'rejects unknown DMV rowsets and unsupported raw evidence types' {
        $path = Join-Path $TestDrive 'unknown-evidence.txt'
        '<root />' | Set-Content -LiteralPath $path -Encoding utf8
        $validate = {
            param($Path, $RelativePath)
            Assert-SsasHealthPrivacyEvidence -Path $Path -RelativePath $RelativePath
        }

        { & $script:privacyModule $validate $path 'runs/run-synthetic-001/server-synthetic-001/ssas/dmv/UNAPPROVED_ROWSET.xml' } |
            Should -Throw '*allowlist*'
        { & $script:privacyModule $validate $path 'runs/run-synthetic-001/server-synthetic-001/host/extra-evidence.txt' } |
            Should -Throw '*unsupported evidence type*'
    }

    It 'rejects unapproved fields and nested XML in offline DMV evidence' {
        $dmvPath = Join-Path $TestDrive 'runs/run-synthetic-002/server-synthetic-002/ssas/dmv'
        $catalogPath = Join-Path $dmvPath 'catalog-0001'
        $null = New-Item -ItemType Directory -Path $catalogPath -Force
        $path = Join-Path $catalogPath 'TMSCHEMA_MODEL.xml'
        $status = [ordered]@{
            CollectorName = 'Get-SsasHealthSSASDmvEvidence'
            CollectorVersion = '0.1.0'
            SchemaVersion = '1.1.0'
            RunId = 'run-synthetic-002'
            ServerId = 'server-synthetic-002'
            InstanceId = 'instance-0001'
            CollectionMode = 'Direct'
            Status = 'Succeeded'
            CollectedAtUtc = '2026-01-15T12:00:00Z'
            Rowsets = @(
                [ordered]@{
                    Rowset = 'TMSCHEMA_MODEL'
                    CatalogId = 'catalog-0001'
                    Required = $false
                    Status = 'Succeeded'
                    RowCount = 1
                    EvidenceId = $null
                    Sha256 = $null
                    RedactionState = 'Checked'
                    ExcludedFieldCount = 0
                    RedactedFieldCount = 0
                    ErrorCode = $null
                    ErrorMessage = $null
                    SourceCommandId = 'DMV-TMSCHEMA_MODEL-v1'
                }
            )
        }
        $status | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath (Join-Path $dmvPath 'collector-status.json') -Encoding utf8
        $validate = {
            param($Path)
            Assert-SsasHealthPrivacyEvidence -Path $Path `
                -RelativePath 'runs/run-synthetic-002/server-synthetic-002/ssas/dmv/catalog-0001/TMSCHEMA_MODEL.xml'
        }

        '<root><row><DefaultMode>Import</DefaultMode><UnapprovedField>synthetic</UnapprovedField></row></root>' |
            Set-Content -LiteralPath $path -Encoding utf8
        { & $script:privacyModule $validate $path } | Should -Throw '*unapproved field*'

        '<root><row><DefaultMode><Nested>Import</Nested></DefaultMode></row></root>' |
            Set-Content -LiteralPath $path -Encoding utf8
        { & $script:privacyModule $validate $path } | Should -Throw '*unapproved XML structure*'
    }
}
