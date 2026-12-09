BeforeAll {
    $repoRoot = Join-Path $PSScriptRoot '..\..'
    $script:perfMonModule = Import-Module (Join-Path $repoRoot 'src\SSAS.HealthCheck\SSAS.HealthCheck.psd1') -Force -PassThru
    $script:perfMonTestRoot = Join-Path $repoRoot "out\perfmon-hardening-tests-$([guid]::NewGuid().ToString('N'))"
    $null = New-Item -ItemType Directory -Path $script:perfMonTestRoot -Force -ErrorAction Stop
}

AfterAll {
    if ($script:perfMonTestRoot -and (Test-Path -LiteralPath $script:perfMonTestRoot)) {
        Remove-Item -LiteralPath $script:perfMonTestRoot -Recurse -Force -ErrorAction Stop
    }
}

Describe 'PerfMon relog CSV validation' {
    BeforeAll {
        $script:perfMonCsvHeader = '"(PDH-CSV 4.0) (UTC)(0)","\Processor(_Total)\% Processor Time"'

        function Invoke-TestPerfMonCsv {
            param([string] $Path, [int] $MaximumSampleRounds = 4)

            $start = [DateTime]::new(2026, 1, 15, 12, 0, 0, [DateTimeKind]::Utc)
            $parameters = @{
                Path = $Path
                CounterDefinitions = @(@{
                    CounterId = 'processor-total'
                    CounterPath = '\Processor(_Total)\% Processor Time'
                    CounterGroup = 'Windows'
                    Unit = 'Percent'
                })
                InstanceName = 'SYNTHETIC'
                CollectorHostName = 'SYNTHETIC-COLLECTOR'
                MaximumSampleRounds = $MaximumSampleRounds
                CaptureStartedAtUtc = $start
                CaptureEndedAtUtc = $start.AddSeconds(3)
            }
            & $script:perfMonModule {
                param($Parameters)
                ConvertFrom-SsasHealthPerfMonCsv @Parameters
            } $parameters
        }
    }

    It 'rejects a converted CSV larger than the allowed file size' {
        $csvPath = Join-Path $script:perfMonTestRoot 'oversized.csv'
        Set-Content -LiteralPath $csvPath -Value @($script:perfMonCsvHeader, '"2026-01-15T12:00:01","5"')
        $stream = [System.IO.File]::OpenWrite($csvPath)
        try {
            $stream.SetLength(8MB + 1)
        }
        finally {
            $stream.Dispose()
        }

        { Invoke-TestPerfMonCsv -Path $csvPath } |
            Should -Throw '*empty, or too large*' -ExceptionType ([System.IO.InvalidDataException])
    }

    It 'rejects <Scenario> instead of returning or truncating samples' -ForEach @(
        @{ Scenario = 'a header-only file'; Rows = @() }
        @{ Scenario = 'more rounds than approved'; Rows = @('"2026-01-15T12:00:01","5"', '"2026-01-15T12:00:02","6"') }
    ) {
        $csvPath = Join-Path $script:perfMonTestRoot 'sample-round-limit.csv'
        Set-Content -LiteralPath $csvPath -Value (@($script:perfMonCsvHeader) + $Rows)

        { Invoke-TestPerfMonCsv -Path $csvPath -MaximumSampleRounds 1 } |
            Should -Throw '*no samples or exceeds the approved sample limit*' -ExceptionType ([System.IO.InvalidDataException])
    }

    It 'rejects a sample row without any counter columns' {
        $csvPath = Join-Path $script:perfMonTestRoot 'timestamp-only.csv'
        Set-Content -LiteralPath $csvPath -Value @('"(PDH-CSV 4.0) (UTC)(0)"', '"2026-01-15T12:00:01"')

        { Invoke-TestPerfMonCsv -Path $csvPath } |
            Should -Throw '*no counter columns*' -ExceptionType ([System.IO.InvalidDataException])
    }

    It 'rejects local and host-qualified aliases for the same counter in one CSV' {
        $csvPath = Join-Path $script:perfMonTestRoot 'duplicate-counter.csv'
        $header = $script:perfMonCsvHeader + ',"\\synthetic-collector\Processor(_Total)\% Processor Time"'
        Set-Content -LiteralPath $csvPath -Value @($header, '"2026-01-15T12:00:01","5","6"')

        { Invoke-TestPerfMonCsv -Path $csvPath } |
            Should -Throw '*duplicate counter path*' -ExceptionType ([System.IO.InvalidDataException])
    }

    It 'discards repeated and backward samples without advancing the valid interval baseline' {
        $csvPath = Join-Path $script:perfMonTestRoot 'out-of-order.csv'
        Set-Content -LiteralPath $csvPath -Value @(
            $script:perfMonCsvHeader
            '"2026-01-15T12:00:01","5"'
            '"2026-01-15T12:00:01","6"'
            '"2026-01-15T12:00:00","7"'
            '"2026-01-15T12:00:03","8"'
        )

        $result = Invoke-TestPerfMonCsv -Path $csvPath

        $result.Samples.Value | Should -Be @(5, 8)
        $result.Samples[1].SampleWindowSeconds | Should -Be 2
        $result.Failures.SampleIndex | Should -Be @(1, 2)
        $result.Failures.ErrorCode | Should -Be @('NonIncreasingTimestamp', 'NonIncreasingTimestamp')
    }
}

Describe 'PerfMon capture with missing or malformed provider samples' {
    BeforeAll {
        $root = Join-Path $script:perfMonTestRoot 'direct-package'
        $null = New-Item -ItemType Directory -Path $root -ErrorAction Stop
        Set-Content -LiteralPath (Join-Path $root 'package.json') -Value @'
{"PackageSchemaVersion":"1.0.0","PackageVersion":"0.1.0","RunId":"perfmon-001","CollectionMode":"Direct","CreatedAtUtc":"2026-01-15T12:00:00.0000000Z"}
'@
        Set-Content -LiteralPath (Join-Path $root 'inventory.csv') -Value @(
            'ServerId,InstanceId,Platform'
            'SYN-PERFMON,instance-0001,OnPremises'
        )
        $script:perfMonCaptureParameters = @{
            ComputerName = '.'
            ServerId = 'SYN-PERFMON'
            InstanceId = 'instance-0001'
            RunId = 'perfmon-001'
            OutputRoot = $root
            ApproveDeepDive = $true
            DurationSeconds = 10
            SampleIntervalSeconds = 5
            Confirm = $false
        }
    }

    Describe 'PerfMon native tool safety and ownership' {
        BeforeAll {
            $systemDirectory = [Environment]::GetFolderPath([Environment+SpecialFolder]::System)
            $script:perfMonSystemToolPaths = @('logman.exe', 'relog.exe' | ForEach-Object { Join-Path $systemDirectory $_ })
        }

        BeforeEach {
            $work = New-Item -ItemType Directory -Path (Join-Path $script:perfMonTestRoot ([guid]::NewGuid().ToString('N')))
            $priorExitCode = Get-Variable LASTEXITCODE -Scope Global -ErrorAction Ignore
            $script:perfMonNative = @{
                Root = $work.FullName + '\'
                Temp = $env:TEMP
                Tmp = $env:TMP
                HadExitCode = $null -ne $priorExitCode
                PriorExitCode = $priorExitCode.Value
                Exists = $true
                Attributes = [IO.FileAttributes]::Normal
                Calls = [System.Collections.Generic.List[object]]::new()
                ExitCodes = @{}
                Cancellation = [System.Threading.CancellationTokenSource]::new()
            }
            $env:TEMP = $env:TMP = $script:perfMonNative.Root
            [IO.Path]::GetFullPath([IO.Path]::GetTempPath()) | Should -Be $script:perfMonNative.Root

            Mock Test-Path -ModuleName SSAS.HealthCheck {
                $path = [string]$LiteralPath[0]
                if ($path -in $script:perfMonSystemToolPaths) { return $script:perfMonNative.Exists }
                if ($path.StartsWith($script:perfMonNative.Root, [StringComparison]::OrdinalIgnoreCase)) {
                    return Microsoft.PowerShell.Management\Test-Path -LiteralPath $path
                }
                throw 'Unexpected PerfMon path probe.'
            }
            Mock Get-Item -ModuleName SSAS.HealthCheck {
                $path = [string]$LiteralPath[0]
                $state = $script:perfMonNative
                if ($path.StartsWith($state.Root, [StringComparison]::OrdinalIgnoreCase)) {
                    return Microsoft.PowerShell.Management\Get-Item -LiteralPath $path -ErrorAction Stop
                }
                if ($path -notin $script:perfMonSystemToolPaths) { throw 'Unexpected PerfMon tool path.' }

                $tool = [IO.Path]::GetFileName($path)
                [pscustomobject]@{
                    Attributes = $state.Attributes
                    # A script block in place of the executable simulates argument forwarding and the native exit status.
                    FullName = {
                        $stage = if ($tool -eq 'relog.exe') { 'relog' } else { $args[0] }
                        $state.Calls.Add([pscustomobject]@{ Stage = $stage; Arguments = $args })
                        if ($stage -eq 'create') {
                            $blgPath = [IO.Path]::GetFullPath($args[[Array]::IndexOf($args, '-o') + 1])
                            if (-not $blgPath.StartsWith($state.Root, [StringComparison]::OrdinalIgnoreCase)) {
                                throw 'Unexpected synthetic BLG destination.'
                            }
                            [IO.File]::WriteAllText($blgPath, 'synthetic BLG')
                            $state.BlgPath = $blgPath
                        }
                        if ($stage -eq 'relog') {
                            $csvPath = [IO.Path]::GetFullPath($args[[Array]::IndexOf($args, '-o') + 1])
                            if ([IO.Path]::GetDirectoryName($csvPath) -ne [IO.Path]::GetDirectoryName($state.BlgPath)) {
                                throw 'Unexpected synthetic CSV destination.'
                            }
                            [IO.File]::WriteAllText($csvPath, 'synthetic partial CSV')
                            $state.CsvPath = $csvPath
                            if ($state.CancelOnRelog) { $state.Cancellation.Cancel() }
                        }
                        Set-Variable LASTEXITCODE -Scope Global -Value ([int]$state.ExitCodes[$stage])
                        'SYNTHETIC_NATIVE_STDOUT'
                        Write-Error 'SYNTHETIC_NATIVE_STDERR' -ErrorAction Continue
                    }.GetNewClosure()
                }
            }
            Mock Wait-SsasHealthDeepDiveInterval -ModuleName SSAS.HealthCheck {}
            Mock ConvertFrom-SsasHealthPerfMonCsv -ModuleName SSAS.HealthCheck { throw 'Unexpected CSV processing after capture failure.' }
        }

        AfterEach {
            if ($script:perfMonNative) {
                $env:TEMP = $script:perfMonNative.Temp
                $env:TMP = $script:perfMonNative.Tmp
                if ($script:perfMonNative.HadExitCode) {
                    Set-Variable LASTEXITCODE -Scope Global -Value $script:perfMonNative.PriorExitCode
                }
                else {
                    Remove-Variable LASTEXITCODE -Scope Global -ErrorAction Ignore
                }
                $script:perfMonNative.Cancellation.Dispose()
            }
        }

        It 'refuses <Scenario> native tool without invoking it' -ForEach @(
            @{ Scenario = 'a missing'; Exists = $false; Attributes = [IO.FileAttributes]::Normal; Message = '*unavailable*'; Exception = [InvalidOperationException] }
            @{ Scenario = 'a reparse-point'; Exists = $true; Attributes = [IO.FileAttributes]::ReparsePoint; Message = '*unsafe executable*'; Exception = [IO.InvalidDataException] }
        ) {
            $script:perfMonNative.Exists = $Exists
            $script:perfMonNative.Attributes = $Attributes

            { & $script:perfMonModule { Invoke-SsasHealthPerfMonTool -ToolName 'logman.exe' -Arguments @('query') } } |
                Should -Throw $Message -ExceptionType $Exception
            $script:perfMonNative.Calls.Count | Should -Be 0
        }

        It 'reports the nonzero tool exit code without forwarding native output' {
            $script:perfMonNative.ExitCodes.query = 23
            $forwarded = [System.Collections.Generic.List[object]]::new()

            {
                & $script:perfMonModule { Invoke-SsasHealthPerfMonTool -ToolName 'logman.exe' -Arguments @('query') } 2>&1 |
                    ForEach-Object { $forwarded.Add($_) }
            } | Should -Throw 'logman.exe failed with exit code 23.' -ExceptionType ([InvalidOperationException])
            $forwarded.Count | Should -Be 0
        }

        It 'cleans only its own work directory and collector when <Scenario>' -ForEach @(
            @{
                Scenario = 'start and delete both fail'
                ExitCodes = @{ start = 41; delete = 42 }
                Stages = @('create', 'start', 'stop', 'delete')
                CancelOnRelog = $false
                Message = '*and owned collector cleanup failed*'
                Exception = [InvalidOperationException]
            }
            @{
                Scenario = 'relog fails after writing a partial CSV'
                ExitCodes = @{ relog = 19 }
                Stages = @('create', 'start', 'stop', 'delete', 'relog')
                CancelOnRelog = $false
                Message = '*Logman capture or CSV processing failed*'
                Exception = [InvalidOperationException]
            }
            @{
                Scenario = 'cancellation is observed during relog conversion'
                ExitCodes = @{ relog = 19 }
                Stages = @('create', 'start', 'stop', 'delete', 'relog')
                CancelOnRelog = $true
                Message = '*cancelled and temporary files were removed*'
                Exception = [OperationCanceledException]
            }
        ) {
            $state = $script:perfMonNative
            $state.ExitCodes = $ExitCodes
            $state.CancelOnRelog = $CancelOnRelog
            $unrelated = Join-Path $state.Root 'unrelated.csv'
            Set-Content -LiteralPath $unrelated -Value 'unrelated synthetic file'

            {
                & $script:perfMonModule {
                    param($Token)
                    $counter = @{ CounterId = 'processor-total'; CounterPath = '\Processor(_Total)\% Processor Time'; CounterGroup = 'Windows'; Unit = 'Percent' }
                    Invoke-SsasHealthPerfMonLogmanCapture -CounterDefinitions @($counter) -InstanceName SYNTHETIC `
                        -DurationSeconds 2 -SampleIntervalSeconds 1 -CancellationToken $Token
                } $state.Cancellation.Token
            } | Should -Throw $Message -ExceptionType $Exception

            $state.Calls.Stage | Should -Be $Stages
            $ownedCollector = $state.Calls[0].Arguments[2]
            $ownedCollector | Should -Match '^SSASHC_[0-9a-f]{32}$'
            $state.Calls[1..3] | ForEach-Object { $_.Arguments[1] | Should -BeExactly $ownedCollector }
            if ($Stages -contains 'relog') {
                $state.Calls[4].Arguments[0] | Should -BeExactly $state.BlgPath
                $state.CsvPath | Should -Not -BeNullOrEmpty
            }
            Should -Invoke ConvertFrom-SsasHealthPerfMonCsv -ModuleName SSAS.HealthCheck -Times 0 -Exactly -Scope It
            Test-Path -LiteralPath (Split-Path -Parent $state.BlgPath) | Should -BeFalse
            Get-Content -LiteralPath $unrelated | Should -BeExactly 'unrelated synthetic file'
        }
    }

    BeforeEach {
        Mock Wait-SsasHealthDeepDiveInterval -ModuleName SSAS.HealthCheck {}
    }

    It 'reports a failed capture when every counter returns no instances' {
        Mock Get-Counter -ModuleName SSAS.HealthCheck { [pscustomobject]@{ CounterSamples = @() } }

        $result = Get-SsasHealthWindowsDeepDivePerfMonEvidence @script:perfMonCaptureParameters
        $evidence = Get-Content -LiteralPath $result.EvidencePath -Raw | ConvertFrom-Json

        $result.Status | Should -Be 'Failed'
        $evidence.Samples.Count | Should -Be 0
        $evidence.Counters.Status | Select-Object -Unique | Should -Be 'Failed'
        $evidence.Failures.Count | Should -Be ($evidence.SampleRoundCount * $evidence.Counters.Count)
    }

    It 'discards the entire malformed counter round while retaining other counters' {
        $script:perfMonSampleTime = [DateTime]::UtcNow
        Mock Get-Counter -ModuleName SSAS.HealthCheck {
            $script:perfMonSampleTime = $script:perfMonSampleTime.AddMilliseconds(1)
            $valid = [pscustomobject]@{ CookedValue = 5; Timestamp = $script:perfMonSampleTime }
            $items = if ($Counter -contains '\Processor(_Total)\% Processor Time') {
                $valid
                [pscustomobject]@{ CookedValue = 6; Timestamp = 'SYNTHETIC_BAD_TIMESTAMP'; InstanceName = 'SYNTHETIC_INSTANCE' }
            }
            else {
                $valid
            }
            [pscustomobject]@{ CounterSamples = @($items) }
        }

        $result = Get-SsasHealthWindowsDeepDivePerfMonEvidence @script:perfMonCaptureParameters
        $json = Get-Content -LiteralPath $result.EvidencePath -Raw
        $evidence = $json | ConvertFrom-Json

        $result.Status | Should -Be 'Partial'
        ($evidence.Counters | Where-Object Status -eq 'Failed').CounterId | Should -Be 'processor-total'
        $evidence.Samples.Count | Should -BeGreaterThan 0
        $evidence.Samples.CounterId | Should -Not -Contain 'processor-total'
        $evidence.Failures.Count | Should -Be $evidence.SampleRoundCount
        $evidence.Failures.ErrorCode | Select-Object -Unique | Should -Be 'System.IO.InvalidDataException'
        $json | Should -Not -Match 'SYNTHETIC_BAD_TIMESTAMP|SYNTHETIC_INSTANCE'
    }
}
