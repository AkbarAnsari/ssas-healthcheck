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

    Context 'Loading a curated privacy policy' {
        BeforeAll {
            function Get-IsolatedPrivacyPolicy {
                & $script:privacyModule {
                    $previousBundle = $script:SsasHealthPrivacyPolicyBundle
                    try {
                        $script:SsasHealthPrivacyPolicyBundle = $null
                        Get-SsasHealthPrivacyPolicy
                    }
                    finally {
                        $script:SsasHealthPrivacyPolicyBundle = $previousBundle
                    }
                }
            }
        }

        BeforeEach {
            $fixtureRoot = Join-Path $TestDrive 'curated-privacy'
            $fixtureSource = Join-Path $PSScriptRoot '..\..\config\privacy'
            $null = New-Item -ItemType Directory -Path $fixtureRoot -Force
            Copy-Item -LiteralPath (Join-Path $fixtureSource 'privacy-policy-v1.json'),
                (Join-Path $fixtureSource 'rowset-field-allowlists-v1.json') -Destination $fixtureRoot

            $curatedPolicyPath = Join-Path $fixtureRoot 'privacy-policy-v1.json'
            Mock -CommandName Join-Path -ModuleName SSAS.HealthCheck -ParameterFilter {
                $ChildPath -eq '../../../config/privacy/privacy-policy-v1.json'
            } -MockWith { $curatedPolicyPath }
        }

        It 'fails closed when the policy file is <State>' -ForEach @(
            @{ State = 'missing'; Content = $null; ErrorId = 'PathNotFound,Microsoft.PowerShell.Commands.TestJsonCommand' }
            @{ State = 'schema-invalid'; Content = '{}'; ErrorId = 'InvalidJsonAgainstSchema*,Microsoft.PowerShell.Commands.TestJsonCommand' }
        ) {
            if ($null -eq $Content) {
                Remove-Item -LiteralPath $curatedPolicyPath
            }
            else {
                Set-Content -LiteralPath $curatedPolicyPath -Value $Content -Encoding utf8
            }

            { Get-IsolatedPrivacyPolicy } | Should -Throw -ErrorId $ErrorId
        }

        It 'rejects <Scenario> in otherwise schema-valid policy data' -ForEach @(
            @{
                Scenario = 'duplicate detector identifiers'
                File = 'privacy-policy-v1.json'
                Edit = { param($Document) $Document.ContentDetectors[1].Id = $Document.ContentDetectors[0].Id }
                Message = '*detector identifiers must be unique*'
            }
            @{
                Scenario = 'an invalid detector regular expression'
                File = 'privacy-policy-v1.json'
                Edit = { param($Document) $Document.ContentDetectors[0].Pattern = '[' }
                Message = '*invalid detector pattern*'
            }
            @{
                Scenario = 'a mismatched DMV allowlist version'
                File = 'rowset-field-allowlists-v1.json'
                Edit = { param($Document) $Document.PolicyVersion = '0.0.0' }
                Message = '*allowlist versions do not match*'
            }
            @{
                Scenario = 'a reviewed rowset replaced by an unknown rowset'
                File = 'rowset-field-allowlists-v1.json'
                Edit = { param($Document) $Document.Rowsets[0].Name = 'SYNTHETIC_UNREVIEWED_ROWSET' }
                Message = '*explicitly cover every reviewed DMV rowset*'
            }
            @{
                Scenario = 'an allowed field without a matching justification'
                File = 'rowset-field-allowlists-v1.json'
                Edit = {
                    param($Document)
                    $rowset = $Document.Rowsets | Where-Object Name -eq 'DISCOVER_PROPERTIES'
                    $rowset.FieldJustifications.SyntheticUnusedField = $rowset.FieldJustifications.Value
                    $rowset.FieldJustifications.Remove('Value')
                }
                Message = '*allowed DMV field needs a justification*'
            }
        ) {
            $path = Join-Path $fixtureRoot $File
            $document = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json -AsHashtable
            & $Edit $document
            $document | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $path -Encoding utf8

            { Get-IsolatedPrivacyPolicy } |
                Should -Throw -ExceptionType ([System.IO.InvalidDataException]) -ExpectedMessage $Message
        }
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

    It 'distinguishes a full IPv6 address from an ISO timestamp candidate' {
        $check = {
            param($Address, $Timestamp)
            $policy = (Get-SsasHealthPrivacyPolicy).Policy
            [pscustomobject]@{
                AddressDetectors = @(
                    Get-SsasHealthPrivacyDetection -Text $Address -Policy $policy
                ).DetectorId
                TimestampDetectors = @(
                    Get-SsasHealthPrivacyDetection -Text $Timestamp -Policy $policy
                ).DetectorId
            }
        }
        $results = & $script:privacyModule $check `
            '2001:0db8:0000:0000:0000:ff00:0042:8329' `
            '2026-12-04T21:45:21.419+05:30'

        $results.AddressDetectors | Should -Contain 'Ipv6Address'
        $results.TimestampDetectors | Should -Not -Contain 'Ipv6Address'
    }

    It 'accepts safe text and empty sensitive values in nested synthetic objects' {
        $result = & $script:privacyModule {
            $policy = (Get-SsasHealthPrivacyPolicy).Policy
            $detections = @(
                Get-SsasHealthPrivacyDetection -Text 'Synthetic safe sample 42' -Policy $policy
            )
            $textResult = Assert-SsasHealthPrivacyText -Text 'Synthetic safe sample 42' -Policy $policy `
                -ArtifactPath 'normalized/safe.json' -FieldPath '$.Message'
            $safeObject = [ordered]@{
                Parent = @(
                    [ordered]@{
                        Password = ''
                        Credential = $null
                        Values = @('Synthetic safe sample 42', $null)
                    }
                )
            }
            Assert-SsasHealthPrivacyObject -Value $safeObject -Policy $policy `
                -ArtifactPath 'normalized/safe.json' -FieldPath '$'
            [pscustomobject]@{ DetectionCount = $detections.Count; TextResult = $textResult }
        }

        $result.DetectionCount | Should -Be 0
        $result.TextResult | Should -Be 0
    }

    It 'rejects identifying values in nested object keys without echoing them' {
        $secretCanary = 'SYNTHETIC_SECRET_CANARY'
        $failure = $null
        try {
            & $script:privacyModule {
                param($SecretCanary)
                $policy = (Get-SsasHealthPrivacyPolicy).Policy
                $value = [ordered]@{
                    Items = @(
                        [ordered]@{
                            Attributes = [ordered]@{ Password = $SecretCanary }
                        }
                    )
                }
                Assert-SsasHealthPrivacyObject -Value $value -Policy $policy `
                    -ArtifactPath 'normalized/nested-sensitive-key.json' -FieldPath '$'
            } $secretCanary
        }
        catch {
            $failure = $_.Exception.Message
        }

        $failure | Should -Match '\$\.Items\[0\]\.Attributes\.Password'
        $failure | Should -Not -Match ([regex]::Escape($secretCanary))
    }

    It 'validates safe relative paths and enforces package-root containment' {
        $pathResults = & $script:privacyModule {
            foreach ($path in @(
                    'runs/run-001/server-001/evidence.json',
                    'runs\run-001\server-001\evidence.json',
                    '../outside.json',
                    'runs/../outside.json',
                    'C:\outside.json',
                    '\rooted.json',
                    'runs/./evidence.json',
                    'runs:alternate-stream'
                )) {
                [pscustomobject]@{
                    Path = $path
                    IsSafe = Test-SsasHealthSafeRelativePath -Path $path
                }
            }
        }
        @($pathResults | Where-Object IsSafe).Path |
            Should -Contain 'runs/run-001/server-001/evidence.json'
        @($pathResults | Where-Object IsSafe).Path |
            Should -Contain 'runs\run-001\server-001\evidence.json'
        @($pathResults | Where-Object { -not $_.IsSafe }).Count | Should -Be 6

        $root = Join-Path $TestDrive 'PathRoot'
        $inside = Join-Path $root 'runs/run-001/evidence.json'
        $outside = Join-Path $TestDrive 'PathRootSibling/evidence.json'
        $relative = & $script:privacyModule {
            param($Root, $Path)
            Get-SsasHealthRelativePath -Root $Root -Path $Path
        } $root $inside
        $relative | Should -Be 'runs/run-001/evidence.json'
        {
            & $script:privacyModule {
                param($Root, $Path)
                Get-SsasHealthRelativePath -Root $Root -Path $Path
            } $root $outside
        } | Should -Throw '*outside the package root*'
    }

    It 'accepts only explicit source timestamps and rejects inconsistent manifest claims' {
        $readTimestamp = {
            param($Path, $RelativePath)
            Get-SsasHealthExplicitEvidenceTimestamp -Path $Path -RelativePath $RelativePath
        }
        $validPath = Join-Path $TestDrive 'timestamp-valid.json'
        '{"CollectedAtUtc":"2026-01-15T12:00:00+05:30"}' |
            Set-Content -LiteralPath $validPath -Encoding utf8
        $valid = & $script:privacyModule $readTimestamp $validPath `
            'runs/run-001/server-001/host/host-config.json'
        $valid.TimestampStatus | Should -Be 'DeclaredValid'
        $valid.OriginalUtcOffset | Should -Be '+05:30'
        $valid.CollectedAtUtc | Should -Be '2026-01-15T06:30:00.0000000Z'

        $missingPath = Join-Path $TestDrive 'timestamp-missing.json'
        '{}' | Set-Content -LiteralPath $missingPath -Encoding utf8
        (& $script:privacyModule $readTimestamp $missingPath `
                'runs/run-001/server-001/host/host-config.json').TimestampStatus |
            Should -Be 'Missing'

        $invalidPath = Join-Path $TestDrive 'timestamp-invalid.json'
        '{"CollectedAtUtc":"2026-01-15T12:00:00"}' |
            Set-Content -LiteralPath $invalidPath -Encoding utf8
        (& $script:privacyModule $readTimestamp $invalidPath `
                'runs/run-001/server-001/host/host-config.json').TimestampStatus |
            Should -Be 'Invalid'

        $uninspectedPath = Join-Path $TestDrive 'timestamp-large.json'
        [System.IO.File]::WriteAllBytes($uninspectedPath, [byte[]]::new(1MB + 1))
        (& $script:privacyModule $readTimestamp $uninspectedPath `
                'runs/run-001/server-001/host/host-config.json').TimestampStatus |
            Should -Be 'Uninspected'
        (& $script:privacyModule $readTimestamp $validPath 'reports/summary.json').TimestampStatus |
            Should -Be 'NotInspected'

        $validateManifest = {
            param($Artifact)
            Assert-SsasHealthManifestTimestampState -Artifact $Artifact
        }
        $validArtifact = [ordered]@{
            CollectedAtUtc = $valid.CollectedAtUtc
            TimestampStatus = 'DeclaredValid'
            TimestampSourceField = 'CollectedAtUtc'
            OriginalTimestamp = $valid.OriginalTimestamp
            OriginalUtcOffset = $valid.OriginalUtcOffset
        }
        & $script:privacyModule $validateManifest $validArtifact

        $badArtifact = [ordered]@{
            CollectedAtUtc = $valid.CollectedAtUtc
            TimestampStatus = 'DeclaredValid'
            TimestampSourceField = 'CollectedAtUtc'
            OriginalTimestamp = $valid.OriginalTimestamp
            OriginalUtcOffset = '+00:00'
        }
        { & $script:privacyModule $validateManifest $badArtifact } |
            Should -Throw '*inconsistent*'
        $unsupportedArtifact = [ordered]@{ TimestampStatus = 'Inferred' }
        { & $script:privacyModule $validateManifest $unsupportedArtifact } |
            Should -Throw '*unsupported*'
    }

    It 'validates shared evidence, inventory and SQL Agent window helpers' {
        $helperResults = & $script:privacyModule {
            $temporaryRoot = Join-Path ([System.IO.Path]::GetTempPath()) "ssas-health-helper-$([guid]::NewGuid().ToString('N'))"
            $null = New-Item -ItemType Directory -Path $temporaryRoot -Force
            try {
                $jsonPath = Join-Path $temporaryRoot 'nested\record.json'
                Write-SsasHealthJson -InputObject ([ordered]@{ Status = 'Succeeded'; Count = 2 }) -Path $jsonPath
                $document = Read-SsasHealthJson -Path $jsonPath
                $hash = Get-SsasHealthSha256 -Path $jsonPath

                $inventoryPath = Join-Path $temporaryRoot 'inventory.csv'
                @(
                    [pscustomobject]@{ ServerId = 'SYN-HELPER-01'; InstanceId = 'instance-0001'; Platform = 'azurevm' }
                ) | Export-Csv -LiteralPath $inventoryPath -NoTypeInformation
                $inventory = @(Read-SsasHealthInventory -Path $inventoryPath)

                [pscustomobject]@{
                    JsonStatus = $document.Status
                    JsonCount = $document.Count
                    Hash = $hash
                    Relative = Get-SsasHealthRelativePath -Root $temporaryRoot -Path $jsonPath
                    PerfKind = Get-SsasHealthArtifactKind -RelativePath 'runs/run-001/server-001/perf/performance-counters.json'
                    UnknownKind = Get-SsasHealthArtifactKind -RelativePath 'unclassified/file.bin'
                    AzurePlatform = $inventory[0].Platform
                    RollingWindow = Resolve-SsasHealthSqlAgentHistoryWindow
                    ExplicitWindow = Resolve-SsasHealthSqlAgentHistoryWindow -StartDate '2026-01-02' -EndDate '2026-01-03'
                    XmlRows = @(ConvertFrom-SsasHealthXmlRow -Xml '<root><row><Name>A</Name><Count>2</Count></row><row><Name>B</Name></row></root>')
                }
            }
            finally {
                Remove-Item -LiteralPath $temporaryRoot -Recurse -Force
            }
        }

        $helperResults.JsonStatus | Should -Be 'Succeeded'
        $helperResults.JsonCount | Should -Be 2
        $helperResults.Hash | Should -Match '^[0-9a-f]{64}$'
        $helperResults.Relative | Should -Be 'nested/record.json'
        $helperResults.PerfKind | Should -Be 'perf'
        $helperResults.UnknownKind | Should -Be 'other'
        $helperResults.AzurePlatform | Should -Be 'AzureVM'
        $helperResults.RollingWindow.Metadata.Mode | Should -Be 'Rolling'
        $helperResults.RollingWindow.Metadata.RollingDays | Should -Be 30
        $helperResults.ExplicitWindow.DatePredicate | Should -Be 'h.run_date BETWEEN 20260102 AND 20260103'
        $helperResults.ExplicitWindow.Metadata.Mode | Should -Be 'Explicit'
        $helperResults.XmlRows.Count | Should -Be 2
        $helperResults.XmlRows[0].Name | Should -Be 'A'
        $helperResults.XmlRows[1].PSObject.Properties.Name | Should -Be @('Name')

        {
            & $script:privacyModule {
                Resolve-SsasHealthSqlAgentHistoryWindow -StartDate '2026-01-02'
            }
        } | Should -Throw '*supplied together*'
        {
            & $script:privacyModule {
                Resolve-SsasHealthSqlAgentHistoryWindow -StartDate '2026-02-01' -EndDate '2026-01-01'
            }
        } | Should -Throw '*must not be later*'
        {
            & $script:privacyModule {
                ConvertFrom-SsasHealthXmlRow -Xml '<!DOCTYPE root [<!ENTITY x \"synthetic\">]><root>&x;</root>'
            }
        } | Should -Throw '*malformed or non-XML output*'

        $invalidInventory = Join-Path $TestDrive 'invalid-inventory.csv'
        @(
            [pscustomobject]@{ ServerId = 'SYN-DUP-01'; InstanceId = 'instance-0001'; Platform = 'OnPremises' }
            [pscustomobject]@{ ServerId = 'syn-dup-01'; InstanceId = 'instance-0002'; Platform = 'AzureVM' }
        ) | Export-Csv -LiteralPath $invalidInventory -NoTypeInformation
        {
            & $script:privacyModule {
                param($Path)
                Read-SsasHealthInventory -Path $Path
            } $invalidInventory
        } | Should -Throw '*Duplicate ServerId*'
    }

    It 'maps supported evidence roles to fixed schemas and rejects unsupported DMV privacy rows' {
        $results = & $script:privacyModule {
            $paths = @(
                'runs/run-001/server-001/host/host-config.json',
                'runs/run-001/server-001/perf/performance-counters.json',
                'runs/run-001/server-001/azure/disks.json',
                'runs/run-001/server-001/ssas/config/config-summary.json',
                'runs/run-001/server-001/unknown/value.json'
            )
            $schemaNames = foreach ($path in $paths) {
                $schema = Get-SsasHealthRawEvidenceSchemaPath -RelativePath $path
                if ($schema) { Split-Path -Leaf $schema } else { $null }
            }
            $allowlists = (Get-SsasHealthPrivacyPolicy).Allowlists
            $properties = Get-SsasHealthAllowedDmvField -Rowset 'DISCOVER_PROPERTIES' -Allowlists $Allowlists
            [pscustomobject]@{
                SchemaNames = @($schemaNames)
                PropertyFields = @($properties.AllowedFields)
            }
        }
        @($results.SchemaNames | Select-Object -First 4) | Should -Be @(
            'windows-host-config.schema.json',
            'windows-perf-evidence.schema.json',
            'azure-disks.schema.json',
            'ssas-config-evidence.schema.json'
        )
        @($results.SchemaNames).Count | Should -Be 5
        @($results.PropertyFields) | Should -Be @('PropertyName', 'Value')

        {
            & $script:privacyModule {
                param($Allowlists)
                Get-SsasHealthAllowedDmvField -Rowset 'DISCOVER_UNKNOWN' -Allowlists $Allowlists
            } (Get-Module SSAS.HealthCheck | ForEach-Object { & $_ { (Get-SsasHealthPrivacyPolicy).Allowlists } })
        } | Should -Throw '*No unique privacy allowlist*'
    }

    It 'minimizes XMLA rows through the reviewed field, property and catalog alias policies' {
        $result = & $script:privacyModule {
            $bundle = Get-SsasHealthPrivacyPolicy
            $properties = Protect-SsasHealthDmvXml `
                -Xml '<root><row id="synthetic"><PropertyName>ProductVersion</PropertyName><Value>SYNTHETIC_QUERY_CANARY</Value><Unapproved>drop-me</Unapproved></row><row><PropertyName>UnreviewedProperty</PropertyName><Value>drop-me</Value></row><!-- remove --></root>' `
                -Rowset 'DISCOVER_PROPERTIES' -Allowlists $bundle.Allowlists -Policy $bundle.Policy
            $catalogs = Protect-SsasHealthDmvXml `
                -Xml '<root><row><CATALOG_NAME>SyntheticModel</CATALOG_NAME></row></root>' `
                -Rowset 'DBSCHEMA_CATALOGS' -Allowlists $bundle.Allowlists -Policy $bundle.Policy `
                -CatalogAliases @{ SyntheticModel = 'catalog-0001' }
            [pscustomobject]@{ Properties = $properties; Catalogs = $catalogs }
        }

        $result.Properties.RowCount | Should -Be 1
        $result.Properties.ExcludedFieldCount | Should -BeGreaterThan 0
        $result.Properties.Xml | Should -Match 'ProductVersion'
        $result.Properties.Xml | Should -Match '\[REDACTED\]'
        $result.Properties.Xml | Should -Not -Match 'Unapproved|UnreviewedProperty|drop-me|SYNTHETIC_QUERY_CANARY'
        $result.Catalogs.Xml | Should -Match '<CATALOG_ID>catalog-0001</CATALOG_ID>'
        $result.Catalogs.Xml | Should -Not -Match 'SyntheticModel|CATALOG_NAME'

        $privacyBundle = & $script:privacyModule { Get-SsasHealthPrivacyPolicy }
        {
            & $script:privacyModule {
                param($Allowlists, $Policy)
                Protect-SsasHealthDmvXml -Xml '<root><unsupported /></root>' `
                    -Rowset 'DISCOVER_PROPERTIES' -Allowlists $Allowlists -Policy $Policy
            } $privacyBundle.Allowlists $privacyBundle.Policy
        } | Should -Throw '*unapproved XML structure*'

        {
            & $script:privacyModule {
                param($Allowlists, $Policy)
                Protect-SsasHealthDmvXml -Xml '<root />' -Rowset 'DISCOVER_UNKNOWN' `
                    -Allowlists $Allowlists -Policy $Policy
            } $privacyBundle.Allowlists $privacyBundle.Policy
        } | Should -Throw '*No unique privacy allowlist*'
    }

    It 'validates report JSONL, opaque inventory aliases and malformed JSON without echoing content' {
        $jsonlPath = Join-Path $TestDrive 'safe-report.jsonl'
        @(
            '{"Status":"Succeeded","Count":1}'
            '{"Status":"Partial","Count":0}'
        ) | Set-Content -LiteralPath $jsonlPath -Encoding utf8
        $jsonlResult = & $script:privacyModule {
            param($Path)
            Assert-SsasHealthPrivacyEvidence -Path $Path -RelativePath 'reports/safe-report.jsonl'
        } $jsonlPath
        $jsonlResult.ValidationStatus | Should -Be 'Passed'

        $inventoryPath = Join-Path $TestDrive 'opaque-inventory.csv'
        [pscustomobject]@{
            ServerId = 'SYN-PRIVACY-01'
            InstanceId = 'customer-instance'
            Platform = 'OnPremises'
        } | Export-Csv -LiteralPath $inventoryPath -NoTypeInformation
        {
            & $script:privacyModule {
                param($Path)
                Assert-SsasHealthPrivacyEvidence -Path $Path -RelativePath 'inventory.csv'
            } $inventoryPath
        } | Should -Throw '*opaque instance alias*'

        $invalidJsonPath = Join-Path $TestDrive 'invalid-report.jsonl'
        '{ not json' | Set-Content -LiteralPath $invalidJsonPath -Encoding utf8
        {
            & $script:privacyModule {
                param($Path)
                Assert-SsasHealthPrivacyEvidence -Path $Path -RelativePath 'reports/invalid-report.jsonl'
            } $invalidJsonPath
        } | Should -Throw '*invalid JSONL*'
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

    It 'scans generated output trees recursively while ignoring the owned estate lock file' {
        $root = Join-Path $TestDrive 'GeneratedOutput'
        $reportDirectory = Join-Path $root 'reports/nested'
        $logsDirectory = Join-Path $root 'logs'
        $null = New-Item -ItemType Directory -Path $reportDirectory, $logsDirectory -Force
        '{}' | Set-Content -LiteralPath (Join-Path $reportDirectory 'safe.json') -Encoding utf8
        'SYNTHETIC_QUERY_CANARY' |
            Set-Content -LiteralPath (Join-Path $logsDirectory 'estate-run.lock') -Encoding utf8

        & $script:privacyModule {
            param($PackageRoot)
            Assert-SsasHealthPrivacyOutputTree -PackageRoot $PackageRoot
        } $root

        [ordered]@{ Message = 'SYNTHETIC_QUERY_CANARY' } |
            ConvertTo-Json | Set-Content -LiteralPath (Join-Path $reportDirectory 'unsafe.json') -Encoding utf8
        {
            & $script:privacyModule {
                param($PackageRoot)
                Assert-SsasHealthPrivacyOutputTree -PackageRoot $PackageRoot
            } $root
        } | Should -Throw '*SensitiveQueryCanary*'

        [ordered]@{ HostName = 'synthetic-server' } |
            ConvertTo-Json | Set-Content -LiteralPath (Join-Path $reportDirectory 'unsafe.json') -Encoding utf8
        {
            & $script:privacyModule {
                param($PackageRoot)
                Assert-SsasHealthPrivacyOutputTree -PackageRoot $PackageRoot
            } $root
        } | Should -Throw '*identifying or sensitive field*'
    }

    It 'accepts package roots without generated output directories' {
        $root = Join-Path $TestDrive 'EmptyGeneratedOutput'
        $null = New-Item -ItemType Directory -Path $root -Force

        {
            & $script:privacyModule {
                param($PackageRoot)
                Assert-SsasHealthPrivacyOutputTree -PackageRoot $PackageRoot
            } $root
        } | Should -Not -Throw
    }

    It 'fails closed on schema-invalid evidence and missing DMV provenance' {
        $inventoryPath = Join-Path $TestDrive 'valid-privacy-inventory.csv'
        [pscustomobject]@{
            ServerId = 'SYN-PRIVACY-VALID-01'
            InstanceId = 'instance-0001'
            Platform = 'OnPremises'
        } | Export-Csv -LiteralPath $inventoryPath -NoTypeInformation
        $inventoryResult = & $script:privacyModule {
            param($Path)
            Assert-SsasHealthPrivacyEvidence -Path $Path -RelativePath 'inventory.csv'
        } $inventoryPath
        $inventoryResult.ValidationStatus | Should -Be 'Passed'
        $inventoryResult.PseudonymizationApplied | Should -BeTrue
        $inventoryResult.PrivacyReasonCodes | Should -Contain 'OpaqueInstanceAliases'

        $emptyInventoryPath = Join-Path $TestDrive 'empty-privacy-inventory.csv'
        'ServerId,InstanceId,Platform' |
            Set-Content -LiteralPath $emptyInventoryPath -Encoding utf8
        {
            & $script:privacyModule {
                param($Path)
                Assert-SsasHealthPrivacyEvidence -Path $Path -RelativePath 'inventory.csv'
            } $emptyInventoryPath
        } | Should -Throw '*empty inventory*'

        $invalidHostPath = Join-Path $TestDrive 'invalid-host-evidence.json'
        '{}' | Set-Content -LiteralPath $invalidHostPath -Encoding utf8
        {
            & $script:privacyModule {
                param($Path)
                Assert-SsasHealthPrivacyEvidence -Path $Path `
                    -RelativePath 'runs/run-synthetic-003/server-synthetic-003/host/host-config.json'
            } $invalidHostPath
        } | Should -Throw

        $dmvDirectory = Join-Path $TestDrive 'missing-provenance/ssas/dmv/catalog-0001'
        $null = New-Item -ItemType Directory -Path $dmvDirectory -Force
        $dmvPath = Join-Path $dmvDirectory 'TMSCHEMA_MODEL.xml'
        '<root><row><DefaultMode>Import</DefaultMode></row></root>' |
            Set-Content -LiteralPath $dmvPath -Encoding utf8
        {
            & $script:privacyModule {
                param($Path)
                Assert-SsasHealthPrivacyEvidence -Path $Path `
                    -RelativePath 'runs/run-synthetic-003/server-synthetic-003/ssas/dmv/catalog-0001/TMSCHEMA_MODEL.xml'
            } $dmvPath
        } | Should -Throw '*Privacy provenance is missing*'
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
