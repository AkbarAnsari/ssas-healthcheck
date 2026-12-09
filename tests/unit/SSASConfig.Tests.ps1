BeforeAll {
    $modulePath = Join-Path $PSScriptRoot '../../src/SSAS.HealthCheck/SSAS.HealthCheck.psd1'
    $script:configModule = Import-Module $modulePath -Force -PassThru
    & $script:configModule {
        function script:Invoke-ASCmd {
            [CmdletBinding()]
            param(
                [string] $Server,
                [string] $Query,
                [System.Management.Automation.PSCredential] $Credential
            )
            throw "Unexpected unmocked Invoke-ASCmd call (parameters: $($PSBoundParameters.Keys -join ', '))."
        }
    }
}

AfterAll {
    if ($script:configModule) {
        & $script:configModule { Remove-Item Function:\script:Invoke-ASCmd }
    }
}

Describe 'SSAS configuration and log evidence' {
    It 'persists only allowlisted configuration values, aliases directories, and summarizes logs' {
        $sourceRoot = Join-Path $TestDrive 'approved-input'
        $outputRoot = Join-Path $TestDrive 'package'
        $null = New-Item -ItemType Directory -Path $sourceRoot -Force
        $iniPath = Join-Path $sourceRoot 'msmdsrv.ini'
        $logPath = Join-Path $sourceRoot 'msmdsrv.log'
        @'
<ConfigurationSettings>
  <Memory><TotalMemoryLimit>80</TotalMemoryLimit><QueryMemoryLimit>35</QueryMemoryLimit></Memory>
  <ThreadPool><CoordinatorBuildMaxThreads>4</CoordinatorBuildMaxThreads></ThreadPool>
  <General><ServerTimeout>600</ServerTimeout></General>
  <Directories><DataDir>C:\Synthetic Customer\SSAS\Data</DataDir></Directories>
  <Security><ServiceAccount>SYNTHETIC_SERVICE_ACCOUNT_CANARY</ServiceAccount></Security>
</ConfigurationSettings>
'@ | Set-Content -LiteralPath $iniPath -Encoding utf8
        @'
2024-01-02T03:04:05Z ERROR SYNTHETIC_QUERY_CANARY synthetic.customer.canary@example.invalid
2024-01-02T03:05:06Z WARNING connection failed for 192.0.2.10
'@ | Set-Content -LiteralPath $logPath -Encoding utf8

        $result = Get-SsasHealthSSASConfigEvidence -IniPath $iniPath -LogPath $logPath `
            -ServerId SYN-CONFIG-01 -InstanceId synthetic-instance -RunId config-001 `
            -OutputRoot $outputRoot -Confirm:$false

        $result.Status | Should -Be 'Succeeded'
        $document = Get-Content -LiteralPath $result.EvidencePath -Raw | ConvertFrom-Json
        Test-Json -LiteralPath $result.EvidencePath `
            -SchemaFile (Join-Path $PSScriptRoot '../../schemas/raw/ssas-config-evidence.schema.json') |
            Should -BeTrue
        @($document.Configuration.Settings | ForEach-Object Name | Sort-Object) |
            Should -Be @('CoordinatorBuildMaxThreads', 'QueryMemoryLimit', 'ServerTimeout', 'TotalMemoryLimit')
        @($document.Directories | ForEach-Object Alias) | Should -Be @('dir-0001', 'dir-0002', 'dir-0003')
        $document.Log.Summary.ErrorCount | Should -Be 1
        $document.Log.Summary.WarningCount | Should -Be 1
        ([DateTimeOffset]$document.Log.Summary.FirstTimestampUtc).ToUniversalTime().ToString('o') |
            Should -Be '2024-01-02T03:04:05.0000000+00:00'
        $persisted = Get-Content -LiteralPath $result.EvidencePath -Raw
        $persisted | Should -Not -Match 'SYNTHETIC_(?:QUERY|SERVICE_ACCOUNT)_CANARY|synthetic\.customer\.canary|192\.0\.2\.10|Synthetic Customer'
        InModuleScope SSAS.HealthCheck -Parameters @{
            TestPath = $result.EvidencePath
        } {
            (Assert-SsasHealthPrivacyEvidence -Path $TestPath `
                -RelativePath 'runs/config-001/SYN-CONFIG-01/ssas/config/config-summary.json').ValidationStatus |
                Should -Be 'Passed'
        }
            [pscustomobject]@{
                ServerId = 'SYN-CONFIG-01'
                InstanceId = 'instance-0001'
                Platform = 'OnPremises'
            } | Export-Csv -LiteralPath (Join-Path $outputRoot 'inventory.csv') -Encoding utf8
            $sealed = New-SsasHealthOfflineEvidencePackage -PackageRoot $outputRoot -RunId config-001 -Confirm:$false
            $sealed.Status | Should -Be 'Succeeded'
            $manifest = Get-Content -LiteralPath (Join-Path $outputRoot 'manifest.json') -Raw | ConvertFrom-Json
            @($manifest.Artifacts | Where-Object RelativePath -eq `
                'runs/config-001/SYN-CONFIG-01/ssas/config/config-summary.json').Count | Should -Be 1
    }

    It 'marks <InputKind> XML failed without retaining source content or messages' -ForEach @(
        @{ InputKind = 'malformed'; Configuration = '<!DOCTYPE x [<!ENTITY leak "SYNTHETIC_QUERY_CANARY">]><ConfigurationSettings>&leak;</ConfigurationSettings>' }
        @{ InputKind = 'whitespace-only'; Configuration = '   ' }
    ) {
        $sourceRoot = Join-Path $TestDrive "$InputKind-input"
        $null = New-Item -ItemType Directory -Path $sourceRoot -Force
        $iniPath = Join-Path $sourceRoot 'msmdsrv.ini'
        $logPath = Join-Path $sourceRoot 'msmdsrv.log'
        $Configuration | Set-Content -LiteralPath $iniPath -Encoding utf8
        '2024-01-02T03:04:05Z ERROR SYNTHETIC_QUERY_CANARY' |
            Set-Content -LiteralPath $logPath -Encoding utf8

        $result = Get-SsasHealthSSASConfigEvidence -IniPath $iniPath -LogPath $logPath `
            -ServerId SYN-CONFIG-02 -InstanceId instance-0002 -RunId config-002 `
            -OutputRoot (Join-Path $TestDrive "$InputKind-package") -Confirm:$false

        $result.Status | Should -Be 'Partial'
        $document = Get-Content -LiteralPath $result.EvidencePath -Raw | ConvertFrom-Json
        $document.Configuration.Status | Should -Be 'Failed'
        $document.Configuration.ErrorCode | Should -Be 'InvalidConfigurationXml'
        $document.Log.Status | Should -Be 'Succeeded'
        Get-Content -LiteralPath $result.EvidencePath -Raw | Should -Not -Match 'SYNTHETIC_QUERY_CANARY|ENTITY|leak'
    }

    It 'leaves timezone-naive timestamps unknown when no timezone is supplied' {
        $sourceRoot = Join-Path $TestDrive 'unknown-timezone'
        $null = New-Item -ItemType Directory -Path $sourceRoot -Force
        $iniPath = Join-Path $sourceRoot 'msmdsrv.ini'
        $logPath = Join-Path $sourceRoot 'msmdsrv.log'
        '<ConfigurationSettings />' | Set-Content -LiteralPath $iniPath -Encoding utf8
        '2024-01-02 03:04:05 ERROR synthetic' | Set-Content -LiteralPath $logPath -Encoding utf8

        $result = Get-SsasHealthSSASConfigEvidence -IniPath $iniPath -LogPath $logPath `
            -ServerId SYN-CONFIG-03 -InstanceId instance-0003 -RunId config-003 `
            -OutputRoot (Join-Path $TestDrive 'unknown-timezone-package') -Confirm:$false

        $document = Get-Content -LiteralPath $result.EvidencePath -Raw | ConvertFrom-Json
        $document.Log.Summary.FirstTimestampUtc | Should -BeNullOrEmpty
        $document.Log.Summary.LastTimestampUtc | Should -BeNullOrEmpty
        $document.Log.Summary.TimestampNormalization | Should -Be 'Unknown'
    }

    It 'does not guess UTC timestamps during daylight-saving gaps or overlaps' {
        $iniPath = Join-Path $TestDrive 'daylight-saving.ini'
        $logPath = Join-Path $TestDrive 'daylight-saving.log'
        '<ConfigurationSettings />' | Set-Content -LiteralPath $iniPath -Encoding utf8
        @(
            '2024-03-10 02:30:00 ERROR synthetic gap'
            '2024-11-03 01:30:00 WARNING synthetic overlap'
        ) | Set-Content -LiteralPath $logPath -Encoding utf8

        $result = Get-SsasHealthSSASConfigEvidence -IniPath $iniPath -LogPath $logPath `
            -TimeZoneId 'Eastern Standard Time' -ServerId SYN-CONFIG-07 -InstanceId instance-0007 `
            -RunId config-007 -OutputRoot (Join-Path $TestDrive 'daylight-saving-package') -Confirm:$false

        $summary = (Get-Content -LiteralPath $result.EvidencePath -Raw | ConvertFrom-Json).Log.Summary
        $summary.TimestampedLineCount | Should -Be 2
        $summary.TimestampNormalization | Should -Be 'Unknown'
        $summary.FirstTimestampUtc | Should -BeNullOrEmpty
        $summary.LastTimestampUtc | Should -BeNullOrEmpty
    }

    It 'rejects in-package or missing offline inputs and performs no writes for WhatIf' {
        $outputRoot = Join-Path $TestDrive 'input-boundary'
        $null = New-Item -ItemType Directory -Path $outputRoot -Force
        $iniPath = Join-Path $outputRoot 'msmdsrv.ini'
        $logPath = Join-Path $outputRoot 'msmdsrv.log'
        '<ConfigurationSettings />' | Set-Content -LiteralPath $iniPath -Encoding utf8
        '2024-01-02T03:04:05Z ERROR synthetic' | Set-Content -LiteralPath $logPath -Encoding utf8

        {
            Get-SsasHealthSSASConfigEvidence -IniPath $iniPath -LogPath $logPath `
                -ServerId SYN-CONFIG-04 -InstanceId instance-0004 -RunId config-004 `
                -OutputRoot $outputRoot -Confirm:$false
        } | Should -Throw '*outside OutputRoot*'
        $whatIfRoot = Join-Path $TestDrive 'whatif-no-writes'
        $missingInputs = @{
            IniPath = Join-Path $TestDrive 'missing.ini'
            LogPath = $logPath
            ServerId = 'SYN-CONFIG-05'
            InstanceId = 'instance-0005'
            RunId = 'config-005'
            OutputRoot = $whatIfRoot
        }
        { Get-SsasHealthSSASConfigEvidence @missingInputs -Confirm:$false } | Should -Throw '*input file is missing*'
        Test-Path -LiteralPath $whatIfRoot | Should -BeFalse
        $result = Get-SsasHealthSSASConfigEvidence @missingInputs -WhatIf
        $result.Status | Should -Be 'NotCollected'
        Test-Path -LiteralPath $whatIfRoot | Should -BeFalse
    }

    It 'removes the privacy-rejected artifact without modifying the offline sources' {
        $iniPath = Join-Path $TestDrive 'privacy-rejection.ini'
        $logPath = Join-Path $TestDrive 'privacy-rejection.log'
        '<ConfigurationSettings />' | Set-Content -LiteralPath $iniPath -Encoding utf8
        '2024-01-02T03:04:05Z ERROR synthetic' | Set-Content -LiteralPath $logPath -Encoding utf8
        $sourceHashes = (Get-FileHash -LiteralPath $iniPath, $logPath).Hash
        $outputRoot = Join-Path $TestDrive 'privacy-rejection-package'

        $failure = {
            Get-SsasHealthSSASConfigEvidence -IniPath $iniPath -LogPath $logPath `
                -ServerId '192.0.2.10' -InstanceId instance-0008 -RunId config-008 `
                -OutputRoot $outputRoot -Confirm:$false
        } | Should -Throw '*Privacy validation rejected an identifying artifact path*' -PassThru

        $failure.Exception.Message | Should -Not -Match '192\.0\.2\.10'
        $publishedFiles = if (Test-Path -LiteralPath $outputRoot) {
            Get-ChildItem -LiteralPath $outputRoot -Recurse -File -Force
        }
        $publishedFiles | Should -BeNullOrEmpty
        (Get-FileHash -LiteralPath $iniPath, $logPath).Hash | Should -Be $sourceHashes
    }

    It 'reads direct files only through the explicit server and host context and writes no raw paths' {
        $olapRoot = Join-Path $TestDrive 'synthetic-instance\OLAP'
        $configDirectory = Join-Path $olapRoot 'Config'
        $logDirectory = Join-Path $TestDrive 'synthetic-instance\Log'
        $null = New-Item -ItemType Directory -Path $configDirectory, $logDirectory -Force
        '<ConfigurationSettings><Memory><TotalMemoryLimit>75</TotalMemoryLimit></Memory></ConfigurationSettings>' |
            Set-Content -LiteralPath (Join-Path $configDirectory 'msmdsrv.ini') -Encoding utf8
        '2024-02-03T04:05:06Z WARNING synthetic' |
            Set-Content -LiteralPath (Join-Path $logDirectory 'msmdsrv.log') -Encoding utf8
        $dataDirectory = Join-Path $olapRoot 'Data'
        $outputRoot = Join-Path $TestDrive 'direct-package'
        $propertyResponse = @"
<root><row><PropertyName>DataDir</PropertyName><Value>$dataDirectory</Value></row><row><PropertyName>LogDir</PropertyName><Value>$logDirectory</Value></row></root>
"@

        InModuleScope SSAS.HealthCheck -Parameters @{
            TestServer = 'synthetic-ssas\TABULAR'
            TestComputer = 'synthetic-host'
            TestOutput = $outputRoot
            TestResponse = $propertyResponse
        } {
            Mock -CommandName Invoke-ASCmd -ModuleName SSAS.HealthCheck { $TestResponse }
            Mock -CommandName Invoke-Command -ModuleName SSAS.HealthCheck {
                param($ScriptBlock, $ArgumentList)
                & $ScriptBlock @ArgumentList
            }
            $result = Get-SsasHealthSSASConfigEvidence -Server $TestServer -ComputerName $TestComputer `
                -ServerId SYN-CONFIG-06 -InstanceId instance-0006 -RunId config-006 `
                -OutputRoot $TestOutput -Confirm:$false
            $result.Status | Should -Be 'Succeeded'
            Should -Invoke -CommandName Invoke-ASCmd -ModuleName SSAS.HealthCheck -Times 1
            Should -Invoke -CommandName Invoke-Command -ModuleName SSAS.HealthCheck -Times 1
        }

        $artifact = Join-Path $outputRoot 'runs/config-006/SYN-CONFIG-06/ssas/config/config-summary.json'
        $contents = Get-Content -LiteralPath $artifact -Raw
        $contents | Should -Not -Match [regex]::Escape($TestDrive)
        $contents | Should -Not -Match 'synthetic-host|synthetic-ssas'
        $directDocument = Get-Content -LiteralPath $artifact -Raw | ConvertFrom-Json
        $directDocument.CollectionMode | Should -Be 'Direct'
        $offlineResult = Get-SsasHealthSSASConfigEvidence -IniPath (Join-Path $configDirectory 'msmdsrv.ini') `
            -LogPath (Join-Path $logDirectory 'msmdsrv.log') -TimeZoneId 'UTC' -ServerId SYN-CONFIG-06 `
            -InstanceId instance-0006 -RunId config-006-offline -OutputRoot (Join-Path $TestDrive 'offline-parity') -Confirm:$false
        $offlineDocument = Get-Content -LiteralPath $offlineResult.EvidencePath -Raw | ConvertFrom-Json
        ($directDocument.Configuration.Settings | ConvertTo-Json -Compress) |
            Should -Be ($offlineDocument.Configuration.Settings | ConvertTo-Json -Compress)
        ([DateTimeOffset]$directDocument.Log.Summary.FirstTimestampUtc).ToUniversalTime() |
            Should -Be ([DateTimeOffset]$offlineDocument.Log.Summary.FirstTimestampUtc).ToUniversalTime()
        $directDocument.Log.Summary.TimestampNormalization |
            Should -Be $offlineDocument.Log.Summary.TimestampNormalization
    }

    Context 'Direct collection failures' {
        BeforeEach {
            $script:configFailureParameters = @{
                Server = 'synthetic-ssas\TABULAR'
                ComputerName = 'synthetic-host.example.invalid'
                ServerId = 'SYN-CONFIG-09'
                InstanceId = 'instance-0009'
                RunId = 'config-009'
                OutputRoot = Join-Path $TestDrive 'direct-failure-package'
                Confirm = $false
            }
            Mock -CommandName Invoke-Command -ModuleName SSAS.HealthCheck { throw 'SYNTHETIC_CUSTOMER_HOST_CANARY' }
        }

        It 'rejects duplicate path properties without accessing the host or exposing their values' {
            Mock -CommandName Invoke-ASCmd -ModuleName SSAS.HealthCheck {
                @'
<root>
  <row><PropertyName>DataDir</PropertyName><Value>synthetic-data</Value></row>
  <row><PropertyName>LogDir</PropertyName><Value>synthetic-log</Value></row>
  <row><PropertyName>datadir</PropertyName><Value>SYNTHETIC_CUSTOMER_HOST_CANARY</Value></row>
</root>
'@
            }

            $failure = { Get-SsasHealthSSASConfigEvidence @script:configFailureParameters } |
                Should -Throw '*path discovery failed*' -PassThru

            $failure.Exception.ToString() | Should -Not -Match 'SYNTHETIC_CUSTOMER_HOST_CANARY|synthetic-(?:data|log)'
            Test-Path -LiteralPath $script:configFailureParameters.OutputRoot | Should -BeFalse
            Should -Invoke -CommandName Invoke-Command -ModuleName SSAS.HealthCheck -Times 0 -Exactly
        }

        It 'publishes NotApplicable without reading files when a required path is unavailable' {
            Mock -CommandName Invoke-ASCmd -ModuleName SSAS.HealthCheck {
                '<root><row><PropertyName>DataDir</PropertyName><Value>synthetic-data</Value></row></root>'
            }

            $result = Get-SsasHealthSSASConfigEvidence @script:configFailureParameters

            $result.Status | Should -Be 'NotApplicable'
            $document = Get-Content -LiteralPath $result.EvidencePath -Raw | ConvertFrom-Json
            $document.StatusReasonCode | Should -Be 'PropertiesUnavailable'
            $document.Directories | Should -BeNullOrEmpty
            $document.Configuration.Status | Should -Be 'NotApplicable'
            $document.Log.Status | Should -Be 'NotApplicable'
            Should -Invoke -CommandName Invoke-Command -ModuleName SSAS.HealthCheck -Times 0 -Exactly
        }

        It 'publishes sanitized failed evidence when remoting <ReadFailure>' -ForEach @(
            @{ ReadFailure = 'throws'; ResultRoot = 'transport-failure'; MultipleResults = $false }
            @{ ReadFailure = 'returns multiple results'; ResultRoot = 'multiple-results'; MultipleResults = $true }
        ) {
            $script:configFailureParameters.OutputRoot = Join-Path $TestDrive $ResultRoot
            Mock -CommandName Invoke-ASCmd -ModuleName SSAS.HealthCheck {
                '<root>'
                '<row><PropertyName>DataDir</PropertyName><Value>synthetic-data</Value></row>'
                '<row><PropertyName>LogDir</PropertyName><Value>synthetic-log</Value></row>'
                '</root>'
            }
            if ($MultipleResults) {
                Mock -CommandName Invoke-Command -ModuleName SSAS.HealthCheck {
                    $fileResponse = [pscustomobject]@{
                        Configuration = @{ Status = 'Succeeded'; ErrorCode = $null; Content = '<ConfigurationSettings />' }
                        Log = @{ Status = 'Succeeded'; ErrorCode = $null; Content = '2024-01-02T03:04:05Z ERROR synthetic' }
                        TimeZoneId = 'UTC'
                    }
                    $fileResponse
                    $fileResponse
                }
            }

            $result = Get-SsasHealthSSASConfigEvidence @script:configFailureParameters

            $result.Status | Should -Be 'Failed'
            $contents = Get-Content -LiteralPath $result.EvidencePath -Raw
            $contents | Should -Not -Match 'SYNTHETIC_CUSTOMER_HOST_CANARY|synthetic-(?:host|data|log|ssas)'
            $document = $contents | ConvertFrom-Json
            $document.StatusReasonCode | Should -Be 'RemoteReadFailed'
            $document.Configuration.Status | Should -Be 'Failed'
            $document.Configuration.ErrorCode | Should -Be 'RemoteReadFailed'
            $document.Configuration.Settings | Should -BeNullOrEmpty
            $document.Log.Status | Should -Be 'Failed'
            $document.Log.ErrorCode | Should -Be 'RemoteReadFailed'
            $document.Log.Summary.LineCount | Should -Be 0
            $document.Log.Summary.TimestampNormalization | Should -Be 'Unknown'
            Should -Invoke -CommandName Invoke-Command -ModuleName SSAS.HealthCheck -Times 1 -Exactly
        }

    }

    It 'marks duplicate and invalid allowlisted settings partial while preserving safe values' {
        $configurationXml = @'
<ConfigurationSettings>
  <Memory><TotalMemoryLimit>80</TotalMemoryLimit><QueryMemoryLimit>2147483648</QueryMemoryLimit><QueryMemoryLimit>30</QueryMemoryLimit></Memory>
  <ThreadPool><CoordinatorBuildMaxThreads>-2</CoordinatorBuildMaxThreads></ThreadPool>
</ConfigurationSettings>
'@
        $logText = @'
2024-01-02T03:04:05.125+02:00 ERROR synthetic
2024-01-02 04:04:05 WARNING synthetic
2024-02-30T25:61:00Z ERROR malformed timestamp
'@

        InModuleScope SSAS.HealthCheck -Parameters @{
            ConfigurationXml = $configurationXml
            LogText = $logText
        } {
            param($ConfigurationXml, $LogText)
            $result = ConvertFrom-SsasHealthSSASConfiguration -ConfigurationXml $ConfigurationXml `
                -LogText $LogText -TimeZoneId UTC -TimeZoneSource Supplied

            $result.ConfigurationStatus | Should -Be 'Partial'
            $result.ConfigurationErrorCode | Should -Be 'UnsupportedAllowlistedSetting'
            $result.IgnoredSettingCount | Should -Be 2
            @($result.Settings | ForEach-Object Name) | Should -Be @('TotalMemoryLimit')
            $result.LogSummary.ErrorCount | Should -Be 2
            $result.LogSummary.WarningCount | Should -Be 1
            $result.LogSummary.TimestampedLineCount | Should -Be 3
            $result.LogSummary.TimestampNormalization | Should -Be 'Partial'
            $result.LogSummary.FirstTimestampUtc | Should -BeNullOrEmpty

            $converted = ConvertFrom-SsasHealthSSASConfiguration -ConfigurationXml $ConfigurationXml `
                -LogText '2024-01-02 04:04:05 ERROR synthetic' -TimeZoneId UTC -TimeZoneSource Supplied
            $converted.LogSummary.TimestampNormalization | Should -Be 'SuppliedTimeZone'
            $converted.LogSummary.FirstTimestampUtc | Should -Be '2024-01-02T04:04:05.0000000+00:00'
        }
    }

    It 'keeps timestamps unknown when the configured time zone is invalid and rejects unsupported roots' {
        InModuleScope SSAS.HealthCheck {
            $result = ConvertFrom-SsasHealthSSASConfiguration -ConfigurationXml '<ConfigurationSettings />' `
                -LogText '2024-01-02 03:04:05 ERROR synthetic' -TimeZoneId 'Synthetic/Unknown'
            $result.LogSummary.TimestampNormalization | Should -Be 'Unknown'
            $result.LogSummary.FirstTimestampUtc | Should -BeNullOrEmpty

            $unsupported = ConvertFrom-SsasHealthSSASConfiguration -ConfigurationXml '<Unsupported />' -LogText ''
            $unsupported.ConfigurationStatus | Should -Be 'Failed'
            $unsupported.ConfigurationErrorCode | Should -Be 'InvalidConfigurationXml'
        }
    }

    It 'reports bounded source reads and missing or relative direct paths without exposing content' {
        $inputPath = Join-Path $TestDrive 'bounded-source.ini'
        '<ConfigurationSettings />' | Set-Content -LiteralPath $inputPath -Encoding utf8

        InModuleScope SSAS.HealthCheck -Parameters @{ InputPath = $inputPath } {
            param($InputPath)
            Test-SsasHealthConfigSourcePath -Path $InputPath -MaximumBytes 1024 | Should -Be (Get-SsasHealthFullPath -Path $InputPath)
            { Test-SsasHealthConfigSourcePath -Path $InputPath -MaximumBytes 1 } | Should -Throw '*size limit*'
            { Test-SsasHealthConfigSourcePath -Path "$InputPath.missing" -MaximumBytes 1024 } | Should -Throw '*missing*'
            { Read-SsasHealthConfigSourceText -Path $InputPath -MaximumBytes 1 } | Should -Throw '*size limit*'

            $reader = Get-SsasHealthSSASConfigFileContent
            $relativePaths = & $reader 'relative-data' 'relative-log'
            $relativePaths.Configuration.ErrorCode | Should -Be 'InvalidTargetPath'
            $relativePaths.Log.ErrorCode | Should -Be 'InvalidTargetPath'
        }
    }

    It 'reads only bounded files from the supported SSAS data and log directories' {
        $dataDirectory = Join-Path $TestDrive 'ssas-instance\Data'
        $configurationDirectory = Join-Path $dataDirectory 'Config'
        $logDirectory = Join-Path $TestDrive 'ssas-instance\Log'
        $null = New-Item -ItemType Directory -Path $configurationDirectory, $logDirectory -Force
        $configurationPath = Join-Path $configurationDirectory 'msmdsrv.ini'
        $logPath = Join-Path $logDirectory 'msmdsrv.log'
        $unsafeLogDirectory = Join-Path $TestDrive 'ssas-instance\UnsafeLog'
        $null = New-Item -ItemType Directory -Path (Join-Path $unsafeLogDirectory 'msmdsrv.log') -Force
        '<ConfigurationSettings />' | Set-Content -LiteralPath $configurationPath -Encoding utf8
        '2026-01-15T12:00:00Z ERROR SYNTHETIC_QUERY_CANARY' |
            Set-Content -LiteralPath $logPath -Encoding utf8

        InModuleScope SSAS.HealthCheck -Parameters @{
            DataDirectory = $dataDirectory
            LogDirectory = $logDirectory
            UnsafeLogDirectory = $unsafeLogDirectory
        } {
            param($DataDirectory, $LogDirectory, $UnsafeLogDirectory)
            $reader = Get-SsasHealthSSASConfigFileContent
            $result = & $reader $DataDirectory $LogDirectory

            $result.Configuration.Status | Should -Be 'Succeeded'
            $result.Log.Status | Should -Be 'Succeeded'
            $result.Configuration.Content | Should -Match 'ConfigurationSettings'
            $result.Log.Content | Should -Match 'SYNTHETIC_QUERY_CANARY'
            $result.TimeZoneId | Should -Not -BeNullOrEmpty

            $missing = & $reader (Join-Path $DataDirectory 'missing') $LogDirectory
            $missing.Configuration.Status | Should -Be 'Failed'
            $missing.Configuration.ErrorCode | Should -Be 'FileReadFailed'

            $unsafe = & $reader $DataDirectory $UnsafeLogDirectory
            $unsafe.Configuration.Status | Should -Be 'Succeeded'
            $unsafe.Log.Status | Should -Be 'Failed'
            $unsafe.Log.ErrorCode | Should -Be 'UnsafeInputFile'
            $unsafe.Log.Content | Should -BeNullOrEmpty
        }

        $oversizedDirectory = Join-Path $TestDrive 'oversized-instance'
        $oversizedConfigDirectory = Join-Path $oversizedDirectory 'Config'
        $oversizedLogDirectory = Join-Path $oversizedDirectory 'Log'
        $null = New-Item -ItemType Directory -Path $oversizedConfigDirectory, $oversizedLogDirectory -Force
        $oversizedConfigPath = Join-Path $oversizedConfigDirectory 'msmdsrv.ini'
        [System.IO.File]::WriteAllBytes($oversizedConfigPath, [byte[]]::new(4MB + 1))
        '<ConfigurationSettings />' | Set-Content -LiteralPath (Join-Path $oversizedLogDirectory 'msmdsrv.log') -Encoding utf8

        InModuleScope SSAS.HealthCheck -Parameters @{
            DataDirectory = $oversizedDirectory
            LogDirectory = $oversizedLogDirectory
        } {
            param($DataDirectory, $LogDirectory)
            $reader = Get-SsasHealthSSASConfigFileContent
            $result = & $reader $DataDirectory $LogDirectory
            $result.Configuration.Status | Should -Be 'Failed'
            $result.Configuration.ErrorCode | Should -Be 'InputFileTooLarge'
            $result.Log.Status | Should -Be 'Succeeded'
        }
    }
}
