[System.Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', '', Justification = 'Pester shares BeforeEach fixtures with It blocks.')]
param()

BeforeAll {
    $repoRoot = Join-Path $PSScriptRoot '..\..'
    $script:snapshotModule = Import-Module (Join-Path $repoRoot 'src\SSAS.HealthCheck\SSAS.HealthCheck.psd1') -Force -PassThru
    $script:snapshotSchema = Join-Path $repoRoot 'schemas\raw\ssas-dmv-snapshots.schema.json'
    $script:snapshotRules = Join-Path $repoRoot 'config\rules\baseline.json'
    $script:snapshotTestRoot = Join-Path $repoRoot "out\dmv-snapshots-tests-$([guid]::NewGuid().ToString('N'))"
    $null = New-Item -ItemType Directory -Path $script:snapshotTestRoot -Force
    & $script:snapshotModule {
        function script:Invoke-ASCmd {
            [CmdletBinding()]
            [System.Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '', Justification = 'Pester mocks bind the provider parameters.')]
            param([string] $Server, [string] $Query, [int] $QueryTimeout, [int] $ConnectionTimeout, [PSCredential] $Credential)
            throw 'Unmocked snapshot provider call.'
        }
    }

    function New-TestDmvSnapshotStaging {
        [CmdletBinding(SupportsShouldProcess)]
        [OutputType([hashtable])]
        param()

        $root = Join-Path $script:snapshotTestRoot ([guid]::NewGuid().ToString('N'))
        if (-not $PSCmdlet.ShouldProcess($root, 'Create synthetic staging')) { return }
        $null = New-Item -ItemType Directory -Path $root
        @'
{"PackageSchemaVersion":"1.0.0","PackageVersion":"0.1.0","RunId":"dmv-001","CollectionMode":"Direct","CreatedAtUtc":"2026-01-01T00:00:00.0000000Z"}
'@ | Set-Content -LiteralPath (Join-Path $root 'package.json')
        'ServerId,InstanceId,Platform', 'SYN-01,instance-0001,OnPremises' |
            Set-Content -LiteralPath (Join-Path $root 'inventory.csv')
        @{
            Server = 'synthetic-endpoint.example.invalid'
            ServerId = 'SYN-01'
            InstanceId = 'instance-0001'
            RunId = 'dmv-001'
            OutputRoot = $root
            ApproveDeepDive = $true
            ParentCaptureId = 'dmv-001-SYN-01-20260101T000000.0000000Z'
            DurationSeconds = 3
            SampleIntervalSeconds = 1
            MaximumSamples = 1
            Confirm = $false
        }
    }

    function Invoke-TestDmvSnapshot {
        param([hashtable] $Parameters)
        Get-SsasHealthSSASDmvSnapshotEvidence @Parameters
    }

    function Assert-TestDmvSnapshot {
        param([object] $Evidence, [string] $RelativePath)
        & $script:snapshotModule {
            param($Data, $Path)
            Assert-SsasHealthDmvSnapshotEvidence -Evidence $Data -RelativePath $Path
        } $Evidence $RelativePath
    }

    function Get-TestDmvSnapshotResponse {
        param([string] $Query)
        $rows = switch -Regex ($Query) {
            'DBSCHEMA_TABLES' {
                foreach ($name in @('SESSIONS', 'COMMANDS', 'JOBS', 'LOCKS', 'TRANSACTIONS', 'MEMORYGRANT')) {
                    "<row><TABLE_NAME>DISCOVER_$name</TABLE_NAME></row>"
                }
            }
            'DISCOVER_SESSIONS' {
                '<row><SESSION_SPID>54781</SESSION_SPID><SESSION_CPU_TIME_MS>12</SESSION_CPU_TIME_MS><SESSION_ID>11111111-1111-1111-1111-111111111111</SESSION_ID><SESSION_STATUS>2</SESSION_STATUS><SESSION_ELAPSED_TIME_MS>24</SESSION_ELAPSED_TIME_MS><SESSION_USED_MEMORY>32</SESSION_USED_MEMORY><SESSION_USER_NAME>RAW_USER_CANARY</SESSION_USER_NAME><SESSION_CURRENT_DATABASE>RAW_DATABASE_CANARY</SESSION_CURRENT_DATABASE></row>'
            }
            'DISCOVER_COMMANDS' {
                '<row><SESSION_SPID>54781</SESSION_SPID><COMMAND_ELAPSED_TIME_MS>19</COMMAND_ELAPSED_TIME_MS><COMMAND_CPU_TIME_MS>10</COMMAND_CPU_TIME_MS><SESSION_COMMAND_COUNT>9</SESSION_COMMAND_COUNT><COMMAND_TEXT>RAW_QUERY_CANARY</COMMAND_TEXT></row>'
            }
            'DISCOVER_JOBS' {
                '<row><SPID>54781</SPID><JOB_ID>51743</JOB_ID><JOB_TOTAL_TIME_MS>6</JOB_TOTAL_TIME_MS><JOB_EXECUTION_TIME_MS>5</JOB_EXECUTION_TIME_MS><JOB_DESCRIPTION>RAW_JOB_CANARY</JOB_DESCRIPTION></row>'
            }
            'DISCOVER_LOCKS' {
                '<row><SPID>54781</SPID><LOCK_ID>22222222-2222-2222-2222-222222222222</LOCK_ID><LOCK_TRANSACTION_ID>33333333-3333-3333-3333-333333333333</LOCK_TRANSACTION_ID><LOCK_STATUS>0</LOCK_STATUS><LOCK_TYPE>4</LOCK_TYPE><LOCK_OBJECT_ID><OBJECT>RAW_OBJECT_CANARY</OBJECT><row><LOCK_STATUS>1</LOCK_STATUS></row></LOCK_OBJECT_ID></row>'
            }
            'DISCOVER_TRANSACTIONS' {
                '<row><TRANSACTION_ID>{33333333-3333-3333-3333-333333333333}</TRANSACTION_ID><TRANSACTION_SESSION_ID>11111111-1111-1111-1111-111111111111</TRANSACTION_SESSION_ID><TRANSACTION_ELAPSED_TIME_MS>27</TRANSACTION_ELAPSED_TIME_MS><TRANSACTION_CPU_TIME_MS>15</TRANSACTION_CPU_TIME_MS></row>'
            }
            'DISCOVER_MEMORYGRANT' {
                '<row><SPID>54781</SPID><MemoryGranted>123</MemoryGranted><MemoryUsed>99</MemoryUsed><Blocked>0</Blocked></row>'
            }
        }
        '<return xmlns="urn:schemas-microsoft-com:xml-analysis"><root xmlns="urn:schemas-microsoft-com:xml-analysis:rowset">' +
            ($rows -join '') + '</root></return>'
    }
}

AfterAll {
    if ($script:snapshotModule) {
        & $script:snapshotModule { Remove-Item Function:\script:Invoke-ASCmd }
    }
    if ($script:snapshotTestRoot) { Remove-Item -LiteralPath $script:snapshotTestRoot -Recurse -Force }
}

Describe 'Bounded SSAS DMV Deep Dive snapshots' {
    BeforeEach {
        $parameters = New-TestDmvSnapshotStaging
        Mock Invoke-ASCmd -ModuleName SSAS.HealthCheck { Get-TestDmvSnapshotResponse $Query }
    }

    It 'publishes linked, schema-validated and interval-bounded minimized metadata' {
        $parameters.MaximumSamples = 2
        $result = Invoke-TestDmvSnapshot $parameters
        $result.Status | Should -Be 'Succeeded'
        $result.SampleCount | Should -Be 2
        $result.ParentCaptureId | Should -BeExactly $parameters.ParentCaptureId
        $result.CaptureId | Should -Match '^[0-9a-f]{32}$'
        $result.RelativePath | Should -BeExactly "runs/dmv-001/SYN-01/deepdive/dmv-snapshots-$($result.CaptureId).json"
        $result.OutputBytes | Should -Be (Get-Item -LiteralPath $result.OutputPath).Length
        Test-Json -LiteralPath $result.OutputPath -SchemaFile $script:snapshotSchema | Should -BeTrue
        $json = Get-Content -LiteralPath $result.OutputPath -Raw
        $json | Should -Not -Match 'RAW_|synthetic-endpoint|:\s*(?:54781|51743)\b|11111111-1111|22222222-2222|33333333-3333|<root'
        $evidence = $json | ConvertFrom-Json -AsHashtable
        $evidence.RunId | Should -BeExactly $parameters.RunId
        $evidence.ServerId | Should -BeExactly $parameters.ServerId
        $evidence.InstanceId | Should -BeExactly $parameters.InstanceId
        $evidence.StopReason | Should -BeExactly 'SampleLimit'
        ($evidence.Samples[1].ElapsedMilliseconds - $evidence.Samples[0].ElapsedMilliseconds) | Should -BeGreaterOrEqual 1000
        $rows = $evidence.Samples[0].Rowsets
        $rows.DISCOVER_LOCKS.Rows.Count | Should -Be 1
        $rows.DISCOVER_LOCKS.Rows[0].TransactionAlias | Should -BeExactly $rows.DISCOVER_TRANSACTIONS.Rows[0].TransactionAlias
        $rows.DISCOVER_SESSIONS.Rows[0].SessionAlias | Should -BeExactly $rows.DISCOVER_TRANSACTIONS.Rows[0].SessionAlias
        $rows.DISCOVER_SESSIONS.Rows[0].SessionSpidAlias | Should -BeExactly $evidence.Samples[1].Rowsets.DISCOVER_COMMANDS.Rows[0].SessionSpidAlias
        $rows.DISCOVER_SESSIONS.Rows[0].SessionSpidAlias | Should -Not -BeExactly $rows.DISCOVER_JOBS.Rows[0].SpidAlias
        $rows.DISCOVER_MEMORYGRANT.Rows[0].Blocked | Should -BeFalse
        Should -Invoke Invoke-ASCmd -ModuleName SSAS.HealthCheck -Exactly -Times 13
        Should -Invoke Invoke-ASCmd -ModuleName SSAS.HealthCheck -Exactly -Times 0 -ParameterFilter {
            $Query -match '\*|COMMAND_TEXT|LOCK_OBJECT_ID|SESSION_USER_NAME|SESSION_CURRENT_DATABASE|JOB_DESCRIPTION' -or
            $QueryTimeout -notin 1..3 -or $ConnectionTimeout -notin 1..3
        }
    }

    It 'reports unsupported rowsets and columns, sanitized failures, and server/client row limits' {
        $parameters.MaximumRowsPerRowset = 1
        Mock Invoke-ASCmd -ModuleName SSAS.HealthCheck -ParameterFilter { $Query -match 'DBSCHEMA_TABLES' } {
            (Get-TestDmvSnapshotResponse $Query).Replace('<row><TABLE_NAME>DISCOVER_MEMORYGRANT</TABLE_NAME></row>', '')
        }
        Mock Invoke-ASCmd -ModuleName SSAS.HealthCheck -ParameterFilter { $Query -match 'JOB_EXECUTION_TIME_MS' } {
            throw 'The column JOB_EXECUTION_TIME_MS was not found RAW_PROVIDER_CANARY.'
        }
        Mock Invoke-ASCmd -ModuleName SSAS.HealthCheck -ParameterFilter { $Query -match 'DISCOVER_COMMANDS' } {
            throw 'Unexpected provider failure RAW_PROVIDER_CANARY.'
        }
        Mock Invoke-ASCmd -ModuleName SSAS.HealthCheck -ParameterFilter { $Query -match 'DISCOVER_LOCKS' } {
            (Get-TestDmvSnapshotResponse $Query).Replace('</root>', '<row><LOCK_STATUS>1</LOCK_STATUS></row></root>')
        }
        $result = Invoke-TestDmvSnapshot $parameters
        $result.Status | Should -Be 'Partial'
        $json = Get-Content -LiteralPath $result.OutputPath -Raw
        $json | Should -Not -Match 'RAW_'
        $rows = ($json | ConvertFrom-Json).Samples[0].Rowsets
        $rows.DISCOVER_MEMORYGRANT.Status | Should -BeExactly 'NotSupported'
        $rows.DISCOVER_MEMORYGRANT.ReasonCodes | Should -BeExactly 'RowsetNotAdvertised'
        $rows.DISCOVER_JOBS.Status | Should -BeExactly 'Partial'
        $rows.DISCOVER_JOBS.ReasonCodes | Should -BeExactly 'ReducedProjection'
        $rows.DISCOVER_COMMANDS.ReasonCodes | Should -BeExactly 'QueryFailed'
        $rows.DISCOVER_LOCKS.Rows.Count | Should -Be 1
        $rows.DISCOVER_LOCKS.ReasonCodes | Should -BeExactly 'RowLimit'
        Should -Invoke Invoke-ASCmd -ModuleName SSAS.HealthCheck -Exactly -Times 0 -ParameterFilter { $Query -match 'FROM \$SYSTEM.DISCOVER_MEMORYGRANT' }
        Should -Invoke Invoke-ASCmd -ModuleName SSAS.HealthCheck -Exactly -Times 1 -ParameterFilter { $Query -match '^SELECT TOP 2 .+DISCOVER_LOCKS$' }
    }

    It 'falls back to fixed projections when DMV discovery is unavailable and rejects XMLA faults' {
        Mock Invoke-ASCmd -ModuleName SSAS.HealthCheck {
            '<root xmlns="urn:schemas-microsoft-com:xml-analysis:rowset"><Exception/><Messages><Error Description="RAW_RESPONSE_CANARY"/></Messages></root>'
        }
        Mock Invoke-ASCmd -ModuleName SSAS.HealthCheck -ParameterFilter { $Query -match 'DISCOVER_TRANSACTIONS' } {
            throw 'The DISCOVER_TRANSACTIONS request type was not recognized by the server.'
        }
        $result = Invoke-TestDmvSnapshot $parameters
        $result.Status | Should -Be 'Failed'
        $evidence = Get-Content -LiteralPath $result.OutputPath -Raw | ConvertFrom-Json
        $evidence.DiscoveryStatus | Should -BeExactly 'Unavailable'
        $evidence.Samples[0].Rowsets.DISCOVER_TRANSACTIONS.ReasonCodes | Should -BeExactly 'RowsetRejected'
        $evidence.Samples[0].Rowsets.DISCOVER_SESSIONS.ReasonCodes | Should -BeExactly 'InvalidResponse'
        Should -Invoke Invoke-ASCmd -ModuleName SSAS.HealthCheck -Exactly -Times 7
    }

    It 'rejects an oversized provider response and keeps only valid fields from other rowsets' {
        $parameters.DurationSeconds = 10
        Mock Invoke-ASCmd -ModuleName SSAS.HealthCheck -ParameterFilter { $Query -match 'DISCOVER_MEMORYGRANT$' } {
            'x' * (4MB + 1)
        }
        Mock Invoke-ASCmd -ModuleName SSAS.HealthCheck -ParameterFilter { $Query -match 'DISCOVER_SESSIONS$' } {
            (Get-TestDmvSnapshotResponse $Query).Replace('<SESSION_CPU_TIME_MS>12</SESSION_CPU_TIME_MS>',
                '<SESSION_CPU_TIME_MS>RAW_INVALID_CANARY</SESSION_CPU_TIME_MS>')
        }
        $result = Invoke-TestDmvSnapshot $parameters
        $result.Status | Should -BeExactly 'Partial'
        $json = Get-Content -LiteralPath $result.OutputPath -Raw
        ($json -match 'RAW_INVALID_CANARY') | Should -BeFalse
        $rowsets = ($json | ConvertFrom-Json -AsHashtable).Samples[0].Rowsets
        $rowsets.DISCOVER_MEMORYGRANT.ReasonCodes | Should -BeExactly 'ResponseByteLimit'
        $rowsets.DISCOVER_MEMORYGRANT.Rows.Count | Should -Be 0
        $rowsets.DISCOVER_SESSIONS.ReasonCodes | Should -BeExactly 'MissingOrInvalidFields'
        $rowsets.DISCOVER_SESSIONS.Rows[0].ContainsKey('CpuTimeMs') | Should -BeFalse
        $rowsets.DISCOVER_SESSIONS.Rows[0].StateCode | Should -Be 2
    }

    It 'checks staging mode, seal, aliases, and explicit approval before contacting SSAS' {
        $parameters.ApproveDeepDive = $false
        { Invoke-TestDmvSnapshot $parameters } | Should -Throw '*ApproveDeepDive*'
        $parameters.ApproveDeepDive = $true
        $validParent = $parameters.ParentCaptureId
        $parameters.ParentCaptureId = 'other-SYN-01-20260101T000000.0000000Z'
        { Invoke-TestDmvSnapshot $parameters } | Should -Throw '*ParentCaptureId*'
        $parameters.ParentCaptureId = $validParent
        $parameters.InstanceId = 'instance-0002'
        { Invoke-TestDmvSnapshot $parameters } | Should -Throw '*match one inventory row*'
        $parameters.InstanceId = 'instance-0001'
        $manifest = Join-Path $parameters.OutputRoot 'manifest.json'
        '{}' | Set-Content -LiteralPath $manifest
        { Invoke-TestDmvSnapshot $parameters } | Should -Throw '*before the Direct package is sealed*'
        Remove-Item -LiteralPath $manifest
        $packagePath = Join-Path $parameters.OutputRoot 'package.json'
        (Get-Content -LiteralPath $packagePath -Raw).Replace('"Direct"', '"OfflineExport"') | Set-Content -LiteralPath $packagePath
        { Invoke-TestDmvSnapshot $parameters } | Should -Throw '*valid unsealed Direct staging metadata*'
        Should -Invoke Invoke-ASCmd -ModuleName SSAS.HealthCheck -Exactly -Times 0
    }

    It 'does not contact the provider or create staging or tracking output under WhatIf' {
        $parameters.ApproveDeepDive = $false
        $parameters.OutputRoot = Join-Path $parameters.OutputRoot 'nonexistent'
        $parameters.WhatIf = $true
        $parameters.OperationalOutputRoot = Join-Path $script:snapshotTestRoot 'whatif-tracking'
        $result = Invoke-TestDmvSnapshot $parameters
        $result.Status | Should -Be 'NotCollected'
        Test-Path -LiteralPath $parameters.OutputRoot | Should -BeFalse
        Test-Path -LiteralPath $parameters.OperationalOutputRoot | Should -BeFalse
        Should -Invoke Invoke-ASCmd -ModuleName SSAS.HealthCheck -Exactly -Times 0
    }

    It 'cancels in the interval wait without publishing a partial artifact' {
        $parameters.MaximumSamples = 2
        $script:cancelSnapshot = [System.Threading.CancellationTokenSource]::new()
        try {
            $parameters.CancellationToken = $script:cancelSnapshot.Token
            Mock Invoke-ASCmd -ModuleName SSAS.HealthCheck -ParameterFilter { $Query -match 'DISCOVER_MEMORYGRANT$' } {
                $script:cancelSnapshot.CancelAfter(200)
                Get-TestDmvSnapshotResponse $Query
            }
            try {
                $null = Invoke-TestDmvSnapshot $parameters
                throw 'Expected cancellation.'
            }
            catch {
                $_.Exception.InnerException | Should -BeOfType ([System.OperationCanceledException])
            }
            Test-Path -LiteralPath (Join-Path $parameters.OutputRoot 'runs') | Should -BeFalse
            Should -Invoke Invoke-ASCmd -ModuleName SSAS.HealthCheck -Exactly -Times 7
        }
        finally { $script:cancelSnapshot.Dispose() }
    }

    It 'does not publish when the output byte cap is exceeded' {
        $parameters.MaximumOutputBytes = 1024
        { Invoke-TestDmvSnapshot $parameters } | Should -Throw '*exceeds MaximumOutputBytes*'
        Test-Path -LiteralPath (Join-Path $parameters.OutputRoot 'runs') | Should -BeFalse
    }

    It 'rechecks the seal after sampling and does not change the sealed package' {
        $script:snapshotSealPath = Join-Path $parameters.OutputRoot 'manifest.json'
        Mock Invoke-ASCmd -ModuleName SSAS.HealthCheck -ParameterFilter { $Query -match 'DISCOVER_MEMORYGRANT$' } {
            '{}' | Set-Content -LiteralPath $script:snapshotSealPath
            Get-TestDmvSnapshotResponse $Query
        }
        { Invoke-TestDmvSnapshot $parameters } | Should -Throw '*before the Direct package is sealed*'
        Test-Path -LiteralPath (Join-Path $parameters.OutputRoot 'runs') | Should -BeFalse
        Get-Content -LiteralPath $script:snapshotSealPath | Should -BeExactly '{}'
    }

    It 'drops a late provider response and never starts another request after the window' {
        $parameters.DurationSeconds = 2
        Mock Invoke-ASCmd -ModuleName SSAS.HealthCheck -ParameterFilter { $Query -match 'DISCOVER_SESSIONS$' } {
            Start-Sleep -Milliseconds 2100
            Get-TestDmvSnapshotResponse $Query
        }
        $result = Invoke-TestDmvSnapshot $parameters
        $result.Status | Should -Be 'Failed'
        $evidence = Get-Content -LiteralPath $result.OutputPath -Raw | ConvertFrom-Json
        $evidence.StopReason | Should -BeExactly 'WindowElapsed'
        $evidence.Samples[0].Rowsets.DISCOVER_SESSIONS.Status | Should -BeExactly 'NotCollected'
        $evidence.Samples[0].Rowsets.DISCOVER_SESSIONS.Rows.Count | Should -Be 0
        Should -Invoke Invoke-ASCmd -ModuleName SSAS.HealthCheck -Exactly -Times 2
    }

    It 'retains preceding captures and rotates opaque correlation aliases for a standalone capture' {
        $parameters.Remove('ParentCaptureId')
        $first = Invoke-TestDmvSnapshot $parameters
        $firstHash = (Get-FileHash -LiteralPath $first.OutputPath).Hash
        $second = Invoke-TestDmvSnapshot $parameters
        $second.CaptureId | Should -Not -Be $first.CaptureId
        $second.ParentCaptureId | Should -BeNullOrEmpty
        (Get-FileHash -LiteralPath $first.OutputPath).Hash | Should -BeExactly $firstHash
        $firstEvidence = Get-Content -LiteralPath $first.OutputPath -Raw | ConvertFrom-Json
        $secondEvidence = Get-Content -LiteralPath $second.OutputPath -Raw | ConvertFrom-Json
        $secondEvidence.Samples[0].Rowsets.DISCOVER_SESSIONS.Rows[0].SessionSpidAlias |
            Should -Not -Be $firstEvidence.Samples[0].Rowsets.DISCOVER_SESSIONS.Rows[0].SessionSpidAlias
    }

    It 'links the opted-in sampler to its orchestrator and redacts shareable execution output' {
        $parameters.OperationalOutputRoot = Join-Path $script:snapshotTestRoot 'tracked-ops'
        $parameters.DurationSeconds = 10
        $parameters.SampleIntervalSeconds = 10
        Mock Get-SsasHealthWindowsDeepDivePerfMonEvidence -ModuleName SSAS.HealthCheck {
            [pscustomobject]@{ Status = 'Succeeded'; CaptureId = 'c' * 32; OutputPath = 'synthetic-perfmon.json' }
        }
        Mock Invoke-ASCmd -ModuleName SSAS.HealthCheck -ParameterFilter { $Query -match 'DISCOVER_MEMORYGRANT$' } {
            throw 'Connection failure RAW_TRACKING_CANARY.'
        }
        $parameters.Remove('ParentCaptureId')
        $parameters.Remove('MaximumSamples')
        $parameters.ComputerName = 'synthetic-host.example.invalid'
        $parameters.Credential = [PSCredential]::new('synthetic-operator', [SecureString]::new())
        $result = Invoke-SsasHealthDeepDive @parameters -IncludeDmvSnapshots
        $result.Status | Should -Be 'Partial'
        $result.Captures[1].Kind | Should -BeExactly 'SSASDmvSnapshots'
        $sampled = Get-Content -LiteralPath $result.Captures[1].OutputPath -Raw | ConvertFrom-Json
        $sampled.ParentCaptureId | Should -BeExactly $result.CaptureId
        $journal = @(Get-ChildItem -LiteralPath $parameters.OperationalOutputRoot -Recurse -Filter 'execution-events.jsonl' -File)
        $journal.Count | Should -Be 1
        $events = Get-Content -LiteralPath $journal[0].FullName -Raw
        $events | Should -Match 'Collect\.DeepDiveDmvSnapshots\.Sampling'
        $events | Should -Match 'Collect\.DeepDiveDmvSnapshots\.Publish'
        ($events -match 'RAW_TRACKING_CANARY|synthetic-operator') | Should -BeFalse
        Should -Invoke Invoke-ASCmd -ModuleName SSAS.HealthCheck -Times 7 -Exactly -ParameterFilter {
            $Credential.UserName -ceq 'synthetic-operator'
        }
        $tracking = Get-Content -LiteralPath (Join-Path $journal[0].DirectoryName 'execution.json') -Raw | ConvertFrom-Json
        $node = $tracking.Attempts[0].Root.Children[0].Children[0]
        $node.OperationCode | Should -BeExactly 'Collect.DeepDive'
        $node.Children[0].OperationCode | Should -BeExactly 'Collect.DeepDiveDmvSnapshots'
        $node.Children[0].NodeType | Should -BeExactly 'Activity'
        $node.Children[0].Target.SsasInstance | Should -BeExactly $parameters.Server
        $node.Children[0].Children.NodeType | Select-Object -Unique | Should -BeExactly 'Subactivity'
        $shareable = Get-SsasHealthExecutionStatus -OperationalOutputRoot $parameters.OperationalOutputRoot `
            -WorkflowId $tracking.WorkflowId -Shareable
        (($shareable.Execution | ConvertTo-Json -Depth 20) -match 'synthetic-endpoint|synthetic-host|SYN-01|RAW_TRACKING_CANARY') |
            Should -BeFalse
    }

    It 'rejects forged identity, timing and outcome during semantic validation' {
        $result = Invoke-TestDmvSnapshot $parameters
        $evidence = Get-Content -LiteralPath $result.OutputPath -Raw | ConvertFrom-Json -AsHashtable
        { Assert-TestDmvSnapshot $evidence "$($result.RelativePath).forged" } | Should -Throw '*identity*'
        $elapsed = $evidence.Samples[0].ElapsedMilliseconds
        $evidence.Samples[0].ElapsedMilliseconds = 4000
        { Assert-TestDmvSnapshot $evidence $result.RelativePath } | Should -Throw '*timestamps or interval*'
        $evidence.Samples[0].ElapsedMilliseconds = $elapsed
        $evidence.Status = 'Failed'
        { Assert-TestDmvSnapshot $evidence $result.RelativePath } | Should -Throw '*capture status*'
    }

    It 'seals and assesses partial snapshots offline without changing baseline triage or crossing server scope' {
        $root = $parameters.OutputRoot
        Add-Content -LiteralPath (Join-Path $root 'inventory.csv') -Value 'SYN-02,instance-0002,OnPremises'
        $null = New-SsasHealthEvidenceManifest -PackageRoot $root -RunId $parameters.RunId -Confirm:$false
        $before = Invoke-SsasHealthBaseline -PackageRoot $root -RulesPath $script:snapshotRules
        $beforeTriage = (Get-Content -LiteralPath $before.Triage.OutputPath -Raw | ConvertFrom-Json).Decisions
        $stage = (New-TestDmvSnapshotStaging).OutputRoot
        Copy-Item -LiteralPath (Join-Path $root 'inventory.csv') -Destination $stage -Force
        $parameters.OutputRoot = $stage
        Mock Invoke-ASCmd -ModuleName SSAS.HealthCheck -ParameterFilter { $Query -match 'DISCOVER_MEMORYGRANT$' } {
            throw 'Unexpected provider failure RAW_PROVIDER_CANARY.'
        }
        $capture = Invoke-TestDmvSnapshot $parameters
        $manifest = New-SsasHealthEvidenceManifest -PackageRoot $stage -RunId $parameters.RunId -Confirm:$false
        $artifact = $manifest.Artifacts | Where-Object RelativePath -ceq $capture.RelativePath
        $artifact.Status | Should -BeExactly 'Partial'
        $artifact.TimestampSourceField | Should -BeExactly 'EndedAtUtc'
        $artifact.PrivacyValidationStatus | Should -BeExactly 'Passed'
        $sourceHash = (Get-FileHash -LiteralPath $capture.OutputPath).Hash

        $offline = Join-Path $script:snapshotTestRoot 'verified-direct-offline'
        Copy-Item -LiteralPath $stage -Destination $offline -Recurse
        $after = Invoke-SsasHealthBaseline -PackageRoot $offline -RulesPath $script:snapshotRules
        $after.Completeness | Should -BeExactly $before.Completeness
        $afterTriage = (Get-Content -LiteralPath $after.Triage.OutputPath -Raw | ConvertFrom-Json).Decisions
        $beforeTriage.Count | Should -Be 2
        ($afterTriage | Select-Object ServerId, Status, Score | ConvertTo-Json -Compress) |
            Should -BeExactly ($beforeTriage | Select-Object ServerId, Status, Score | ConvertTo-Json -Compress)

        $canonicalPath = $after.CanonicalEvidence.OutputPath
        $canonical = Get-Content -LiteralPath $canonicalPath -Raw | ConvertFrom-Json -AsHashtable
        $record = $canonical.Evidence | Where-Object Kind -ceq 'deepdive'
        $record.CollectionMode | Should -BeExactly 'Direct'
        $record.Payload.Snapshots.Count | Should -Be 1
        $snapshot = $record.Payload.Snapshots[0]
        $snapshot.EvidenceIds | Should -BeExactly $artifact.EvidenceId
        $snapshot.ServerId | Should -BeExactly 'SYN-01'
        $snapshot.InstanceId | Should -BeExactly 'instance-0001'
        $snapshot.ParentCaptureId | Should -BeExactly $parameters.ParentCaptureId
        $snapshot.Rowsets.DISCOVER_MEMORYGRANT.Status | Should -BeExactly 'Failed'
        (Get-FileHash -LiteralPath (Join-Path $offline $capture.RelativePath)).Hash | Should -BeExactly $sourceHash

        $entities = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\..\schemas\canonical\entities.schema.json') -Raw |
            ConvertFrom-Json -AsHashtable
        $schema = @{
            '$schema' = $entities['$schema']
            '$defs' = $entities['$defs']
            '$ref' = '#/$defs/SessionCommandLockSnapshot'
        } | ConvertTo-Json -Depth 30 -Compress
        Test-Json -Json (ConvertTo-Json -InputObject $snapshot -Depth 20) -Schema $schema | Should -BeTrue
        $snapshot.ServerId = 'SYN-02'
        $canonical | ConvertTo-Json -Depth 40 | Set-Content -LiteralPath $canonicalPath
        { Publish-SsasHealthHealthReport -PackageRoot $offline } | Should -Throw '*payload does not match its verified source*'
    }

    It 'rejects a schema-valid false sample count at sealing and on import with refreshed hashes' {
        $root = $parameters.OutputRoot
        $capture = Invoke-TestDmvSnapshot $parameters
        $null = New-SsasHealthEvidenceManifest -PackageRoot $root -RunId $parameters.RunId -Confirm:$false
        $evidence = Get-Content -LiteralPath $capture.OutputPath -Raw
        $forged = $evidence.Replace('"SampleCount":1,', '"SampleCount":2,')
        ($forged -cne $evidence) | Should -BeTrue
        Set-Content -LiteralPath $capture.OutputPath -Value $forged -NoNewline
        { New-SsasHealthEvidenceManifest -PackageRoot $root -RunId $parameters.RunId -Confirm:$false } |
            Should -Throw '*counts, timestamps or capture status*'

        $manifestPath = Join-Path $root 'manifest.json'
        $manifest = Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json -AsHashtable
        $artifact = $manifest.Artifacts | Where-Object RelativePath -ceq $capture.RelativePath
        $artifact.Sha256 = (Get-FileHash -LiteralPath $capture.OutputPath).Hash.ToLowerInvariant()
        $artifact.SizeBytes = (Get-Item -LiteralPath $capture.OutputPath).Length
        $manifest | ConvertTo-Json -Depth 15 | Set-Content -LiteralPath $manifestPath
        $packagePath = Join-Path $root 'package.json'
        $package = Get-Content -LiteralPath $packagePath -Raw | ConvertFrom-Json -AsHashtable
        $package.ManifestSha256 = (Get-FileHash -LiteralPath $manifestPath).Hash.ToLowerInvariant()
        $package | ConvertTo-Json -Depth 15 | Set-Content -LiteralPath $packagePath
        { Import-SsasHealthOfflineEvidence -PackageRoot $root } | Should -Throw '*counts, timestamps or capture status*'
    }

    It 'rejects a DMV snapshot above the raw byte cap before attempting JSON validation' {
        $capture = Invoke-TestDmvSnapshot $parameters
        $stream = [System.IO.File]::OpenWrite($capture.OutputPath)
        try { $stream.SetLength(8MB + 1) } finally { $stream.Dispose() }
        { New-SsasHealthEvidenceManifest -PackageRoot $parameters.OutputRoot -RunId $parameters.RunId -Confirm:$false } |
            Should -Throw '*oversized artifact*'
    }
}
