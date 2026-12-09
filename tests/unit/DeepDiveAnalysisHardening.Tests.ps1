BeforeAll {
    $script:deepDiveHardeningRoot = Join-Path $PSScriptRoot '..\..'
    $script:deepDiveHardeningModule = Import-Module `
        (Join-Path $script:deepDiveHardeningRoot 'src\SSAS.HealthCheck\SSAS.HealthCheck.psd1') `
        -Force -PassThru

    function New-SyntheticXEventContext {
        [CmdletBinding(SupportsShouldProcess)]
        param(
            [Parameter(Mandatory)]
            [string] $Root
        )

        $relativePath = 'runs/synthetic-run/SYN-DD-01/xevents/ssas-xevents.json'
        $path = Join-Path $Root ($relativePath.Replace('/', [IO.Path]::DirectorySeparatorChar))
        if ($PSCmdlet.ShouldProcess($path, 'Create synthetic XEvents artifact')) {
            $null = New-Item -ItemType Directory -Path (Split-Path -Parent $path) -Force
        }
        $capture = [ordered]@{
            SchemaVersion = '1.0.0'
            RunId = 'synthetic-run'
            ServerId = 'SYN-DD-01'
            InstanceId = 'synthetic-instance'
            CollectionMode = 'Direct'
            Engine = 'SSAS'
            PayloadPolicy = 'MetadataOnly'
            CaptureId = 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa'
            CollectorName = 'Get-SsasHealthSSASXEventEvidence'
            StartedAtUtc = '2026-01-15T12:00:00Z'
            EndedAtUtc = '2026-01-15T12:00:02Z'
            RequestedDurationSeconds = 2
            Status = 'Succeeded'
            EventCount = 1
            RejectedEventCount = 0
            Truncated = $false
            BufferDroppedEventCount = 0
            BufferTruncated = $false
            Events = @(@{
                    EventName = 'AuditServerStartsAndStops'
                    EventTimeUtc = '2026-01-15T12:00:01Z'
                })
        }
        if ($PSCmdlet.ShouldProcess($path, 'Write synthetic XEvents artifact')) {
            $capture | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $path -Encoding utf8
        }
        $hash = (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash.ToLowerInvariant()
        $artifact = [pscustomobject]@{
            EvidenceId = 'synthetic-xevent-001'
            RelativePath = $relativePath
            Status = 'Succeeded'
            Sha256 = $hash
            InstanceId = 'synthetic-instance'
            CollectionMode = 'Direct'
        }
        $record = [pscustomobject]@{
            EvidenceId = $artifact.EvidenceId
            RelativePath = $relativePath
            Status = 'Succeeded'
            RunId = 'synthetic-run'
            ServerId = 'SYN-DD-01'
            SourceSha256 = $hash
            InstanceId = 'synthetic-instance'
        }
        [pscustomobject]@{
            Root = $Root
            Path = $path
            Capture = $capture
            Record = $record
            Artifact = $artifact
            VerifiedCanonical = [pscustomobject]@{
                Manifest = [pscustomobject]@{ Artifacts = @($artifact) }
                Canonical = [pscustomobject]@{
                    RunId = 'synthetic-run'
                    Evidence = @($record)
                }
            }
        }
    }

    function Update-SyntheticXEventHash {
        [CmdletBinding(SupportsShouldProcess)]
        param(
            [Parameter(Mandatory)]
            [pscustomobject] $Context
        )

        $hash = (Get-FileHash -LiteralPath $Context.Path -Algorithm SHA256).Hash.ToLowerInvariant()
        if ($PSCmdlet.ShouldProcess($Context.Path, 'Update synthetic XEvents hashes')) {
            $Context.Artifact.Sha256 = $hash
            $Context.Record.SourceSha256 = $hash
        }
    }

    function Invoke-SyntheticXEventRead {
        param(
            [Parameter(Mandatory)]
            [pscustomobject] $Context
        )

        & $script:deepDiveHardeningModule {
            param($PackageRoot, $VerifiedCanonical)
            Get-SsasHealthDeepDiveXEventCapture -PackageRoot $PackageRoot -VerifiedCanonical $VerifiedCanonical
        } $Context.Root $Context.VerifiedCanonical
    }
}

Describe 'Deep Dive counter input hardening' {
    It 'rejects samples outside the round or unit contract and malformed instance accounting' {
        & $script:deepDiveHardeningModule {
            $counter = @{
                CounterId = 'processor-total'
                CounterPath = '\Processor(_Total)\% Processor Time'
                Unit = 'Percent'
            }
            $started = [DateTimeOffset]::Parse('2026-01-15T12:00:00Z')
            $ended = $started.AddSeconds(3)
            $newCapture = {
                param($Samples, $RoundCount)
                @{
                    MaximumSampleRounds = 1
                    SampleRoundCount = $RoundCount
                    Counters = @(@{
                        CounterId = 'processor-total'
                        CounterPath = '\Processor(_Total)\% Processor Time'
                        Unit = 'Percent'
                        Status = 'Succeeded'
                        ExpectedSampleRounds = 1
                        SuccessfulSampleRounds = 1
                        ErrorCount = 0
                    })
                    Samples = @($Samples)
                    Failures = @()
                }
            }
            $sample = @{
                CounterId = 'processor-total'
                SampleIndex = 0
                TimestampUtc = '2026-01-15T12:00:01Z'
                SampleWindowSeconds = $null
                InstanceName = 'instance-a'
                Value = 5
                Unit = 'Percent'
            }

            $outsideRounds = & $newCapture @(@{ } + $sample) 1
            $outsideRounds.Samples[0].SampleIndex = 1
            {
                Get-SsasHealthDeepDiveCounterSummary -Capture $outsideRounds -Counter $counter `
                    -CaptureStartedAt $started -CaptureEndedAt $ended
            } | Should -Throw '*does not match its capture rounds or unit*'

            $wrongUnitSample = @{ } + $sample
            $wrongUnitSample.Unit = 'Count'
            $wrongUnit = & $newCapture @($wrongUnitSample) 1
            {
                Get-SsasHealthDeepDiveCounterSummary -Capture $wrongUnit -Counter $counter `
                    -CaptureStartedAt $started -CaptureEndedAt $ended
            } | Should -Throw '*does not match its capture rounds or unit*'

            $firstWindowSample = @{ } + $sample
            $firstWindowSample.SampleWindowSeconds = 1
            $firstWindow = & $newCapture @($firstWindowSample) 1
            {
                Get-SsasHealthDeepDiveCounterSummary -Capture $firstWindow -Counter $counter `
                    -CaptureStartedAt $started -CaptureEndedAt $ended
            } | Should -Throw '*must not declare a prior sample window*'

            $tooManyInstances = @(
                for ($index = 0; $index -lt 17; $index++) {
                    $instanceSample = @{ } + $sample
                    $instanceSample.InstanceName = "instance-$index"
                    $instanceSample
                }
            )
            $overflow = & $newCapture $tooManyInstances 1
            {
                Get-SsasHealthDeepDiveCounterSummary -Capture $overflow -Counter $counter `
                    -CaptureStartedAt $started -CaptureEndedAt $ended
            } | Should -Throw '*exceeds the reviewed instance limit*'
        } | Out-Null
    }
}

Describe 'Deep Dive XEvents provenance and metadata hardening' {
    It 'rejects <Scenario> from synthetic metadata without consulting a live source' -ForEach @(
        @{ Scenario = 'a non-canonical evidence path'; Mutation = 'InvalidPath'; Message = '*Invalid XEvents evidence path*' }
        @{ Scenario = 'mismatched canonical provenance'; Mutation = 'Provenance'; Message = '*XEvents evidence provenance is invalid*' }
        @{ Scenario = 'a missing capture file'; Mutation = 'MissingFile'; Message = '*path is missing or unsafe*' }
        @{ Scenario = 'a changed file hash'; Mutation = 'HashMismatch'; Message = '*file safety, size, or SHA-256 check*' }
        @{ Scenario = 'loss indicators reported as complete'; Mutation = 'LossStatus'; Message = '*status conflicts with its loss indicators*' }
        @{ Scenario = 'a capture window whose end precedes its start'; Mutation = 'ReversedWindow'; Message = '*capture window is reversed*' }
        @{ Scenario = 'a timestamp without an explicit offset'; Mutation = 'NoOffset'; Message = '*lacks an explicit UTC offset*' }
    ) {
        $context = New-SyntheticXEventContext -Root (Join-Path $TestDrive ([guid]::NewGuid().ToString('N')))
        switch ($Mutation) {
            'InvalidPath' {
                $context.Record.RelativePath = 'runs/synthetic-run/SYN-DD-01/xevents/unexpected.json'
            }
            'Provenance' {
                $context.Record.SourceSha256 = 'f' * 64
            }
            'MissingFile' {
                Remove-Item -LiteralPath $context.Path -Force
            }
            'HashMismatch' {
                Set-Content -LiteralPath $context.Path -Value '{"synthetic":"tampered"}' -Encoding utf8
            }
            'LossStatus' {
                $context.Capture.RejectedEventCount = 1
                $context.Capture | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $context.Path -Encoding utf8
                Update-SyntheticXEventHash -Context $context
            }
            'ReversedWindow' {
                $context.Capture.EndedAtUtc = '2026-01-15T11:59:59Z'
                $context.Capture | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $context.Path -Encoding utf8
                Update-SyntheticXEventHash -Context $context
            }
            'NoOffset' {
                $context.Capture.Events[0].EventTimeUtc = '2026-01-15T12:00:01'
                $context.Capture | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $context.Path -Encoding utf8
                Update-SyntheticXEventHash -Context $context
            }
        }

        { Invoke-SyntheticXEventRead -Context $context } | Should -Throw $Message
    }

    It 'rejects a schema validator result that is false' {
        $context = New-SyntheticXEventContext -Root (Join-Path $TestDrive ([guid]::NewGuid().ToString('N')))
        Mock -CommandName Test-Json -ModuleName SSAS.HealthCheck { $false }

        { Invoke-SyntheticXEventRead -Context $context } |
            Should -Throw '*XEvents evidence does not match its schema*'
        Should -Invoke -CommandName Test-Json -ModuleName SSAS.HealthCheck -Times 1 -Exactly
    }

    It 'detects a file that changes while capture metadata is being read' {
        $context = New-SyntheticXEventContext -Root (Join-Path $TestDrive ([guid]::NewGuid().ToString('N')))
        $script:deepDiveHashChecks = 0
        $script:deepDiveExpectedHash = (Get-FileHash -LiteralPath $context.Path -Algorithm SHA256).Hash.ToLowerInvariant()
        Mock -CommandName Get-SsasHealthSha256 -ModuleName SSAS.HealthCheck {
            $script:deepDiveHashChecks++
            if ($script:deepDiveHashChecks -ge 3) {
                return '0' * 64
            }
            $script:deepDiveExpectedHash
        }

        { Invoke-SyntheticXEventRead -Context $context } |
            Should -Throw '*XEvents evidence changed while it was being read*'
        $script:deepDiveHashChecks | Should -Be 3
    }
}
