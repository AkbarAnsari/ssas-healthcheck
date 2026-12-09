BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '../../src/SSAS.HealthCheck/SSAS.HealthCheck.psd1') -Force
    $script:module = Get-Module SSAS.HealthCheck
    $script:repositoryRoot = (Resolve-Path (Join-Path $PSScriptRoot '../..')).Path
    $script:snapshotSchema = Join-Path $script:repositoryRoot 'schemas/raw/execution.schema.json'
    $script:eventSchema = Join-Path $script:repositoryRoot 'schemas/raw/execution-event.schema.json'
    $script:rulesPath = Join-Path $script:repositoryRoot 'config/rules/baseline.json'

    function Get-TrackedWorkflowPath {
        param([string] $OperationalRoot, [string] $WorkflowId)
        if ($WorkflowId) { return Join-Path $OperationalRoot $WorkflowId }
        @(Get-ChildItem -LiteralPath $OperationalRoot -Directory)[0].FullName
    }

    function Read-TrackedSnapshot {
        param([string] $WorkflowPath)
        Get-Content -LiteralPath (Join-Path $WorkflowPath 'execution.json') -Raw | ConvertFrom-Json
    }

    function Get-TrackedNode {
        param($Node)
        $Node
        foreach ($child in @($Node.Children)) { Get-TrackedNode -Node $child }
    }

    function Assert-TrackingFilesValid {
        param([string] $WorkflowPath)
        Test-Json -LiteralPath (Join-Path $WorkflowPath 'execution.json') -SchemaFile $script:snapshotSchema | Should -BeTrue
        $lines = @(Get-Content -LiteralPath (Join-Path $WorkflowPath 'execution-events.jsonl'))
        $lines.Count | Should -BeGreaterThan 0
        $sequence = 0
        foreach ($line in $lines) {
            Test-Json -Json $line -SchemaFile $script:eventSchema | Should -BeTrue
            $sequence++
            (ConvertFrom-Json $line).Sequence | Should -Be $sequence
        }
    }

    function Invoke-InModule {
        param([scriptblock] $ScriptBlock, [object[]] $ArgumentList = @())
        & $script:module $ScriptBlock @ArgumentList
    }

    function New-TrackedEstateInventory {
        param([string] $Path, [string[]] $ServerIds = @('SYN-ESTATE-01', 'SYN-ESTATE-02'))
        $rows = foreach ($serverId in $ServerIds) {
            [pscustomobject]@{
                ServerId = $serverId
                InstanceId = "$serverId\TABULAR"
                Platform = 'OnPremises'
                HostName = "synthetic-$($serverId.ToLowerInvariant())"
                SSASInstance = "synthetic-$($serverId.ToLowerInvariant())\TABULAR"
                SqlAgentServer = ''
            }
        }
        $rows | Export-Csv -LiteralPath $Path -Encoding utf8
    }

    function Write-TrackedHostConfig {
        param([string] $Path, [string] $RunId, [string] $ServerId, [string] $InstanceId)
        [ordered]@{
            SchemaVersion = '1.1.0'; RunId = $RunId; ServerId = $ServerId; InstanceId = $InstanceId
            CollectedAtUtc = '2026-01-15T12:00:00.0000000Z'
            OperatingSystem = @(); ComputerSystem = @(); Processors = @(); PageFiles = @(); RelevantServices = @()
            NetworkAdapters = @(); TimeZone = @(); RedactionState = 'Applied'; Status = 'Succeeded'; Components = @()
        } | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $Path -Encoding utf8
    }

    function Start-TestStep {
        param($Scope, [string] $Code, [string] $Name)
        & $script:module { param($ScopeHandle, $OperationCode, $StepName) Enter-SsasHealthExecutionOperation -TrackingScope $ScopeHandle -OperationCode $OperationCode -Name $StepName } $Scope $Code $Name
    }

    function Stop-TestStep {
        param($Step, [string] $Status, $ErrorRecord)
        & $script:module {
            param($Handle, $FinalStatus, $Failure)
            if ($Failure) { Complete-SsasHealthExecutionOperation -Operation $Handle -ErrorRecord $Failure }
            else { Complete-SsasHealthExecutionOperation -Operation $Handle -Status $FinalStatus }
        } $Step $Status $ErrorRecord
    }

    function Register-TrackedEstateMocks {
        # Collector mocks emulate the real collectors' tracking contract: one activity node under the supplied scope.
        Mock -CommandName Get-SsasHealthSSASDmvEvidence -ModuleName SSAS.HealthCheck {
            param($Server, $ServerId, $InstanceId, $RunId, $OutputRoot, $TrackingScope)
            $step = Start-TestStep -Scope $TrackingScope -Code 'Collect.SsasDmv' -Name 'SSAS DMV collection'
            if ($script:MidRunProbe -and $ServerId -eq 'SYN-ESTATE-01') {
                $script:MidRunSnapshot = Get-Content -LiteralPath (Join-Path $script:MidRunProbe 'execution.json') -Raw | ConvertFrom-Json
            }
            if ($ServerId -eq $script:FailServer) {
                try { throw [System.InvalidOperationException]::new('Synthetic DMV failure password=hunter2') }
                catch { Stop-TestStep -Step $step -ErrorRecord $_; throw }
            }
            $path = Join-Path $OutputRoot "runs/$RunId/$ServerId/ssas/dmv"
            $null = New-Item -ItemType Directory -Path $path -Force
            if ($script:CancelSource) { $script:CancelSource.Cancel() }
            Stop-TestStep -Step $step -Status Succeeded
            [pscustomobject]@{ Status = 'Succeeded' }
        }
        Mock -CommandName Get-SsasHealthSSASConfigEvidence -ModuleName SSAS.HealthCheck {
            param($TrackingScope)
            $step = Start-TestStep -Scope $TrackingScope -Code 'Collect.SsasConfig' -Name 'SSAS configuration and log summary'
            Stop-TestStep -Step $step -Status Succeeded
            [pscustomobject]@{ Status = 'Succeeded' }
        }
        Mock -CommandName Get-SsasHealthWindowsHostEvidence -ModuleName SSAS.HealthCheck {
            param($ComputerName, $ServerId, $InstanceId, $RunId, $OutputRoot)
            $path = Join-Path $OutputRoot "runs/$RunId/$ServerId/host"
            $null = New-Item -ItemType Directory -Path $path -Force
            Write-TrackedHostConfig -Path (Join-Path $path 'host-config.json') -RunId $RunId -ServerId $ServerId -InstanceId $InstanceId
            [pscustomobject]@{ Status = 'Succeeded' }
        }
        Mock -CommandName Get-SsasHealthWindowsPerfCounterEvidence -ModuleName SSAS.HealthCheck {
            param($ComputerName, $ServerId, $InstanceId, $RunId, $OutputRoot)
            $path = Join-Path $OutputRoot "runs/$RunId/$ServerId/perf"
            $null = New-Item -ItemType Directory -Path $path -Force
            [ordered]@{
                SchemaVersion = '1.1.0'; RunId = $RunId; ServerId = $ServerId; InstanceId = $InstanceId
                CollectionMode = 'Direct'; CapturedAtUtc = [DateTime]::UtcNow.ToString('o'); Status = 'Succeeded'
                Counters = @(); Samples = @()
            } | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $path 'performance-counters.json')
            [pscustomobject]@{ Status = 'Succeeded' }
        }
    }
}

Describe 'Execution lifecycle rules' {
    It 'allows only documented transitions and never leaves a terminal state' {
        Invoke-InModule {
            Test-SsasHealthExecutionTransition -From Pending -To Running | Should -BeTrue
            Test-SsasHealthExecutionTransition -From Running -To Succeeded | Should -BeTrue
            Test-SsasHealthExecutionTransition -From Running -To Skipped | Should -BeTrue
            Test-SsasHealthExecutionTransition -From Pending -To Succeeded | Should -BeFalse
            foreach ($terminal in @('Succeeded', 'Partial', 'Failed', 'Cancelled', 'Skipped', 'NotApplicable', 'Interrupted')) {
                foreach ($target in @('Pending', 'Running', 'Succeeded', 'Failed', 'Interrupted')) {
                    Test-SsasHealthExecutionTransition -From $terminal -To $target | Should -BeFalse
                }
            }
        }
    }

    It 'aggregates parent status deterministically: <Name>' -TestCases @(
        @{ Name = 'no children'; Mode = 'Independent'; Children = @(); Expected = $null }
        @{ Name = 'all succeeded'; Mode = 'Independent'; Children = @('Succeeded:M', 'Succeeded:O'); Expected = 'Succeeded' }
        @{ Name = 'mandatory failure never succeeds'; Mode = 'Independent'; Children = @('Succeeded:M', 'Failed:M'); Expected = 'Partial' }
        @{ Name = 'only mandatory child failed'; Mode = 'Independent'; Children = @('Failed:M'); Expected = 'Failed' }
        @{ Name = 'sequential mandatory failure fails the parent'; Mode = 'Sequential'; Children = @('Succeeded:M', 'Failed:M'); Expected = 'Failed' }
        @{ Name = 'optional failure follows collector semantics'; Mode = 'Sequential'; Children = @('Succeeded:M', 'Failed:O'); Expected = 'Partial' }
        @{ Name = 'partial result stays visible'; Mode = 'Independent'; Children = @('Succeeded:M', 'Partial:M'); Expected = 'Partial' }
        @{ Name = 'cancellation stays visible'; Mode = 'Independent'; Children = @('Succeeded:M', 'Failed:M', 'Cancelled:M'); Expected = 'Cancelled' }
        @{ Name = 'interruption stays visible'; Mode = 'Independent'; Children = @('Succeeded:M', 'Interrupted:M'); Expected = 'Interrupted' }
        @{ Name = 'unfinished child keeps parent running'; Mode = 'Independent'; Children = @('Succeeded:M', 'Running:M'); Expected = 'Running' }
        @{ Name = 'optional skip is neutral'; Mode = 'Independent'; Children = @('Succeeded:M', 'Skipped:O'); Expected = 'Succeeded' }
        @{ Name = 'mandatory skip without a benign reason'; Mode = 'Independent'; Children = @('Succeeded:M', 'Skipped:M'); Expected = 'Partial' }
        @{ Name = 'verified resume skip is benign'; Mode = 'Independent'; Children = @('Succeeded:M', 'Skipped:M:ResumedVerifiedSuccess'); Expected = 'Succeeded' }
        @{ Name = 'only not applicable children'; Mode = 'Independent'; Children = @('NotApplicable:O', 'NotApplicable:O'); Expected = 'NotApplicable' }
        @{ Name = 'only skipped and not applicable children'; Mode = 'Independent'; Children = @('Skipped:O', 'NotApplicable:O'); Expected = 'Skipped' }
    ) {
        Invoke-InModule -ArgumentList @(, @($Children, $Mode, $Expected)) -ScriptBlock {
            param($Arguments)
            $nodes = foreach ($text in @($Arguments[0])) {
                $parts = $text -split ':'
                @{ Status = $parts[0]; Mandatory = ($parts[1] -eq 'M'); StatusReasonCode = $(if ($parts.Count -gt 2) { $parts[2] } else { $null }) }
            }
            $actual = Resolve-SsasHealthExecutionAggregateStatus -Children @($nodes) -Mode $Arguments[1]
            $actual | Should -Be $Arguments[2]
        }
    }

    It 'derives progress only from a known total and treats 100 percent as finished, not successful' {
        Invoke-InModule {
            $unknown = ConvertTo-SsasHealthExecutionProgress -Completed 7 -Total $null -Unit Rowsets
            $unknown.Percent | Should -BeNullOrEmpty
            $unknown.Total | Should -BeNullOrEmpty
            (ConvertTo-SsasHealthExecutionProgress -Completed 1 -Total 4 -Unit Rowsets).Percent | Should -Be 25
            (ConvertTo-SsasHealthExecutionProgress -Completed 4 -Total 4 -Unit Rowsets).Percent | Should -Be 100
            { ConvertTo-SsasHealthExecutionProgress -Completed 5 -Total 4 -Unit Rowsets } | Should -Throw '*completed <= total*'
        }
    }

    It 'normalizes execution timestamps and keeps unsafe labels and endpoint identities out of tracking' {
        Invoke-InModule {
            $clock = Get-SsasHealthExecutionClock
            $clock.UtcNow.Offset | Should -Be ([TimeSpan]::Zero)
            $clock.MonotonicMilliseconds | Should -BeGreaterThan 0
            ConvertTo-SsasHealthExecutionTimestamp -Value $null | Should -BeNullOrEmpty
            ConvertTo-SsasHealthExecutionTimestamp -Value ([DateTimeOffset]::Parse('2026-01-15T07:30:00+05:30')) |
                Should -Be '2026-01-15T02:00:00.0000000Z'
            { ConvertTo-SsasHealthExecutionTimestamp -Value 'not-a-timestamp' } | Should -Throw '*invalid timestamp*'

            Get-SsasHealthExecutionSafeLabel -Text 'rowset;Password=hunter2' -Fallback 'Unknown rowset' |
                Should -Be 'Unknown rowset'
            { Assert-SsasHealthExecutionLabel -Value 'Assess.Bad/Code' -Kind Code } |
                Should -Throw '*safe reviewed identifier*'
            { Assert-SsasHealthExecutionLabel -Value 'bad reason' -Kind Reason } |
                Should -Throw '*safe reviewed identifier*'

            $target = ConvertTo-SsasHealthExecutionTarget -HostName 'synthetic-host' `
                -SsasInstance 'synthetic-host\TABULAR' -SqlInstance 'Server=secret'
            $target.HostName | Should -Be 'synthetic-host'
            $target.SsasInstance | Should -Be 'synthetic-host\TABULAR'
            $target.SqlInstance | Should -BeNullOrEmpty
            ConvertTo-SsasHealthExecutionTarget -HostName 'Server=secret' -SsasInstance $null -SqlInstance $null |
                Should -BeNullOrEmpty
        }
    }

    It 'maps operational, timeout and cancellation failures to fixed safe outcomes' {
        Invoke-InModule {
            $cases = @(
                @{
                    Exception = [System.TimeoutException]::new('Synthetic timeout secret=hunter2')
                    Status = 'Failed'
                    Reason = 'OperationTimedOut'
                }
                @{
                    Exception = [System.IO.IOException]::new('Synthetic disk secret=hunter2')
                    Status = 'Failed'
                    Reason = 'IoFailure'
                }
                @{
                    Exception = [System.InvalidOperationException]::new('logman.exe is unavailable')
                    Status = 'Failed'
                    Reason = 'ToolUnavailable'
                }
                @{
                    Exception = [System.AggregateException]::new(
                        'Synthetic multiple failures',
                        [System.Exception[]]@([System.IO.IOException]::new('primary'), [System.TimeoutException]::new('secondary'))
                    )
                    Status = 'Failed'
                    Reason = 'MultipleFailures'
                }
                @{
                    Exception = [System.OperationCanceledException]::new('Synthetic cancellation secret=hunter2')
                    Status = 'Cancelled'
                    Reason = $null
                }
            )
            foreach ($case in $cases) {
                try {
                    throw $case.Exception
                }
                catch {
                    $failure = Get-SsasHealthExecutionFailure -ErrorRecord $_
                }
                $failure.Status | Should -Be $case.Status
                if ($case.Reason) {
                    $failure.Failure.ReasonCode | Should -Be $case.Reason
                    $failure.Failure.Explanation | Should -Not -Match 'hunter2|Synthetic'
                }
                else {
                    $failure.Failure | Should -BeNullOrEmpty
                    $failure.StatusReasonCode | Should -Be 'CancellationRequested'
                }
            }
        }
    }
}

Describe 'Execution tracking of an offline assessment' {
    BeforeAll {
        $script:offlinePackage = Join-Path $TestDrive 'OfflinePackage'
        $script:offlineOps = Join-Path $TestDrive 'OfflineOps'
        & (Join-Path $script:repositoryRoot 'tools/New-SyntheticEvidence.ps1') -OutputRoot $script:offlinePackage
        $script:manifestHashBefore = (Get-FileHash -LiteralPath (Join-Path $script:offlinePackage 'manifest.json')).Hash
        $script:offlineResult = Invoke-SsasHealthBaseline -PackageRoot $script:offlinePackage -RulesPath $script:rulesPath -OperationalOutputRoot $script:offlineOps
        $script:offlineWorkflow = Get-TrackedWorkflowPath -OperationalRoot $script:offlineOps
    }

    It 'records a schema-valid hierarchy in execution order without changing the result' {
        $script:offlineResult.Status | Should -Be 'Succeeded'
        Assert-TrackingFilesValid -WorkflowPath $script:offlineWorkflow
        $document = Read-TrackedSnapshot -WorkflowPath $script:offlineWorkflow
        $document.WorkflowType | Should -Be 'Offline'
        $document.Status | Should -Be 'Succeeded'
        $document.Attempts.Count | Should -Be 1
        $root = $document.Attempts[0].Root
        $root.NodeType | Should -Be 'Workflow'
        @($root.Children).Count | Should -Be 1
        $action = $root.Children[0]
        $action.NodeType | Should -Be 'Action'
        $action.OperationCode | Should -Be 'Assess.Package'
        @($action.Children | ForEach-Object OperationCode) | Should -Be @(
            'Assess.VerifyPackage', 'Assess.Completeness', 'Assess.Normalize', 'Assess.RulesAndTriage', 'Assess.Reports', 'Assess.ValidateOutputs')
        @($action.Children | Where-Object NodeType -ne 'Activity').Count | Should -Be 0
        $rules = $action.Children | Where-Object OperationCode -eq 'Assess.RulesAndTriage'
        @($rules.Children | ForEach-Object OperationCode) | Should -Be @('Assess.Rules', 'Assess.Triage', 'Assess.Advisories')
        @($rules.Children | Where-Object NodeType -ne 'Subactivity').Count | Should -Be 0
        $ordinals = @(Get-TrackedNode -Node $root | ForEach-Object Ordinal)
        @($ordinals | Sort-Object) | Should -Be @(1..$ordinals.Count)
        foreach ($node in @(Get-TrackedNode -Node $root)) {
            $node.DurationMs | Should -Not -BeNullOrEmpty
            $node.StartedAtUtc | Should -Not -BeNullOrEmpty
            $node.EndedAtUtc | Should -Not -BeNullOrEmpty
        }
    }

    It 'keeps package-wide work unattributed and execution status distinct from completeness and triage' {
        $document = Read-TrackedSnapshot -WorkflowPath $script:offlineWorkflow
        $root = $document.Attempts[0].Root
        @(Get-TrackedNode -Node $root | Where-Object { $null -ne $_.ServerId -or $null -ne $_.Target }).Count | Should -Be 0
        $root.Status | Should -Be 'Succeeded'
        $root.EvidenceCompleteness | Should -Be 'Complete'
        $root.HealthTriage.Healthy | Should -BeGreaterThan -1
        ($root.HealthTriage.Healthy + $root.HealthTriage.Review + $root.HealthTriage.DeepDive + $root.HealthTriage.Incomplete) | Should -BeGreaterThan 0
        $completenessNode = Get-TrackedNode -Node $root | Where-Object OperationCode -eq 'Assess.Completeness' | Select-Object -First 1
        $completenessNode.Status | Should -Be 'Succeeded'
        $completenessNode.EvidenceCompleteness | Should -Be 'Complete'
    }

    It 'leaves the evidence package untouched and writes no identity-bearing tracking inside it' {
        (Get-FileHash -LiteralPath (Join-Path $script:offlinePackage 'manifest.json')).Hash | Should -Be $script:manifestHashBefore
        @(Get-ChildItem -LiteralPath $script:offlinePackage -Recurse -File | Where-Object Name -Match '^execution').Count | Should -Be 0
        (Import-SsasHealthOfflineEvidence -PackageRoot $script:offlinePackage).ExecutedContent | Should -BeFalse
    }

    It 'rejects an operational root inside the evidence package before writing anything' {
        $inside = Join-Path $script:offlinePackage 'operational'
        {
            Invoke-SsasHealthBaseline -PackageRoot $script:offlinePackage -RulesPath $script:rulesPath -OperationalOutputRoot $inside
        } | Should -Throw '*outside the evidence package*'
        Test-Path -LiteralPath $inside | Should -BeFalse
    }

    It 'appends a Retry attempt and retains the earlier attempt when the workflow is run again' {
        $null = Invoke-SsasHealthBaseline -PackageRoot $script:offlinePackage -RulesPath $script:rulesPath -OperationalOutputRoot $script:offlineOps
        $document = Read-TrackedSnapshot -WorkflowPath $script:offlineWorkflow
        $document.Attempts.Count | Should -Be 2
        @($document.Attempts | ForEach-Object Reason) | Should -Be @('Initial', 'Retry')
        $document.Attempts[1].PreviousAttemptId | Should -Be $document.Attempts[0].AttemptId
        $document.Attempts[0].Detail | Should -Be 'Compacted'
        $document.Attempts[0].Root.Status | Should -Be 'Succeeded'
        $document.CurrentAttemptId | Should -Be $document.Attempts[1].AttemptId
        Assert-TrackingFilesValid -WorkflowPath $script:offlineWorkflow
    }
}

Describe 'Execution tracking of estate collection' {
    BeforeEach {
        $script:FailServer = $null
        $script:MidRunProbe = $null
        $script:MidRunSnapshot = $null
        $script:CancelSource = $null
        Register-TrackedEstateMocks
    }

    It 'runs the installed estate workflow with the same canonical output as the existing runner' {
        $inventory = Join-Path $TestDrive 'workflow-estate.csv'
        New-TrackedEstateInventory -Path $inventory
        $legacyPackage = Join-Path $TestDrive 'LegacyWorkflowEstate'
        $workflowPackage = Join-Path $TestDrive 'TrackedWorkflowEstate'
        $ops = Join-Path $TestDrive 'TrackedWorkflowEstateOps'
        $legacy = Invoke-SsasHealthEstateBaseline -InventoryPath $inventory -RunId 'workflow-estate-001' `
            -PackageRoot $legacyPackage -RulesPath $script:rulesPath -Confirm:$false
        $tracked = Invoke-SsasHealthWorkflow -WorkflowName BaselineAssessment -InventoryPath $inventory -RunId 'workflow-estate-001' `
            -PackageRoot $workflowPackage -RulesPath $script:rulesPath -OperationalOutputRoot $ops -Confirm:$false
        $tracked.Result.Status | Should -BeExactly $legacy.Status
        $tracked.Result.Assessment.CanonicalEvidence.EvidenceCount | Should -Be $legacy.Assessment.CanonicalEvidence.EvidenceCount
        $trackedHash = (Get-FileHash -LiteralPath $tracked.Result.Assessment.CanonicalEvidence.OutputPath -ErrorAction Stop).Hash
        $sameEvidence = Invoke-SsasHealthBaseline -PackageRoot $workflowPackage -RulesPath $script:rulesPath
        (Get-FileHash -LiteralPath $sameEvidence.CanonicalEvidence.OutputPath -ErrorAction Stop).Hash | Should -BeExactly $trackedHash
        $job = Get-SsasHealthJob -OperationalOutputRoot $ops -JobId $tracked.JobId
        $job.State | Should -BeIn @('Completed', 'CompletedWithWarnings')
        $executionAttempt = @($job.Workflows[0].Attempts | Where-Object Root)[-1]
        $allNodes = & {
            function Get-TestNode($node) {
                $node
                foreach ($child in @($node.Children)) { Get-TestNode $child }
            }
            Get-TestNode $executionAttempt.Root
        }
        @($allNodes | Where-Object NodeType -eq ServerScope).Count | Should -Be 2
    }

    It 'tracks servers, actions and package-wide steps with identities kept out of the package' {
        $script:FailServer = 'SYN-ESTATE-02'
        $package = Join-Path $TestDrive 'EstatePackage'
        $ops = Join-Path $TestDrive 'EstateOps'
        $inventory = Join-Path $TestDrive 'estate-tracking.csv'
        New-TrackedEstateInventory -Path $inventory
        $script:MidRunProbe = Join-Path $ops 'estate-estate-track-001'

        $result = Invoke-SsasHealthEstateBaseline -InventoryPath $inventory -RunId 'estate-track-001' -PackageRoot $package `
            -RulesPath $script:rulesPath -OperationalOutputRoot $ops -Confirm:$false

        $result.Status | Should -Be 'Partial'
        $workflow = Get-TrackedWorkflowPath -OperationalRoot $ops -WorkflowId 'estate-estate-track-001'
        Assert-TrackingFilesValid -WorkflowPath $workflow
        $document = Read-TrackedSnapshot -WorkflowPath $workflow
        $root = $document.Attempts[0].Root
        $root.OperationCode | Should -Be 'Workflow.Estate'
        $root.Status | Should -Be 'Partial'
        @($root.Children | ForEach-Object OperationCode) | Should -Be @('Server.Scope', 'Server.Scope', 'Package.Seal', 'Assess.Package')

        $first = $root.Children[0]
        $second = $root.Children[1]
        $first.ServerId | Should -Be 'SYN-ESTATE-01'
        $first.Target.HostName | Should -Be 'synthetic-syn-estate-01'
        $first.Target.SsasInstance | Should -Be 'synthetic-syn-estate-01\TABULAR'
        $first.InstanceId | Should -Be 'instance-0001'
        $first.Status | Should -Be 'Succeeded'
        @($first.Children | ForEach-Object OperationCode) | Should -Be @('Collect.Evidence', 'Verify.Artifacts')
        $second.Status | Should -Be 'Partial'
        $collect = $second.Children[0]
        $collect.Status | Should -Be 'Partial'
        $dmv = $collect.Children | Where-Object OperationCode -eq 'Collect.SsasDmv'
        $dmv.Status | Should -Be 'Failed'
        $dmv.Failure.Category | Should -Be 'Operation'
        $dmv.Failure.ReasonCode | Should -Be 'OperationFailed'
        $dmv.Failure.Explanation | Should -Not -Match 'hunter2|password'
        $second.Children[1].Children[0].OperationCode | Should -Be 'Verify.ArtifactHashes'

        foreach ($packageWide in @($root.Children[2], $root.Children[3])) {
            $packageWide.ServerId | Should -BeNullOrEmpty
            $packageWide.Target | Should -BeNullOrEmpty
        }
        $assess = $root.Children[3]
        $assess.Status | Should -Be 'Succeeded'
        $assess.EvidenceCompleteness | Should -Be 'Incomplete'
        $document.ExecutionHost | Should -Be ([System.Environment]::MachineName)
        $document.ExecutionHost | Should -Not -Be $first.Target.HostName

        # The snapshot is updated while the workflow runs, not only at the end.
        $script:MidRunSnapshot.Status | Should -Be 'Running'
        $midServer = $script:MidRunSnapshot.Attempts[0].Root.Children[0]
        $midServer.Status | Should -Be 'Running'
        $script:MidRunSnapshot.Attempts[0].Root.Children[1].Status | Should -Be 'Pending'
        $script:MidRunSnapshot.Attempts[0].Root.Children[1].StartedAtUtc | Should -BeNullOrEmpty

        @(Get-ChildItem -LiteralPath $package -Recurse -File | Where-Object Name -Match '^execution').Count | Should -Be 0
        $manifest = Get-Content -LiteralPath (Join-Path $package 'manifest.json') -Raw | ConvertFrom-Json
        @($manifest.Artifacts | Where-Object RelativePath -Match 'execution').Count | Should -Be 0
        $packageText = (Get-ChildItem -LiteralPath $package -Recurse -File | ForEach-Object { Get-Content -LiteralPath $_.FullName -Raw }) -join "`n"
        $packageText | Should -Not -Match 'synthetic-syn-estate'
    }

    It 'resumes as a new attempt, links retried servers and retains the earlier attempt' {
        $script:FailServer = 'SYN-ESTATE-02'
        $package = Join-Path $TestDrive 'EstateResumePackage'
        $ops = Join-Path $TestDrive 'EstateResumeOps'
        $inventory = Join-Path $TestDrive 'estate-resume-tracking.csv'
        New-TrackedEstateInventory -Path $inventory
        $null = Invoke-SsasHealthEstateBaseline -InventoryPath $inventory -RunId 'estate-resume-001' -PackageRoot $package `
            -RulesPath $script:rulesPath -OperationalOutputRoot $ops -Confirm:$false
        $script:FailServer = $null

        $resumed = Invoke-SsasHealthEstateBaseline -InventoryPath $inventory -RunId 'estate-resume-001' -PackageRoot $package `
            -RulesPath $script:rulesPath -OperationalOutputRoot $ops -Resume -Confirm:$false

        $resumed.SkippedServerCount | Should -Be 1
        $workflow = Get-TrackedWorkflowPath -OperationalRoot $ops -WorkflowId 'estate-estate-resume-001'
        Assert-TrackingFilesValid -WorkflowPath $workflow
        $document = Read-TrackedSnapshot -WorkflowPath $workflow
        @($document.Attempts | ForEach-Object Reason) | Should -Be @('Initial', 'Resume')
        $document.Attempts[0].Detail | Should -Be 'Compacted'
        $first = $document.Attempts[0].Root.Children[0]
        $second = $document.Attempts[0].Root.Children[1]
        $second.Status | Should -Be 'Partial'
        @(Get-TrackedNode -Node $document.Attempts[0].Root | Where-Object NodeType -in 'Activity', 'Subactivity').Count | Should -Be 0

        $resumedRoot = $document.Attempts[1].Root
        $skipped = $resumedRoot.Children[0]
        $skipped.Status | Should -Be 'Skipped'
        $skipped.StatusReasonCode | Should -Be 'ResumedVerifiedSuccess'
        $skipped.Association.Kind | Should -Be 'Resume'
        $skipped.Association.PreviousAttemptId | Should -Be $document.Attempts[0].AttemptId
        $skipped.Association.PreviousNodeId | Should -Be $first.NodeId
        $retried = $resumedRoot.Children[1]
        $retried.Status | Should -Be 'Succeeded'
        $retried.Association.PreviousNodeId | Should -Be $second.NodeId
        # Every server now succeeded: execution succeeded even though the evidence is still Incomplete.
        $resumedRoot.Status | Should -Be 'Succeeded'
        $resumedRoot.Children[3].EvidenceCompleteness | Should -Be 'Incomplete'
    }

    It 'records cancellation, cancels unrun servers and keeps completed work visible' {
        $package = Join-Path $TestDrive 'EstateCancelPackage'
        $ops = Join-Path $TestDrive 'EstateCancelOps'
        $inventory = Join-Path $TestDrive 'estate-cancel-tracking.csv'
        New-TrackedEstateInventory -Path $inventory -ServerIds @('SYN-ESTATE-01', 'SYN-ESTATE-02', 'SYN-ESTATE-03')
        $script:CancelSource = [System.Threading.CancellationTokenSource]::new()

        $caught = $null
        try {
            Invoke-SsasHealthEstateBaseline -InventoryPath $inventory -RunId 'estate-cancel-001' -PackageRoot $package `
                -RulesPath $script:rulesPath -OperationalOutputRoot $ops -CancellationToken $script:CancelSource.Token -Confirm:$false
        }
        catch {
            $caught = $_
        }
        $caught | Should -Not -BeNullOrEmpty
        $caught.Exception.GetBaseException() | Should -BeOfType ([System.OperationCanceledException])

        $workflow = Get-TrackedWorkflowPath -OperationalRoot $ops -WorkflowId 'estate-estate-cancel-001'
        Assert-TrackingFilesValid -WorkflowPath $workflow
        $document = Read-TrackedSnapshot -WorkflowPath $workflow
        $document.Status | Should -Be 'Cancelled'
        $root = $document.Attempts[0].Root
        @($root.Children | ForEach-Object Status) | Should -Be @('Succeeded', 'Cancelled', 'Cancelled')
        $root.Children[1].StatusReasonCode | Should -Be 'CancellationRequested'
        $root.Children[1].StartedAtUtc | Should -BeNullOrEmpty
        $root.Children[1].DurationMs | Should -BeNullOrEmpty
        $root.Status | Should -Be 'Cancelled'
    }

    It 'tracks a direct baseline as one workflow and keeps an unapproved optional capture neutral' {
        $package = Join-Path $TestDrive 'DirectTrackPackage'
        $ops = Join-Path $TestDrive 'DirectTrackOps'
        Mock -CommandName Get-SsasHealthSSASConfigEvidence -ModuleName SSAS.HealthCheck {
            param($TrackingScope)
            $step = Start-TestStep -Scope $TrackingScope -Code 'Collect.SsasConfig' -Name 'SSAS configuration and log summary'
            Stop-TestStep -Step $step -Status Succeeded
            [pscustomobject]@{ Status = 'Succeeded' }
        }
        $result = Invoke-SsasHealthDirectBaseline -Server 'synthetic-ssas' -ComputerName 'synthetic-host' -ServerId 'SYN-DIRECT-TRK' `
            -InstanceId 'SYN-DIRECT-TRK\TABULAR' -Platform AzureVM -RunId 'direct-track-001' -PackageRoot $package `
            -RulesPath $script:rulesPath -OperationalOutputRoot $ops -Confirm:$false

        $result.Status | Should -Be 'Partial' -Because 'the Azure evidence is missing, so the evidence is incomplete'
        $workflow = Get-TrackedWorkflowPath -OperationalRoot $ops -WorkflowId 'direct-direct-track-001'
        Assert-TrackingFilesValid -WorkflowPath $workflow
        $document = Read-TrackedSnapshot -WorkflowPath $workflow
        $document.WorkflowType | Should -Be 'Direct'
        @($document.Attempts).Count | Should -Be 1
        $root = $document.Attempts[0].Root
        @($root.Children | ForEach-Object OperationCode) | Should -Be @('Server.Scope', 'Package.Seal', 'Assess.Package')
        $server = $root.Children[0]
        $server.ServerId | Should -Be 'SYN-DIRECT-TRK'
        $server.Target.HostName | Should -Be 'synthetic-host'
        $server.Target.SsasInstance | Should -Be 'synthetic-ssas'
        $azure = $server.Children[0].Children | Where-Object OperationCode -eq 'Collect.AzureEvidence'
        $azure.Status | Should -Be 'Skipped'
        $azure.StatusReasonCode | Should -Be 'NotApproved'
        $server.Status | Should -Be 'Succeeded'
        $root.Status | Should -Be 'Succeeded' -Because 'execution succeeded; completeness is reported separately'
        $root.Children[2].EvidenceCompleteness | Should -Be 'Incomplete'
        $root.Children[1].ServerId | Should -BeNullOrEmpty
        @(Get-ChildItem -LiteralPath $package -Recurse -File | Where-Object Name -Match '^execution').Count | Should -Be 0
    }

    It 'does not create tracking files or call collectors under WhatIf' {
        $package = Join-Path $TestDrive 'EstateWhatIfPackage'
        $ops = Join-Path $TestDrive 'EstateWhatIfOps'
        $inventory = Join-Path $TestDrive 'estate-whatif-tracking.csv'
        New-TrackedEstateInventory -Path $inventory
        $result = Invoke-SsasHealthEstateBaseline -InventoryPath $inventory -RunId 'estate-whatif-001' -PackageRoot $package `
            -RulesPath $script:rulesPath -OperationalOutputRoot $ops -WhatIf
        $result.Status | Should -Be 'NotStarted'
        Test-Path -LiteralPath $ops | Should -BeFalse
        Test-Path -LiteralPath $package | Should -BeFalse
        Should -Invoke -CommandName Get-SsasHealthSSASDmvEvidence -ModuleName SSAS.HealthCheck -Times 0
    }
}

Describe 'Execution tracking of collectors' {
    BeforeAll {
        function global:Invoke-ASCmd {
            [CmdletBinding()]
            param(
                [string] $Server, [string] $Query, [int] $QueryTimeout, [string] $Database,
                [System.Management.Automation.PSCredential] $Credential
            )
        }
    }

    AfterAll {
        Remove-Item Function:\global:Invoke-ASCmd -ErrorAction SilentlyContinue
    }

    It 'aggregates a failed rowset into a Partial collector while keeping the hierarchy' {
        Mock -CommandName Invoke-ASCmd -ModuleName SSAS.HealthCheck {
            param($Server, $Query)
            if ($Query -like '*DISCOVER_SCHEMA_ROWSETS*') {
                return '<root><row><SchemaName>DBSCHEMA_CATALOGS</SchemaName></row><row><SchemaName>DISCOVER_PROPERTIES</SchemaName></row></root>'
            }
            if ($Query -eq 'SELECT CATALOG_NAME FROM $SYSTEM.DBSCHEMA_CATALOGS') {
                return '<root><row><CATALOG_NAME>SyntheticModel</CATALOG_NAME></row></root>'
            }
            throw [System.InvalidOperationException]::new('Synthetic query failure with Password=hunter2')
        }
        $ops = Join-Path $TestDrive 'DmvOps'
        $result = Get-SsasHealthSSASDmvEvidence -Server 'synthetic-server\TABULAR' -ServerId 'SYN-TRK-01' -InstanceId 'SYN-TRK-01\TABULAR' `
            -RunId 'trk-dmv-001' -OutputRoot (Join-Path $TestDrive 'DmvPackage') -OperationalOutputRoot $ops -Confirm:$false -ErrorAction SilentlyContinue

        $result.Status | Should -Be 'Partial'
        $workflow = Get-TrackedWorkflowPath -OperationalRoot $ops
        Assert-TrackingFilesValid -WorkflowPath $workflow
        $root = (Read-TrackedSnapshot -WorkflowPath $workflow).Attempts[0].Root
        @(Get-TrackedNode -Node $root | ForEach-Object NodeType | Select-Object -First 4) | Should -Be @('Workflow', 'ServerScope', 'Action', 'Activity')
        $server = $root.Children[0]
        $server.ServerId | Should -Be 'SYN-TRK-01'
        $server.Target.SsasInstance | Should -Be 'synthetic-server\TABULAR'
        $activity = $server.Children[0].Children[0]
        $activity.OperationCode | Should -Be 'Collect.SsasDmv'
        $activity.Status | Should -Be 'Partial'
        $activity.Progress.Unit | Should -Be 'Rowsets'
        $activity.Progress.Percent | Should -Be 100
        $activity.Children[0].OperationCode | Should -Be 'Collect.SsasDmv.DiscoverRowsets'
        $activity.Children[0].Status | Should -Be 'Succeeded'
        $failed = $activity.Children | Where-Object { $_.ActivityName -eq 'Collect rowset DISCOVER_PROPERTIES' }
        $failed.Status | Should -Be 'Failed'
        $failed.Failure.ReasonCode | Should -Be 'OperationFailed'
        ($activity.Children | Where-Object { $_.ActivityName -eq 'Collect rowset TMSCHEMA_TABLES' }).Status | Should -Be 'NotApplicable'
        $root.Status | Should -Be 'Partial'
        $text = Get-Content -LiteralPath (Join-Path $workflow 'execution.json') -Raw
        $text += Get-Content -LiteralPath (Join-Path $workflow 'execution-events.jsonl') -Raw
        $text | Should -Not -Match 'hunter2|Password|SyntheticModel|SELECT '
    }

    It 'does not connect or write tracking files under WhatIf' {
        Mock -CommandName Invoke-ASCmd -ModuleName SSAS.HealthCheck { throw 'No live call is allowed under WhatIf.' }
        $ops = Join-Path $TestDrive 'WhatIfOps'
        $result = Get-SsasHealthSSASDmvEvidence -Server 'synthetic-server' -ServerId 'SYN-TRK-02' -InstanceId 'SYN-TRK-02\TABULAR' `
            -RunId 'trk-dmv-002' -OutputRoot (Join-Path $TestDrive 'WhatIfDmvPackage') -OperationalOutputRoot $ops -WhatIf
        $result.Status | Should -Be 'NotCollected'
        Test-Path -LiteralPath $ops | Should -BeFalse
        Should -Invoke -CommandName Invoke-ASCmd -ModuleName SSAS.HealthCheck -Times 0
        & (Join-Path $script:repositoryRoot 'tools/New-SyntheticEvidence.ps1') -OutputRoot (Join-Path $TestDrive 'WhatIfManifestPackage')
        $manifestPath = Join-Path $TestDrive 'WhatIfManifestPackage/manifest.json'
        $manifestHash = (Get-FileHash -LiteralPath $manifestPath).Hash
        $null = New-SsasHealthEvidenceManifest -PackageRoot (Join-Path $TestDrive 'WhatIfManifestPackage') -RunId 'synthetic-pilot-001' -OperationalOutputRoot $ops -WhatIf
        Test-Path -LiteralPath $ops | Should -BeFalse
        (Get-FileHash -LiteralPath $manifestPath).Hash | Should -Be $manifestHash
    }

    Context 'owned XEvents instrumentation' {
        BeforeEach {
            Mock -CommandName Wait-SsasHealthXEventCaptureDuration -ModuleName SSAS.HealthCheck {
                if ($script:CancelCapture) { throw [System.OperationCanceledException]::new('Synthetic cancellation.') }
            }
            $script:DeleteFails = $false
            Mock -CommandName Invoke-ASCmd -ModuleName SSAS.HealthCheck {
                param($Query)
                if ($Query -match '<Delete>' -and $script:DeleteFails) { throw [System.InvalidOperationException]::new('Synthetic cleanup failure.') }
            }
            $script:XePackage = Join-Path $TestDrive "XEventPackage-$([guid]::NewGuid().ToString('N').Substring(0, 6))"
            $null = New-Item -ItemType Directory -Path $script:XePackage
            [ordered]@{
                PackageSchemaVersion = '1.0.0'; PackageVersion = '0.1.0'; RunId = 'trk-xe-001'
                CollectionMode = 'Direct'; CreatedAtUtc = [DateTime]::UtcNow.ToString('o')
            } | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $script:XePackage 'package.json')
            [pscustomobject]@{ ServerId = 'SYN-XE-01'; InstanceId = 'instance-0001'; Platform = 'OnPremises' } |
                Export-Csv -LiteralPath (Join-Path $script:XePackage 'inventory.csv')
        }

        It 'records Cancelled when the owned trace is cleaned up after cancellation' {
            $script:CancelCapture = $true
            $ops = Join-Path $TestDrive 'XeCancelOps'
            {
                Get-SsasHealthSSASXEventEvidence -Server 'synthetic-ssas' -ServerId 'SYN-XE-01' -InstanceId 'SYN-XE-01\TABULAR' `
                    -RunId 'trk-xe-001' -OutputRoot $script:XePackage -ApproveXEventCapture -DurationSeconds 1 -OperationalOutputRoot $ops -Confirm:$false
            } | Should -Throw -ExceptionType ([System.OperationCanceledException])

            $workflow = Get-TrackedWorkflowPath -OperationalRoot $ops
            Assert-TrackingFilesValid -WorkflowPath $workflow
            $root = (Read-TrackedSnapshot -WorkflowPath $workflow).Attempts[0].Root
            $activity = $root.Children[0].Children[0].Children[0]
            $activity.OperationCode | Should -Be 'Collect.SsasXEvents'
            $activity.Status | Should -Be 'Cancelled'
            @($activity.Children | ForEach-Object Status) | Should -Be @('Succeeded', 'Cancelled', 'Succeeded')
            $activity.Children[1].StatusReasonCode | Should -Be 'CancellationRequested'
            $activity.Children[2].OperationCode | Should -Be 'Collect.SsasXEvents.DeleteTrace'
            $activity.Children[1].Progress.Total | Should -Be 1
            $root.Status | Should -Be 'Cancelled'
        }

        It 'keeps a cleanup failure visible and Failed even when the capture was cancelled' {
            $script:CancelCapture = $true
            $script:DeleteFails = $true
            $ops = Join-Path $TestDrive 'XeCleanupOps'
            {
                Get-SsasHealthSSASXEventEvidence -Server 'synthetic-ssas' -ServerId 'SYN-XE-01' -InstanceId 'SYN-XE-01\TABULAR' `
                    -RunId 'trk-xe-001' -OutputRoot $script:XePackage -ApproveXEventCapture -DurationSeconds 1 -OperationalOutputRoot $ops -Confirm:$false
            } | Should -Throw '*owned trace cleanup failed*'

            $workflow = Get-TrackedWorkflowPath -OperationalRoot $ops
            Assert-TrackingFilesValid -WorkflowPath $workflow
            $root = (Read-TrackedSnapshot -WorkflowPath $workflow).Attempts[0].Root
            $activity = $root.Children[0].Children[0].Children[0]
            $activity.Status | Should -Be 'Failed'
            @($activity.Children | ForEach-Object Status) | Should -Be @('Succeeded', 'Cancelled', 'Failed')
            $activity.Children[2].Failure.Category | Should -Be 'Operation'
            $root.Status | Should -Be 'Failed'
        }
    }
}

Describe 'Execution journal recovery and ownership' {
    BeforeEach {
        $script:ops = Join-Path $TestDrive "Ops-$([guid]::NewGuid().ToString('N').Substring(0, 8))"
    }

    It 'preserves an existing torn-record sidecar and uses a unique recovery sidecar' {
        $workflowId = 'sidecar-collision-001'
        Invoke-InModule -ArgumentList @($script:ops, $workflowId) -ScriptBlock {
            param($Root, $Id)
            $operation = Enter-SsasHealthExecutionOperation -OperationalOutputRoot $Root -WorkflowId $Id `
                -OperationCode 'Assess.Sidecar' -Name 'Sidecar operation'
            Complete-SsasHealthExecutionOperation -Operation $operation -Status Succeeded
        }

        $workflow = Join-Path $script:ops $workflowId
        $journal = Join-Path $workflow 'execution-events.jsonl'
        $lastRecord = Get-Content -LiteralPath $journal | Select-Object -Last 1 | ConvertFrom-Json
        $collisionName = "execution-events.discarded-$([long]$lastRecord.Sequence + 1).bin"
        $collisionPath = Join-Path $workflow $collisionName
        [System.IO.File]::WriteAllText($collisionPath, 'preserve this existing sidecar')
        $tail = '{"SchemaVersion":"1.0.0","Sequence":999,"TimestampUtc":"'
        [System.IO.File]::AppendAllText($journal, $tail)

        Invoke-InModule -ArgumentList @($script:ops, $workflowId) -ScriptBlock {
            param($Root, $Id)
            $operation = Enter-SsasHealthExecutionOperation -OperationalOutputRoot $Root -WorkflowId $Id `
                -OperationCode 'Assess.AfterTornRecord' -Name 'Recovered operation'
            Complete-SsasHealthExecutionOperation -Operation $operation -Status Succeeded
        }

        [System.IO.File]::ReadAllText($collisionPath) | Should -Be 'preserve this existing sidecar'
        $sidecars = @(Get-ChildItem -LiteralPath $workflow -Filter 'execution-events.discarded-*.bin')
        $sidecars.Count | Should -Be 2
        $recoveredSidecar = $sidecars | Where-Object Name -ne $collisionName
        [System.Text.Encoding]::UTF8.GetString([System.IO.File]::ReadAllBytes($recoveredSidecar.FullName)) |
            Should -Be $tail
        Assert-TrackingFilesValid -WorkflowPath $workflow
    }

    It 'marks an unfinished attempt Interrupted without inventing end times and recovers a torn final record' {
        $workflowId = 'recovery-001'
        Invoke-InModule -ArgumentList @($script:ops, $workflowId) -ScriptBlock {
            param($Root, $Id)
            $operation = Enter-SsasHealthExecutionOperation -OperationalOutputRoot $Root -WorkflowId $Id -OperationCode 'Assess.Interrupted' -Name 'Interrupted operation'
            $child = Enter-SsasHealthExecutionOperation -TrackingScope $operation -OperationCode 'Assess.InterruptedStep' -Name 'Interrupted step'
            Write-SsasHealthExecutionProgress -Operation $child -Completed 2 -Total 5 -Unit Steps -Force
            # Simulate process death: release the handles without completing or closing anything.
            $operation.Context.JournalStream.Dispose()
            $operation.Context.LockStream.Dispose()
        }
        $workflow = Join-Path $script:ops $workflowId
        $journal = Join-Path $workflow 'execution-events.jsonl'
        [System.IO.File]::AppendAllText($journal, '{"SchemaVersion":"1.0.0","Sequence":99,"Time')
        $hashBefore = (Get-FileHash -LiteralPath $journal).Hash

        $status = Get-SsasHealthExecutionStatus -OperationalOutputRoot $script:ops -WorkflowId $workflowId
        $status.Journal.IncompleteFinalRecord | Should -BeTrue
        $status.Journal.OwnerActive | Should -BeFalse
        $status.Journal.UnfinishedAttemptShownAsInterrupted | Should -BeTrue
        $status.Execution.Status | Should -Be 'Interrupted'
        (Get-FileHash -LiteralPath $journal).Hash | Should -Be $hashBefore -Because 'the read-only status command must not repair the journal'

        Invoke-InModule -ArgumentList @($script:ops, $workflowId) -ScriptBlock {
            param($Root, $Id)
            $operation = Enter-SsasHealthExecutionOperation -OperationalOutputRoot $Root -WorkflowId $Id -OperationCode 'Assess.Recovered' -Name 'Recovered operation'
            Complete-SsasHealthExecutionOperation -Operation $operation -Status Succeeded
        }

        Assert-TrackingFilesValid -WorkflowPath $workflow
        $document = Read-TrackedSnapshot -WorkflowPath $workflow
        @($document.Attempts | ForEach-Object Status) | Should -Be @('Interrupted', 'Succeeded')
        $document.Attempts[0].Reason | Should -Be 'Initial'
        $document.Attempts[1].Reason | Should -Be 'Retry'
        $document.Attempts[0].EndedAtUtc | Should -BeNullOrEmpty
        $interruptedNodes = @(Get-TrackedNode -Node $document.Attempts[0].Root)
        @($interruptedNodes | Where-Object Status -ne 'Interrupted').Count | Should -Be 0
        @($interruptedNodes | Where-Object { $null -ne $_.EndedAtUtc -or $null -ne $_.DurationMs }).Count | Should -Be 0
        @($document.Recovery | ForEach-Object Kind) | Should -Contain 'JournalTailDiscarded'
        @($document.Recovery | ForEach-Object Kind) | Should -Contain 'AttemptInterrupted'
        @(Get-ChildItem -LiteralPath $workflow -Filter 'execution-events.discarded-*.bin').Count | Should -Be 1
        (Get-Content -LiteralPath $journal -Raw) | Should -Not -Match '"Sequence":99'
    }

    It 'rejects corruption that is not an unterminated final record' {
        $workflowId = 'corrupt-001'
        Invoke-InModule -ArgumentList @($script:ops, $workflowId) -ScriptBlock {
            param($Root, $Id)
            $operation = Enter-SsasHealthExecutionOperation -OperationalOutputRoot $Root -WorkflowId $Id -OperationCode 'Assess.Corrupt' -Name 'Corrupt operation'
            Complete-SsasHealthExecutionOperation -Operation $operation -Status Succeeded
        }
        $journal = Join-Path $script:ops "$workflowId/execution-events.jsonl"
        $lines = @(Get-Content -LiteralPath $journal)
        $lines[2] = '{"not":"a record"}'
        [System.IO.File]::WriteAllLines($journal, $lines)

        { Get-SsasHealthExecutionStatus -OperationalOutputRoot $script:ops -WorkflowId $workflowId } | Should -Throw '*record 3*'
        {
            Invoke-InModule -ArgumentList @($script:ops, $workflowId) -ScriptBlock {
                param($Root, $Id)
                Enter-SsasHealthExecutionOperation -OperationalOutputRoot $Root -WorkflowId $Id -OperationCode 'Assess.Next' -Name 'Next operation'
            }
        } | Should -Throw '*record 3*'
        @(Get-Content -LiteralPath $journal).Count | Should -Be $lines.Count -Because 'a rejected journal is never appended to'
    }

    It 'rebuilds a missing, stale or invalid snapshot from the journal but rejects a snapshot ahead of it' {
        $workflowId = 'snapshot-001'
        $open = {
            param($Root, $Id)
            $operation = Enter-SsasHealthExecutionOperation -OperationalOutputRoot $Root -WorkflowId $Id -OperationCode 'Assess.Snapshot' -Name 'Snapshot operation'
            Complete-SsasHealthExecutionOperation -Operation $operation -Status Succeeded
        }
        Invoke-InModule -ArgumentList @($script:ops, $workflowId) -ScriptBlock $open
        $workflow = Join-Path $script:ops $workflowId
        $snapshotPath = Join-Path $workflow 'execution.json'

        Remove-Item -LiteralPath $snapshotPath
        (Get-SsasHealthExecutionStatus -OperationalOutputRoot $script:ops -WorkflowId $workflowId).Journal.SnapshotState | Should -Be 'Missing'
        Invoke-InModule -ArgumentList @($script:ops, $workflowId) -ScriptBlock $open
        $snapshot = Get-Content -LiteralPath $snapshotPath -Raw | ConvertFrom-Json
        @($snapshot.Recovery | Where-Object Reason -eq 'Missing').Count | Should -Be 1

        Set-Content -LiteralPath $snapshotPath -Value '{ not json'
        (Get-SsasHealthExecutionStatus -OperationalOutputRoot $script:ops -WorkflowId $workflowId).Journal.SnapshotState | Should -Be 'Invalid'
        Invoke-InModule -ArgumentList @($script:ops, $workflowId) -ScriptBlock $open
        Assert-TrackingFilesValid -WorkflowPath $workflow

        $ahead = (Get-Content -LiteralPath $snapshotPath -Raw | ConvertFrom-Json)
        $ahead.LastEventSequence = [long]$ahead.LastEventSequence + 50
        $ahead | ConvertTo-Json -Depth 100 | Set-Content -LiteralPath $snapshotPath
        {
            Invoke-InModule -ArgumentList @($script:ops, $workflowId) -ScriptBlock $open
        } | Should -Throw '*ahead of the journal*'
    }

    It 'rejects a second concurrent writer and allows one after the first releases the workflow' {
        $workflowId = 'owner-001'
        $first = Invoke-InModule -ArgumentList @($script:ops, $workflowId) -ScriptBlock {
            param($Root, $Id)
            Enter-SsasHealthExecutionOperation -OperationalOutputRoot $Root -WorkflowId $Id -OperationCode 'Assess.Owner' -Name 'Owner operation'
        }
        try {
            {
                Invoke-InModule -ArgumentList @($script:ops, $workflowId) -ScriptBlock {
                    param($Root, $Id)
                    Enter-SsasHealthExecutionOperation -OperationalOutputRoot $Root -WorkflowId $Id -OperationCode 'Assess.Second' -Name 'Second operation'
                }
            } | Should -Throw '*Another process owns execution tracking*'
            (Get-SsasHealthExecutionStatus -OperationalOutputRoot $script:ops -WorkflowId $workflowId).Journal.OwnerActive | Should -BeTrue
        }
        finally {
            Invoke-InModule -ArgumentList @(, $first) -ScriptBlock {
                param($Handle)
                Complete-SsasHealthExecutionOperation -Operation $Handle -Status Succeeded
            }
        }
        Invoke-InModule -ArgumentList @($script:ops, $workflowId) -ScriptBlock {
            param($Root, $Id)
            $operation = Enter-SsasHealthExecutionOperation -OperationalOutputRoot $Root -WorkflowId $Id -OperationCode 'Assess.Third' -Name 'Third operation'
            Complete-SsasHealthExecutionOperation -Operation $operation -Status Succeeded
        }
        @((Read-TrackedSnapshot -WorkflowPath (Join-Path $script:ops $workflowId)).Attempts).Count | Should -Be 2
    }
}

Describe 'Execution tracking boundary transitions' {
    It 'rejects invalid scopes, hierarchy, identifiers and ambiguous ownership' {
        $ops = Join-Path $TestDrive 'BoundaryOps'
        Invoke-InModule -ArgumentList @($ops) -ScriptBlock {
            param($Root)
            $emptyState = Initialize-SsasHealthExecutionState -WorkflowId 'empty-attempt'
            { Get-SsasHealthExecutionCurrentAttempt -Context ([pscustomobject]@{ State = $emptyState }) } |
                Should -Throw '*no active attempt*'
            { Assert-SsasHealthExecutionScope -Scope $null } | Should -Throw '*execution scope supplied*'

            $owner = Enter-SsasHealthExecutionOperation -OperationalOutputRoot $Root -WorkflowId 'scope-boundary-001' `
                -OperationCode 'Assess.ScopeBoundary' -Name 'Scope boundary'
            { Enter-SsasHealthExecutionOperation -TrackingScope $owner -OperationalOutputRoot $Root `
                    -OperationCode 'Assess.Ambiguous' -Name 'Ambiguous operation' } |
                Should -Throw '*either TrackingScope or OperationalOutputRoot*'

            $untypedScope = [pscustomobject]@{ Context = $owner.Context; NodeId = $owner.NodeId }
            { Assert-SsasHealthExecutionScope -Scope $untypedScope } | Should -Throw '*execution scope supplied*'
            $inactiveScope = [pscustomobject]@{ Context = $owner.Context; NodeId = 'n-99999' }
            $inactiveScope.PSObject.TypeNames.Insert(0, 'SsasHealth.ExecutionOperation')
            { Assert-SsasHealthExecutionScope -Scope $inactiveScope } | Should -Throw '*not an active node*'
            { Enter-SsasHealthExecutionOperation -TrackingScope $owner -NodeType Activity `
                    -OperationCode 'Assess.BadChildType' -Name 'Bad child type' } |
                Should -Throw '*cannot be created under a Activity node*'
            { Enter-SsasHealthExecutionOperation -TrackingScope $owner -ServerId 'bad/server' `
                    -OperationCode 'Assess.BadIdentity' -Name 'Bad identity' } |
                Should -Throw '*safe inventory identifiers*'
            Complete-SsasHealthExecutionOperation -Operation $owner -Status Succeeded

            $workflow = Enter-SsasHealthExecutionOperation -OperationalOutputRoot $Root -WorkflowId 'workflow-parent-001' `
                -NodeType Workflow -OperationCode 'Workflow.Coverage' -Name 'Workflow parent'
            $action = Enter-SsasHealthExecutionOperation -TrackingScope $workflow `
                -OperationCode 'Assess.WorkflowChild' -Name 'Workflow child'
            (Get-SsasHealthExecutionCurrentAttempt -Context $workflow.Context).Nodes[$action.NodeId].NodeType |
                Should -Be 'Action'
            Complete-SsasHealthExecutionOperation -Operation $action -Status Succeeded
            Complete-SsasHealthExecutionOperation -Operation $workflow -Status Succeeded

            {
                Enter-SsasHealthExecutionOperation -OperationalOutputRoot $Root -WorkflowId 'failed-open-001' `
                    -NodeType Subactivity -OperationCode 'Assess.InvalidPlacement' -Name 'Invalid placement'
            } | Should -Throw '*cannot be created under a Action node*'
            $reopened = Enter-SsasHealthExecutionOperation -OperationalOutputRoot $Root -WorkflowId 'failed-open-001' `
                -NodeType Workflow -OperationCode 'Workflow.Reopened' -Name 'Reopened workflow'
            Complete-SsasHealthExecutionOperation -Operation $reopened -Status Succeeded
        }
    }

    It 'starts pending work, cancels running descendants and skips unstarted work after failure' {
        $ops = Join-Path $TestDrive 'FailureCascadeOps'
        Invoke-InModule -ArgumentList @($ops) -ScriptBlock {
            param($Root)
            $owner = Enter-SsasHealthExecutionOperation -OperationalOutputRoot $Root -WorkflowId 'failure-cascade-001' `
                -OperationCode 'Assess.Cascade' -Name 'Cascade operation'
            $running = Enter-SsasHealthExecutionOperation -TrackingScope $owner -NodeType Subactivity -Pending `
                -OperationCode 'Assess.StartedChild' -Name 'Started child'
            Enter-SsasHealthExecutionPendingOperation -Operation $running
            $notStarted = Enter-SsasHealthExecutionOperation -TrackingScope $owner -NodeType Subactivity -Pending `
                -OperationCode 'Assess.UnstartedChild' -Name 'Unstarted child'

            try { throw [System.InvalidOperationException]::new('Synthetic upstream failure.') }
            catch { Complete-SsasHealthExecutionOperation -Operation $owner -ErrorRecord $_ }

            Complete-SsasHealthExecutionOperation -Operation $running -Status Succeeded
            Complete-SsasHealthExecutionOperation -Operation $notStarted -Status Succeeded
        }

        $root = (Read-TrackedSnapshot -WorkflowPath (Join-Path $ops 'failure-cascade-001')).Attempts[0].Root
        $ownerNode = $root.Children[0].Children[0]
        $ownerNode.Status | Should -Be 'Failed'
        $startedNode = $ownerNode.Children | Where-Object OperationCode -eq 'Assess.StartedChild'
        $startedNode.Status | Should -Be 'Failed'
        $startedNode.StartedAtUtc | Should -Not -BeNullOrEmpty
        $unstartedNode = $ownerNode.Children | Where-Object OperationCode -eq 'Assess.UnstartedChild'
        $unstartedNode.Status | Should -Be 'Skipped'
        $unstartedNode.StatusReasonCode | Should -Be 'UpstreamFailed'
        $unstartedNode.StartedAtUtc | Should -BeNullOrEmpty
    }

    It 'rejects events for an unknown attempt and refuses writes to faulted or closed contexts' {
        $ops = Join-Path $TestDrive 'EventGuardOps'
        Invoke-InModule -ArgumentList @($ops) -ScriptBlock {
            param($Root)
            $owner = Enter-SsasHealthExecutionOperation -OperationalOutputRoot $Root -WorkflowId 'event-guards-001' `
                -OperationCode 'Assess.EventGuards' -Name 'Event guards'
            $context = $owner.Context
            $attemptId = (Get-SsasHealthExecutionCurrentAttempt -Context $context).AttemptId
            {
                Write-SsasHealthExecutionEvent -Context $context -EventType NodeEnded `
                    -AttemptId 'at-unknown' -NodeId $null -Data @{ Status = 'Succeeded' }
            } | Should -Throw '*not valid for the current state*'

            $context.Faulted = [System.IO.IOException]::new('Synthetic persistence failure.')
            {
                Write-SsasHealthExecutionEvent -Context $context -EventType NodeEnded `
                    -AttemptId $attemptId -NodeId $null -Data @{ Status = 'Succeeded' }
            } | Should -Throw '*faulted and no longer records state*'
            $context.Faulted = $null
            Complete-SsasHealthExecutionOperation -Operation $owner -Status Succeeded
            {
                Write-SsasHealthExecutionEvent -Context $context -EventType NodeEnded `
                    -AttemptId $attemptId -NodeId $null -Data @{ Status = 'Succeeded' }
            } | Should -Throw '*context is closed*'
        }
    }
}

Describe 'Estate checkpoint integrity helpers' {
    It 'hashes only server-scoped files and writes schema-validated resume checkpoints atomically' {
        $package = Join-Path $TestDrive 'CheckpointPackage'
        $serverRoot = Join-Path $package 'runs/run-checkpoint-001/SYN-CHECKPOINT-01'
        $null = New-Item -ItemType Directory -Path (Join-Path $serverRoot 'host') -Force
        'host' | Set-Content -LiteralPath (Join-Path $serverRoot 'host/host-config.json') -Encoding utf8
        'metrics' | Set-Content -LiteralPath (Join-Path $serverRoot 'performance.json') -Encoding utf8

        $snapshot = Invoke-InModule -ArgumentList @($package) -ScriptBlock {
            param($PackageRoot)
            Get-SsasHealthEstateServerArtifactSnapshot -PackageRoot $PackageRoot `
                -RunId 'run-checkpoint-001' -ServerId 'SYN-CHECKPOINT-01'
        }
        @($snapshot).Count | Should -Be 2
        @($snapshot | ForEach-Object RelativePath) | Should -Be @(
            'runs/run-checkpoint-001/SYN-CHECKPOINT-01/host/host-config.json',
            'runs/run-checkpoint-001/SYN-CHECKPOINT-01/performance.json'
        )
        @($snapshot | Where-Object Sha256 -NotMatch '^[0-9a-f]{64}$').Count | Should -Be 0
        $missingSnapshot = Invoke-InModule -ArgumentList @($package) -ScriptBlock {
            param($PackageRoot)
            Get-SsasHealthEstateServerArtifactSnapshot -PackageRoot $PackageRoot `
                -RunId 'run-checkpoint-001' -ServerId 'SYN-CHECKPOINT-02'
        }
        @($missingSnapshot).Count | Should -Be 0

        Invoke-InModule -ArgumentList @($package, $snapshot) -ScriptBlock {
            param($PackageRoot, $Artifacts)
            Assert-SsasHealthEstateServerArtifactSnapshot -PackageRoot $PackageRoot `
                -RunId 'run-checkpoint-001' -ServerId 'SYN-CHECKPOINT-01' -ExpectedArtifacts $Artifacts
        }
        'changed' | Set-Content -LiteralPath (Join-Path $serverRoot 'performance.json') -Encoding utf8
        {
            Invoke-InModule -ArgumentList @($package, $snapshot) -ScriptBlock {
                param($PackageRoot, $Artifacts)
                Assert-SsasHealthEstateServerArtifactSnapshot -PackageRoot $PackageRoot `
                    -RunId 'run-checkpoint-001' -ServerId 'SYN-CHECKPOINT-01' -ExpectedArtifacts $Artifacts
            }
        } | Should -Throw '*Resume artifact changed*'

        $state = [ordered]@{
            SchemaVersion = '1.1.0'
            RunId = 'run-checkpoint-001'
            InventorySha256 = 'a' * 64
            PackageInventorySha256 = 'b' * 64
            RulesSha256 = 'c' * 64
            AssessmentContextSha256 = $null
            Status = 'Running'
            CreatedAtUtc = [DateTime]::UtcNow.ToString('o')
            UpdatedAtUtc = [DateTime]::UtcNow.ToString('o')
            Servers = @(
                @{
                    ServerId = 'SYN-CHECKPOINT-01'
                    Status = 'Pending'
                    StartedAtUtc = $null
                    EndedAtUtc = $null
                    Collectors = @()
                    Artifacts = @()
                }
            )
        }
        Invoke-InModule -ArgumentList @($package, $state) -ScriptBlock {
            param($PackageRoot, $Checkpoint)
            Write-SsasHealthEstateResumeState -State $Checkpoint -PackageRoot $PackageRoot
        }
        $statePath = Join-Path $package 'logs/estate-state.json'
        Test-Json -LiteralPath $statePath `
            -SchemaFile (Join-Path $script:repositoryRoot 'schemas/raw/estate-run-state.schema.json') |
            Should -BeTrue
        $written = Get-Content -LiteralPath $statePath -Raw | ConvertFrom-Json
        $written.RunId | Should -Be 'run-checkpoint-001'
        $written.UpdatedAtUtc | Should -Not -BeNullOrEmpty
        @(Get-ChildItem -LiteralPath (Join-Path $package 'logs') -Filter '*.tmp').Count | Should -Be 0

        $invalidState = [ordered]@{
            SchemaVersion = '1.1.0'
            RunId = 'run-checkpoint-002'
            Status = 'Running'
        }
        {
            Invoke-InModule -ArgumentList @($package, $invalidState) -ScriptBlock {
                param($PackageRoot, $Checkpoint)
                Write-SsasHealthEstateResumeState -State $Checkpoint -PackageRoot $PackageRoot
            }
        } | Should -Throw '*Required properties*'
        @(Get-ChildItem -LiteralPath (Join-Path $package 'logs') -Filter '*.tmp').Count | Should -Be 0
    }
}

Describe 'Execution tracking failures' {
    BeforeEach {
        $script:ops = Join-Path $TestDrive "FailOps-$([guid]::NewGuid().ToString('N').Substring(0, 8))"
    }

    It 'fails explicitly when the journal cannot be written and refuses further tracking' {
        Invoke-InModule -ArgumentList @($script:ops) -ScriptBlock {
            param($Root)
            $operation = Enter-SsasHealthExecutionOperation -OperationalOutputRoot $Root -WorkflowId 'journal-fail-001' -OperationCode 'Assess.Journal' -Name 'Journal operation'
            $operation.Context.JournalStream.Dispose()
            { Complete-SsasHealthExecutionOperation -Operation $operation -Status Succeeded } | Should -Throw '*failed to persist state*'
            $operation.Context.Faulted | Should -Not -BeNullOrEmpty
            $child = $null
            { $child = Enter-SsasHealthExecutionOperation -TrackingScope $operation -OperationCode 'Assess.After' -Name 'After fault' } |
                Should -Throw '*closed or faulted*'
            $child | Should -BeNullOrEmpty
            $operation.Context.Closed | Should -BeTrue -Because 'the lock is released even when tracking faulted'
        }
        Invoke-InModule -ArgumentList @($script:ops) -ScriptBlock {
            param($Root)
            # The faulted journal is still a valid journal, and the workflow lock is free again.
            $operation = Enter-SsasHealthExecutionOperation -OperationalOutputRoot $Root -WorkflowId 'journal-fail-001' -OperationCode 'Assess.Retry' -Name 'Retry operation'
            Complete-SsasHealthExecutionOperation -Operation $operation -Status Succeeded
        }
    }

    It 'does not start the operation when the first snapshot cannot be written' {
        Mock -CommandName Write-SsasHealthExecutionSnapshot -ModuleName SSAS.HealthCheck { throw [System.IO.IOException]::new('Synthetic snapshot failure.') }
        {
            Invoke-SsasHealthBaseline -PackageRoot (Join-Path $TestDrive 'NeverUsed') -RulesPath $script:rulesPath -OperationalOutputRoot $script:ops
        } | Should -Throw '*failed to persist state*'
    }

    It 'preserves the original operational failure when tracking also fails' {
        $package = Join-Path $TestDrive "FailPackage-$([guid]::NewGuid().ToString('N').Substring(0, 6))"
        & (Join-Path $script:repositoryRoot 'tools/New-SyntheticEvidence.ps1') -OutputRoot $package
        $originalEventWriter = Invoke-InModule -ScriptBlock {
            (Get-Command -Name Write-SsasHealthExecutionEvent).ScriptBlock
        }
        Mock -CommandName Write-SsasHealthExecutionEvent -ModuleName SSAS.HealthCheck `
            -ParameterFilter { $true } {
            param($Context, $EventType, $AttemptId, $NodeId, $Data, $Clock, $Snapshot, $Durable)
            if ($EventType -eq 'NodeEnded' -and $Data.Status -eq 'Failed') {
                throw [System.IO.IOException]::new('Synthetic tracking write failure.')
            }
            & $originalEventWriter @PSBoundParameters
        }

        $failure = $null
        try {
            Invoke-SsasHealthBaseline -PackageRoot $package -RulesPath (Join-Path $TestDrive 'missing-rules.json') -OperationalOutputRoot $script:ops
        }
        catch {
            $failure = $_
        }

        $failure | Should -Not -BeNullOrEmpty
        $failure.Exception | Should -BeOfType ([System.AggregateException])
        $types = @($failure.Exception.Flatten().InnerExceptions | ForEach-Object { $_.GetType().FullName })
        $types | Should -Contain 'System.IO.FileNotFoundException'
        $types | Should -Contain 'System.IO.IOException'
        $originalFailure = @($failure.Exception.Flatten().InnerExceptions | Where-Object { $_ -is [System.IO.FileNotFoundException] })[0]
        $originalFailure.Message | Should -Match 'missing-rules'
    }

    It 'classifies failures without recording messages, paths or secrets' {
        Invoke-InModule -ArgumentList @($script:ops) -ScriptBlock {
            param($Root)
            $operation = Enter-SsasHealthExecutionOperation -OperationalOutputRoot $Root -WorkflowId 'privacy-001' -OperationCode 'Assess.Privacy' -Name 'Privacy operation'
            $secret = 'Server=prod-sql01;Password=hunter2;Token=abc123;SELECT * FROM secret_table'
            $exceptions = @(
                [System.IO.InvalidDataException]::new("Privacy validation rejected $secret"),
                [System.UnauthorizedAccessException]::new($secret),
                [System.ArgumentException]::new($secret),
                [System.IO.FileNotFoundException]::new($secret)
            )
            $codes = foreach ($exception in $exceptions) {
                try { throw $exception } catch { (Get-SsasHealthExecutionFailure -ErrorRecord $_).Failure.ReasonCode }
            }
            $codes | Should -Be @('PrivacyValidationRejected', 'AccessDenied', 'InvalidInput', 'PathNotFound')
            try { throw [System.IO.InvalidDataException]::new($secret) } catch { Complete-SsasHealthExecutionOperation -Operation $operation -ErrorRecord $_ }
        }
        $workflow = Join-Path $script:ops 'privacy-001'
        $text = (Get-Content -LiteralPath (Join-Path $workflow 'execution.json') -Raw) + (Get-Content -LiteralPath (Join-Path $workflow 'execution-events.jsonl') -Raw)
        $text | Should -Not -Match 'hunter2|prod-sql01|abc123|secret_table|SELECT'
        (Read-TrackedSnapshot -WorkflowPath $workflow).Attempts[0].Root.Failure.ReasonCode | Should -Be 'EvidenceInvalid'
    }
}

Describe 'Execution progress and shareable diagnostics' {
    It 'keeps unknown totals unknown and does not treat complete progress as success' {
        $ops = Join-Path $TestDrive 'ProgressOps'
        Invoke-InModule -ArgumentList @($ops) -ScriptBlock {
            param($Root)
            $operation = Enter-SsasHealthExecutionOperation -OperationalOutputRoot $Root -WorkflowId 'progress-001' -OperationCode 'Assess.Progress' -Name 'Progress operation'
            $node = (Get-SsasHealthExecutionCurrentAttempt -Context $operation.Context).Nodes[$operation.NodeId]
            $node.Progress | Should -BeNullOrEmpty -Because 'no progress is recorded until a unit is reported'
            Write-SsasHealthExecutionProgress -Operation $operation -Completed 3 -Total $null -Unit Rowsets -Force
            $node.Progress.Percent | Should -BeNullOrEmpty
            $node.Progress.Total | Should -BeNullOrEmpty
            { Write-SsasHealthExecutionProgress -Operation $operation -Completed 1 -Total $null -Unit Rowsets -Force } | Should -Throw '*backwards*'
            Write-SsasHealthExecutionProgress -Operation $operation -Completed 4 -Total 4 -Unit Rowsets -Force
            $node.Progress.Percent | Should -Be 100
            try { throw [System.InvalidOperationException]::new('boom') } catch { Complete-SsasHealthExecutionOperation -Operation $operation -ErrorRecord $_ }
        }
        $workflow = Join-Path $ops 'progress-001'
        Assert-TrackingFilesValid -WorkflowPath $workflow
        $root = (Read-TrackedSnapshot -WorkflowPath $workflow).Attempts[0].Root
        $action = $root.Children[0]
        $activity = $action.Children[0]
        $activity.Progress.Percent | Should -Be 100
        $activity.Status | Should -Be 'Failed'
        $root.Status | Should -Be 'Failed'
    }

    It 'separates real identities from shareable aliases and never exports tracking into packages' {
        $ops = Join-Path $TestDrive 'ShareOps'
        $dmvRoot = Join-Path $TestDrive 'SharePackage'
        function global:Invoke-ASCmd { [CmdletBinding()] param([string] $Server, [string] $Query, [int] $QueryTimeout, [string] $Database, [System.Management.Automation.PSCredential] $Credential) }
        try {
            Mock -CommandName Invoke-ASCmd -ModuleName SSAS.HealthCheck {
                param($Query)
                if ($Query -like '*DISCOVER_SCHEMA_ROWSETS*') { return '<root><row><SchemaName>DBSCHEMA_CATALOGS</SchemaName></row></root>' }
                if ($Query -eq 'SELECT CATALOG_NAME FROM $SYSTEM.DBSCHEMA_CATALOGS') { return '<root><row><CATALOG_NAME>SyntheticModel</CATALOG_NAME></row></root>' }
                throw 'unexpected'
            }
            $null = Get-SsasHealthSSASDmvEvidence -Server 'synthetic-share-host\TABULAR' -ServerId 'SYN-SHARE-01' -InstanceId 'SYN-SHARE-01\TABULAR' `
                -RunId 'share-001' -OutputRoot $dmvRoot -OperationalOutputRoot $ops -Confirm:$false -ErrorAction SilentlyContinue
        }
        finally {
            Remove-Item Function:\global:Invoke-ASCmd -ErrorAction SilentlyContinue
        }
        $workflowId = (Get-ChildItem -LiteralPath $ops -Directory)[0].Name

        $internal = Get-SsasHealthExecutionStatus -OperationalOutputRoot $ops -WorkflowId $workflowId
        $internalText = ConvertTo-Json -InputObject $internal.Execution -Depth 100
        $internalText | Should -Match 'synthetic-share-host'
        $internalText | Should -Match 'SYN-SHARE-01'
        $internal.Journal.SnapshotState | Should -Be 'Current'
        if ($IsWindows) {
            (Get-Acl -LiteralPath (Join-Path $ops $workflowId)).AreAccessRulesProtected | Should -BeTrue -Because 'the tool restricts directories it creates'
        }

        $shareable = Get-SsasHealthExecutionStatus -OperationalOutputRoot $ops -WorkflowId $workflowId -Shareable
        $shareText = ConvertTo-Json -InputObject $shareable.Execution -Depth 100
        $shareText | Should -Not -Match 'synthetic-share-host|SYN-SHARE-01|SyntheticModel'
        $shareText | Should -Not -Match ([regex]::Escape([System.Environment]::MachineName))
        $shareText | Should -Match 'server-0001'
        Test-Json -Json $shareText -SchemaFile $script:snapshotSchema | Should -BeTrue

        @(Get-ChildItem -LiteralPath $dmvRoot -Recurse -File | Where-Object Name -Match '^execution').Count | Should -Be 0
        (Get-ChildItem -LiteralPath $dmvRoot -Recurse -File | ForEach-Object { Get-Content -LiteralPath $_.FullName -Raw }) -join "`n" |
            Should -Not -Match 'synthetic-share-host'
    }
}

Describe 'Deep Dive orchestration' {
    BeforeEach {
        $suffix = [guid]::NewGuid().ToString('N')
        $script:deepDiveOps = Join-Path $TestDrive "DeepDiveOps-$suffix"
        $script:deepDivePackage = Join-Path $TestDrive "DeepDivePackage-$suffix"
        $null = New-Item -ItemType Directory -Path $script:deepDivePackage -Force
    }

    It 'correlates approved child captures under one tracked parent and preserves opaque IDs' {
        Mock -CommandName Get-SsasHealthWindowsDeepDivePerfMonEvidence -ModuleName SSAS.HealthCheck {
            param($TrackingScope, $MaximumOutputBytes, $PerfMonInstanceName)
            $MaximumOutputBytes | Should -Be 131072
            $PerfMonInstanceName | Should -Be 'TABULAR'
            $step = & (Get-Module SSAS.HealthCheck) {
                param($ScopeHandle)
                Enter-SsasHealthExecutionOperation -TrackingScope $ScopeHandle -OperationCode 'Collect.DeepDiveTest.PerfMon' -Name 'Synthetic PerfMon capture'
            } $TrackingScope
            & (Get-Module SSAS.HealthCheck) {
                param($Handle)
                Complete-SsasHealthExecutionOperation -Operation $Handle -Status Succeeded
            } $step
            [pscustomobject]@{
                Status = 'Succeeded'
                CaptureId = 'a' * 32
                OutputPath = 'synthetic-perfmon.json'
            }
        }
        Mock -CommandName Get-SsasHealthSSASXEventEvidence -ModuleName SSAS.HealthCheck {
            param($TrackingScope, $OutputRoot, $Credential)
            $Credential | Should -BeOfType ([System.Management.Automation.PSCredential])
            $step = & (Get-Module SSAS.HealthCheck) {
                param($ScopeHandle)
                Enter-SsasHealthExecutionOperation -TrackingScope $ScopeHandle -OperationCode 'Collect.DeepDiveTest.XEvents' -Name 'Synthetic XEvents capture'
            } $TrackingScope
            & (Get-Module SSAS.HealthCheck) {
                param($Handle)
                Complete-SsasHealthExecutionOperation -Operation $Handle -Status Succeeded
            } $step
            $path = Join-Path $OutputRoot 'xevents.json'
            [ordered]@{ CaptureId = 'b' * 32 } | ConvertTo-Json | Set-Content -LiteralPath $path
            [pscustomobject]@{ Status = 'Succeeded'; OutputPath = $path }
        }

        $result = Invoke-SsasHealthDeepDive `
            -Server 'synthetic-ssas.example.invalid' `
            -ComputerName 'synthetic-host.example.invalid' `
            -ServerId 'SYN-DEEP-01' `
            -InstanceId 'instance-0001' `
            -RunId 'deep-run-001' `
            -OutputRoot $script:deepDivePackage `
            -OperationalOutputRoot $script:deepDiveOps `
            -ApproveDeepDive `
            -ApproveXEventCapture `
            -DurationSeconds 2 `
            -SampleIntervalSeconds 1 `
            -MaximumOutputBytes 131072 `
            -PerfMonInstanceName TABULAR `
            -Credential ([System.Management.Automation.PSCredential]::new(
                'synthetic-user',
                (ConvertTo-SecureString 'synthetic-secret' -AsPlainText -Force)
            )) `
            -Confirm:$false

        $result.Status | Should -Be 'Succeeded'
        $result.CaptureId | Should -Match '^deep-run-001-SYN-DEEP-01-20\d{6}T\d{6}\.\d{7}Z$'
        @($result.Captures).Count | Should -Be 2
        $result.Captures[0].CaptureId | Should -Be ('a' * 32)
        $result.Captures[1].CaptureId | Should -Be ('b' * 32)
        $result.Captures[1].OutputPath | Should -Be (Join-Path $script:deepDivePackage 'xevents.json')
        $result.InstanceId | Should -Be 'instance-0001'
        ($result | ConvertTo-Json -Depth 10) | Should -Not -Match 'synthetic-ssas|synthetic-host'

        $workflowPath = Get-TrackedWorkflowPath -OperationalRoot $script:deepDiveOps -WorkflowId $null
        Assert-TrackingFilesValid -WorkflowPath $workflowPath
        $snapshot = Read-TrackedSnapshot -WorkflowPath $workflowPath
        $operationNode = $snapshot.Attempts[0].Root.Children[0].Children[0]
        $operationNode.NodeType | Should -Be 'Action'
        $operationNode.ActivityName | Should -Be "Deep Dive $($result.CaptureId)"
        $operationNode.Children.NodeType | Should -Be @('Activity', 'Activity')
        $operationNode.Children.Status | Should -Be @('Succeeded', 'Succeeded')
        $shareable = Get-SsasHealthExecutionStatus -OperationalOutputRoot $script:deepDiveOps `
            -WorkflowId $snapshot.WorkflowId -Shareable
        (ConvertTo-Json -InputObject $shareable.Execution -Depth 20) | Should -Not -Match 'SYN-DEEP-01|synthetic-ssas|synthetic-host'
    }

    It 'returns Partial when an approved optional capture reports partial evidence' {
        Mock -CommandName Get-SsasHealthWindowsDeepDivePerfMonEvidence -ModuleName SSAS.HealthCheck {
            [pscustomobject]@{ Status = 'Partial'; CaptureId = 'c' * 32; OutputPath = 'synthetic-perfmon.json' }
        }
        Mock -CommandName Get-SsasHealthSSASXEventEvidence -ModuleName SSAS.HealthCheck

        $result = Invoke-SsasHealthDeepDive `
            -Server 'synthetic-ssas' -ComputerName 'synthetic-host' `
            -ServerId 'SYN-DEEP-02' -InstanceId 'instance-0002' -RunId 'deep-run-002' `
            -OutputRoot $script:deepDivePackage -ApproveDeepDive -DurationSeconds 2 `
            -SampleIntervalSeconds 1 -Confirm:$false

        $result.Status | Should -Be 'Partial'
        $result.Captures[0].Status | Should -Be 'Partial'
        Should -Invoke -CommandName Get-SsasHealthSSASXEventEvidence -ModuleName SSAS.HealthCheck -Times 0
    }

    It 'stops before the next collector when cancellation is requested and preserves tracked cancellation' {
        $source = [System.Threading.CancellationTokenSource]::new()
        try {
            Mock -CommandName Get-SsasHealthWindowsDeepDivePerfMonEvidence -ModuleName SSAS.HealthCheck {
                param($TrackingScope)
                $step = & (Get-Module SSAS.HealthCheck) {
                    param($ScopeHandle)
                    Enter-SsasHealthExecutionOperation -TrackingScope $ScopeHandle -OperationCode 'Collect.DeepDiveTest.PerfMon' -Name 'Synthetic PerfMon capture'
                } $TrackingScope
                & (Get-Module SSAS.HealthCheck) {
                    param($Handle)
                    Complete-SsasHealthExecutionOperation -Operation $Handle -Status Succeeded
                } $step
                $source.Cancel()
                [pscustomobject]@{ Status = 'Succeeded'; CaptureId = 'd' * 32; OutputPath = 'synthetic-perfmon.json' }
            }
            Mock -CommandName Get-SsasHealthSSASXEventEvidence -ModuleName SSAS.HealthCheck

            {
                Invoke-SsasHealthDeepDive `
                    -Server 'synthetic-ssas' -ComputerName 'synthetic-host' `
                    -ServerId 'SYN-DEEP-03' -InstanceId 'instance-0003' -RunId 'deep-run-003' `
                    -OutputRoot $script:deepDivePackage -OperationalOutputRoot $script:deepDiveOps `
                    -ApproveDeepDive -ApproveXEventCapture -DurationSeconds 2 `
                    -SampleIntervalSeconds 1 -CancellationToken $source.Token -Confirm:$false
            } | Should -Throw '*canceled*'

            Should -Invoke -CommandName Get-SsasHealthSSASXEventEvidence -ModuleName SSAS.HealthCheck -Times 0
            $workflowPath = Get-TrackedWorkflowPath -OperationalRoot $script:deepDiveOps -WorkflowId $null
            $snapshot = Read-TrackedSnapshot -WorkflowPath $workflowPath
            $operationNode = $snapshot.Attempts[0].Root.Children[0].Children[0]
            $operationNode.Status | Should -Be 'Cancelled' -Because (ConvertTo-Json -InputObject $snapshot.Attempts[0].Root -Depth 20 -Compress)
        }
        finally {
            $source.Dispose()
        }
    }

    It 'surfaces an XEvents cleanup failure instead of reporting a successful Deep Dive' {
        Mock -CommandName Get-SsasHealthWindowsDeepDivePerfMonEvidence -ModuleName SSAS.HealthCheck {
            [pscustomobject]@{ Status = 'Succeeded'; CaptureId = 'e' * 32; OutputPath = 'synthetic-perfmon.json' }
        }
        Mock -CommandName Get-SsasHealthSSASXEventEvidence -ModuleName SSAS.HealthCheck {
            throw [System.InvalidOperationException]::new('Synthetic owned trace cleanup failure.')
        }

        {
            Invoke-SsasHealthDeepDive `
                -Server 'synthetic-ssas' -ComputerName 'synthetic-host' `
                -ServerId 'SYN-DEEP-04' -InstanceId 'instance-0004' -RunId 'deep-run-004' `
                -OutputRoot $script:deepDivePackage -ApproveDeepDive -ApproveXEventCapture `
                -DurationSeconds 2 -SampleIntervalSeconds 1 -Confirm:$false
        } | Should -Throw '*Synthetic owned trace cleanup failure*'
    }

    It 'performs no writes or collector calls under WhatIf' {
        Mock -CommandName Get-SsasHealthWindowsDeepDivePerfMonEvidence -ModuleName SSAS.HealthCheck
        Mock -CommandName Get-SsasHealthSSASXEventEvidence -ModuleName SSAS.HealthCheck
        $whatIfOps = Join-Path $TestDrive 'DeepDiveWhatIfOps'
        $whatIfPackage = Join-Path $TestDrive 'DeepDiveWhatIfPackage'
        Mock -CommandName Get-SsasHealthSSASDmvSnapshotEvidence -ModuleName SSAS.HealthCheck

        $result = Invoke-SsasHealthDeepDive `
            -Server 'synthetic-ssas' -ComputerName 'synthetic-host' `
            -ServerId 'SYN-DEEP-05' -InstanceId 'instance-0005' -RunId 'deep-run-005' `
            -OutputRoot $whatIfPackage -OperationalOutputRoot $whatIfOps -IncludeDmvSnapshots -WhatIf -Confirm:$false

        $result.Status | Should -Be 'NotCollected'
        Test-Path -LiteralPath $whatIfOps | Should -BeFalse
        Test-Path -LiteralPath $whatIfPackage | Should -BeFalse
        Should -Invoke -CommandName Get-SsasHealthWindowsDeepDivePerfMonEvidence -ModuleName SSAS.HealthCheck -Times 0
        Should -Invoke -CommandName Get-SsasHealthSSASXEventEvidence -ModuleName SSAS.HealthCheck -Times 0
        Should -Invoke -CommandName Get-SsasHealthSSASDmvSnapshotEvidence -ModuleName SSAS.HealthCheck -Times 0
    }

    It 'rejects malformed parent capture IDs and requires explicit Deep Dive approval' {
        {
            Invoke-SsasHealthDeepDive `
                -Server 'synthetic-ssas' -ComputerName 'synthetic-host' `
                -ServerId 'SYN-DEEP-06' -InstanceId 'instance-0006' -RunId 'deep-run-006' `
                -OutputRoot $script:deepDivePackage -CaptureId 'wrong-run-id' -Confirm:$false
        } | Should -Throw '*must match this run, server, and a UTC timestamp*'

        {
            Invoke-SsasHealthDeepDive `
                -Server 'synthetic-ssas' -ComputerName 'synthetic-host' `
                -ServerId 'SYN-DEEP-06' -InstanceId 'instance-0006' -RunId 'deep-run-006' `
                -OutputRoot $script:deepDivePackage -Confirm:$false
        } | Should -Throw '*Pass -ApproveDeepDive*'
    }
}
