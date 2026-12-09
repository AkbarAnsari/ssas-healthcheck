# Execution tracking operations: context lifecycle, node lifecycle and the shared command wrapper.

function ConvertTo-SsasHealthTrackingException {
    # Tracking failures are marked so classification never confuses them with the tracked operation.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Message,
        [System.Exception] $InnerException
    )

    $exception = [System.IO.IOException]::new($Message, $InnerException)
    $exception.Data['SsasHealth.ExecutionTracking'] = $true
    $exception
}

function Get-SsasHealthExecutionCurrentAttempt {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Context
    )

    $attempts = $Context.State.Attempts
    if ($attempts.Count -eq 0) {
        throw [System.InvalidOperationException]::new('Execution tracking has no active attempt.')
    }
    $attempts[$attempts.Count - 1]
}

function Save-SsasHealthExecutionSnapshot {
    # Schema validation is deferred between lifecycle boundaries to keep large estates cheap.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Context,
        [Parameter(Mandatory)]
        [object] $Clock,
        [switch] $Validate
    )

    $live = @{}
    foreach ($nodeId in @($Context.Timers.Keys)) {
        $live[$nodeId] = [long][Math]::Max(0, [Math]::Round($Clock.MonotonicMilliseconds - $Context.Timers[$nodeId]))
    }
    $document = ConvertTo-SsasHealthExecutionSnapshot -State $Context.State -LiveDuration $live
    $due = ($Clock.MonotonicMilliseconds - $Context.LastValidationMilliseconds) -ge 30000
    Write-SsasHealthExecutionSnapshot -Path $Context.Paths.SnapshotPath -Document $document -Validate:($Validate -or $due)
    if ($Validate -or $due) {
        $Context.LastValidationMilliseconds = $Clock.MonotonicMilliseconds
    }
    $Context.LastSnapshotMilliseconds = $Clock.MonotonicMilliseconds
}

function Write-SsasHealthExecutionEvent {
    <#
    .SYNOPSIS
    Applies one event to the state, appends it to the journal, then refreshes the snapshot when due.
    .DESCRIPTION
    A rejected transition throws before anything is written. Any persistence
    failure faults the context permanently so tracking is never silently lost.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Context,
        [Parameter(Mandatory)]
        [string] $EventType,
        [Parameter(Mandatory)]
        [string] $AttemptId,
        [AllowNull()]
        [string] $NodeId,
        [System.Collections.IDictionary] $Data = @{},
        [object] $Clock,
        [ValidateSet('Always', 'Throttled')]
        [string] $Snapshot = 'Throttled',
        [switch] $Durable
    )

    if ($Context.Closed) {
        throw (ConvertTo-SsasHealthTrackingException -Message 'Execution tracking context is closed.')
    }
    if ($null -ne $Context.Faulted) {
        throw (ConvertTo-SsasHealthTrackingException -Message 'Execution tracking is faulted and no longer records state.' -InnerException $Context.Faulted)
    }
    if ($null -eq $Clock) {
        $Clock = Get-SsasHealthExecutionClock
    }
    $record = [ordered]@{
        SchemaVersion = $script:SsasHealthExecutionSchemaVersion
        Sequence = [long]$Context.State.LastSequence + 1
        TimestampUtc = $Clock.UtcNow.UtcDateTime.ToString('o')
        WorkflowId = $Context.WorkflowId
        AttemptId = $AttemptId
        EventType = $EventType
        NodeId = $(if ([string]::IsNullOrEmpty($NodeId)) { $null } else { $NodeId })
        Data = $Data
    }
    if ($Context.State.Job) {
        $record.JobId = [string]$Context.State.Job.JobId
        $record.EventId = "$($Context.State.Job.JobId)-E$($record.Sequence)"
        $record.CorrelationId = [string]$Context.State.Job.CorrelationId
        $record.Severity = 'Information'
        if ($Data.Contains('Status')) { $record.Outcome = [string]$Data.Status }
    }
    try {
        Invoke-SsasHealthExecutionReducer -State $Context.State -Record $record
    }
    catch [System.IO.InvalidDataException] {
        throw [System.InvalidOperationException]::new('The execution tracking operation is not valid for the current state.', $_.Exception)
    }
    try {
        $bytes = [System.Text.UTF8Encoding]::new($false).GetBytes((ConvertTo-Json -InputObject $record -Compress -Depth 20) + "`n")
        $Context.JournalStream.Write($bytes, 0, $bytes.Length)
        $Context.JournalStream.Flush([bool]$Durable)
        if ($Snapshot -eq 'Always' -or
            ($Clock.MonotonicMilliseconds - $Context.LastSnapshotMilliseconds) -ge $Context.SnapshotIntervalMilliseconds) {
            Save-SsasHealthExecutionSnapshot -Context $Context -Clock $Clock -Validate:$Durable
        }
    }
    catch {
        $Context.Faulted = $_.Exception
        throw (ConvertTo-SsasHealthTrackingException -Message 'Execution tracking failed to persist state.' -InnerException $_.Exception)
    }
    $record
}

function Open-SsasHealthExecutionContext {
    <#
    .SYNOPSIS
    Takes exclusive ownership of one workflow's tracking files and starts a new attempt.
    .DESCRIPTION
    Recovers from the journal: an unterminated final record is moved to a sidecar
    and recorded, any other corruption throws, a stale or invalid execution.json
    is rebuilt, and an unfinished earlier attempt is marked Interrupted without
    inventing an end time.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $OperationalOutputRoot,
        [Parameter(Mandatory)]
        [string] $WorkflowId,
        [Parameter(Mandatory)]
        [ValidateSet('Estate', 'Direct', 'Offline', 'Operation')]
        [string] $WorkflowType,
        [string] $RunId,
        [string[]] $EvidenceRoot = @(),
        [switch] $Resume,
        [int] $SnapshotIntervalMilliseconds = 1000
    )

    $paths = Resolve-SsasHealthExecutionStorePath -OperationalOutputRoot $OperationalOutputRoot -WorkflowId $WorkflowId -EvidenceRoot $EvidenceRoot
    $lockStream = $null
    $journalStream = $null
    try {
        try {
            $lockStream = [System.IO.File]::Open($paths.LockPath, [System.IO.FileMode]::OpenOrCreate, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
        }
        catch [System.IO.IOException] {
            throw (ConvertTo-SsasHealthTrackingException -Message 'Another process owns execution tracking for this workflow.' -InnerException $_.Exception)
        }

        $state = Initialize-SsasHealthExecutionState -WorkflowId $WorkflowId
        $tail = $null
        $validLength = [long]0
        if (Test-Path -LiteralPath $paths.JournalPath) {
            $journal = Read-SsasHealthExecutionJournal -Path $paths.JournalPath -WorkflowId $WorkflowId
            foreach ($record in $journal.Records) {
                Invoke-SsasHealthExecutionReducer -State $state -Record $record
            }
            $tail = $journal.TailBytes
            $validLength = $journal.ValidLength
        }
        $snapshotReason = $null
        if (Test-Path -LiteralPath $paths.SnapshotPath) {
            $schemaPath = Join-Path $PSScriptRoot '../../../schemas/raw/execution.schema.json'
            $header = $null
            try {
                if (Test-Json -LiteralPath $paths.SnapshotPath -SchemaFile $schemaPath -ErrorAction Stop) {
                    $header = Read-SsasHealthJson -Path $paths.SnapshotPath
                }
            }
            catch {
                $header = $null
            }
            if ($null -eq $header -or [string]$header.WorkflowId -cne $WorkflowId) {
                $snapshotReason = 'Invalid'
            }
            elseif ([long]$header.LastEventSequence -gt $state.LastSequence) {
                throw [System.IO.InvalidDataException]::new('Execution snapshot is ahead of the journal; the journal may have been truncated or replaced.')
            }
            elseif ([long]$header.LastEventSequence -lt $state.LastSequence) {
                $snapshotReason = 'Stale'
            }
        }
        elseif ($state.LastSequence -gt 0) {
            $snapshotReason = 'Missing'
        }

        $journalStream = [System.IO.FileStream]::new($paths.JournalPath, [System.IO.FileMode]::OpenOrCreate, [System.IO.FileAccess]::Write, [System.IO.FileShare]::Read)
        $sidecarName = $null
        if ($null -ne $tail) {
            $sidecarName = "execution-events.discarded-$([long]$state.LastSequence + 1).bin"
            $sidecarPath = Join-Path $paths.Directory $sidecarName
            if (Test-Path -LiteralPath $sidecarPath) {
                $sidecarName = "execution-events.discarded-$([long]$state.LastSequence + 1)-$([guid]::NewGuid().ToString('N').Substring(0, 8)).bin"
                $sidecarPath = Join-Path $paths.Directory $sidecarName
            }
            [System.IO.File]::WriteAllBytes($sidecarPath, $tail)
            $journalStream.SetLength($validLength)
        }
        $null = $journalStream.Seek(0, [System.IO.SeekOrigin]::End)

        $context = [pscustomobject]@{
            PSTypeName = 'SsasHealth.ExecutionContext'
            WorkflowId = $WorkflowId
            Paths = $paths
            State = $state
            LockStream = $lockStream
            JournalStream = $journalStream
            Timers = @{}
            LastProgressMilliseconds = @{}
            LastSnapshotMilliseconds = [double]::NegativeInfinity
            LastValidationMilliseconds = [double]::NegativeInfinity
            SnapshotIntervalMilliseconds = $SnapshotIntervalMilliseconds
            ExecutionHost = [System.Environment]::MachineName
            Faulted = $null
            Closed = $false
        }

        $anchorAttemptId = if ($state.Attempts.Count -gt 0) { $state.Attempts[$state.Attempts.Count - 1].AttemptId } else { 'at-000000000000' }
        if ($null -ne $tail) {
            $tailHash = [Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData($tail)).ToLowerInvariant()
            $null = Write-SsasHealthExecutionEvent -Context $context -EventType JournalTailDiscarded -AttemptId $anchorAttemptId -NodeId $null `
                -Data ([ordered]@{ DiscardedByteCount = [long]$tail.Length; DiscardedSha256 = $tailHash; SidecarFileName = $sidecarName }) -Durable
        }
        foreach ($unfinished in @($state.Attempts | Where-Object Status -eq 'Running')) {
            $null = Write-SsasHealthExecutionEvent -Context $context -EventType AttemptInterrupted -AttemptId $unfinished.AttemptId -NodeId $null `
                -Data ([ordered]@{ LastObservedAtUtc = $unfinished.LastEventAtUtc }) -Durable
        }
        if ($null -ne $snapshotReason) {
            $null = Write-SsasHealthExecutionEvent -Context $context -EventType SnapshotRebuilt -AttemptId $anchorAttemptId -NodeId $null `
                -Data ([ordered]@{ Reason = $snapshotReason }) -Durable
        }
        $previous = if ($state.Attempts.Count -gt 0) { $state.Attempts[$state.Attempts.Count - 1] } else { $null }
        $reason = if ($null -eq $previous) { 'Initial' } elseif ($Resume) { 'Resume' } else { 'Retry' }
        $attemptId = 'at-' + [guid]::NewGuid().ToString('N').Substring(0, 12)
        $null = Write-SsasHealthExecutionEvent -Context $context -EventType AttemptStarted -AttemptId $attemptId -NodeId $null -Snapshot Always -Durable `
            -Data ([ordered]@{
                AttemptNumber = $state.Attempts.Count + 1
                Reason = $reason
                PreviousAttemptId = if ($null -ne $previous) { $previous.AttemptId } else { $null }
                WorkflowType = $WorkflowType
                RunId = if ([string]::IsNullOrWhiteSpace($RunId)) { $null } else { $RunId }
                ExecutionHost = $context.ExecutionHost
            })
        $context
    }
    catch {
        if ($null -ne $journalStream) { $journalStream.Dispose() }
        if ($null -ne $lockStream) { $lockStream.Dispose() }
        throw
    }
}

function Close-SsasHealthExecutionContext {
    # End the attempt from its workflow node, write the final snapshot and always release the lock.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Context
    )

    if ($Context.Closed) {
        return
    }
    try {
        if ($null -eq $Context.Faulted) {
            $attempt = Get-SsasHealthExecutionCurrentAttempt -Context $Context
            if ($attempt.Status -eq 'Running' -and $null -ne $attempt.RootNodeId) {
                $root = $attempt.Nodes[[string]$attempt.RootNodeId]
                if ($root.Status -in @('Pending', 'Running')) {
                    $null = Complete-SsasHealthExecutionNode -Context $Context -NodeId $root.NodeId
                }
                $null = Write-SsasHealthExecutionEvent -Context $Context -EventType AttemptEnded -AttemptId $attempt.AttemptId -NodeId $null `
                    -Data ([ordered]@{ Status = $root.Status }) -Snapshot Always -Durable
            }
        }
    }
    finally {
        $Context.Closed = $true
        $Context.JournalStream.Dispose()
        $Context.LockStream.Dispose()
    }
}

function Assert-SsasHealthExecutionScope {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Scope
    )

    if ($null -eq $Scope -or 'SsasHealth.ExecutionOperation' -notin @($Scope.PSObject.TypeNames)) {
        throw [System.ArgumentException]::new('TrackingScope must be an execution scope supplied by a parent operation.')
    }
    $context = $Scope.Context
    if ($context.Closed -or $null -ne $context.Faulted) {
        throw (ConvertTo-SsasHealthTrackingException -Message 'The supplied execution scope is closed or faulted.')
    }
    $attempt = Get-SsasHealthExecutionCurrentAttempt -Context $context
    $node = $null
    if (-not $attempt.Nodes.TryGetValue([string]$Scope.NodeId, [ref]$node) -or $node.Status -ne 'Running') {
        throw [System.ArgumentException]::new('The supplied execution scope is not an active node.')
    }
}

function Add-SsasHealthExecutionNode {
    # Create one node under the given parent; identity and target flow down from the parent unless overridden.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Context,
        [AllowNull()]
        [string] $ParentNodeId,
        [Parameter(Mandatory)]
        [string] $NodeType,
        [Parameter(Mandatory)]
        [string] $OperationCode,
        [Parameter(Mandatory)]
        [string] $Name,
        [bool] $Mandatory = $true,
        [string] $AggregationMode = 'Independent',
        [string] $RunId,
        [string] $ServerId,
        [string] $InstanceId,
        [AllowNull()]
        [System.Collections.IDictionary] $Target,
        [AllowNull()]
        [System.Collections.IDictionary] $Association,
        [switch] $Pending
    )

    Assert-SsasHealthExecutionLabel -Value $OperationCode -Kind Code
    Assert-SsasHealthExecutionLabel -Value $Name -Kind Name
    $attempt = Get-SsasHealthExecutionCurrentAttempt -Context $Context
    $parent = if ($ParentNodeId) { $attempt.Nodes[$ParentNodeId] } else { $null }
    if ($null -ne $parent -and $NodeType -notin @($script:SsasHealthExecutionChildTypeMap[$parent.NodeType])) {
        throw [System.ArgumentException]::new("A $NodeType node cannot be created under a $($parent.NodeType) node.")
    }
    foreach ($identifier in @($ServerId, $RunId)) {
        if (-not [string]::IsNullOrEmpty($identifier) -and $identifier -cnotmatch '^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$') {
            throw [System.ArgumentException]::new('Execution node identifiers must be safe inventory identifiers.')
        }
    }
    if (-not [string]::IsNullOrEmpty($InstanceId)) {
        $InstanceId = ConvertTo-SsasHealthOpaqueInstanceId -InstanceId $InstanceId
    }
    $clock = Get-SsasHealthExecutionClock
    $nodeId = 'n-{0:d5}' -f $attempt.NextOrdinal
    $specification = [ordered]@{
        ParentNodeId = $(if ($ParentNodeId) { $ParentNodeId } else { $null })
        NodeType = $NodeType
        OperationCode = $OperationCode
        ActivityName = $Name
        RunId = if ($RunId) { $RunId } elseif ($null -ne $parent) { $parent.RunId } else { $Context.State.RunId }
        ServerId = if ($ServerId) { $ServerId } elseif ($null -ne $parent) { $parent.ServerId } else { $null }
        InstanceId = if ($InstanceId) { $InstanceId } elseif ($null -ne $parent) { $parent.InstanceId } else { $null }
        ExecutionHost = $Context.ExecutionHost
        Target = if ($null -ne $Target) { $Target } elseif ($null -ne $parent) { $parent.Target } else { $null }
        Mandatory = $Mandatory
        AggregationMode = $AggregationMode
        Association = $Association
    }
    $snapshot = if ($NodeType -in @('Workflow', 'ServerScope', 'Action')) { 'Always' } else { 'Throttled' }
    $null = Write-SsasHealthExecutionEvent -Context $Context -EventType NodeCreated -AttemptId $attempt.AttemptId -NodeId $nodeId -Clock $clock -Snapshot $snapshot `
        -Data ([ordered]@{ Status = $(if ($Pending) { 'Pending' } else { 'Running' }); Node = $specification })
    if (-not $Pending) {
        $Context.Timers[$nodeId] = $clock.MonotonicMilliseconds
    }
    $nodeId
}

function Enter-SsasHealthExecutionOperation {
    <#
    .SYNOPSIS
    Starts tracking one operation and returns its handle, or $null when tracking is not requested.
    .DESCRIPTION
    With a parent TrackingScope the node joins the parent's workflow. With only an
    OperationalOutputRoot a new workflow is opened and the missing ancestors are
    created, so a directly invoked operation still has a complete hierarchy. The
    returned handle owns and later closes everything this call created.
    #>
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $TrackingScope,
        [AllowNull()]
        [string] $OperationalOutputRoot,
        [string[]] $EvidenceRoot = @(),
        [ValidateSet('Estate', 'Direct', 'Offline', 'Operation')]
        [string] $WorkflowType = 'Operation',
        [string] $WorkflowId,
        [string] $RunId,
        [switch] $ResumeAttempt,
        [ValidateSet('Auto', 'Workflow', 'ServerScope', 'Action', 'Activity', 'Subactivity')]
        [string] $NodeType = 'Auto',
        [ValidateSet('PackageAssessment', 'PackageSeal', 'PackageImport', 'ServerCollection')]
        [string] $Placement = 'PackageAssessment',
        [Parameter(Mandatory)]
        [string] $OperationCode,
        [Parameter(Mandatory)]
        [string] $Name,
        [bool] $Mandatory = $true,
        [ValidateSet('Independent', 'Sequential')]
        [string] $AggregationMode = 'Independent',
        [string] $ServerId,
        [string] $InstanceId,
        [AllowNull()]
        [System.Collections.IDictionary] $Target,
        [AllowNull()]
        [System.Collections.IDictionary] $Association,
        [switch] $Pending,
        [string] $SelfFor,
        [int] $SnapshotIntervalMilliseconds = 1000
    )

    $hasRoot = -not [string]::IsNullOrWhiteSpace($OperationalOutputRoot)
    if ($null -eq $TrackingScope -and -not $hasRoot) {
        return $null
    }
    if ($null -ne $TrackingScope -and $hasRoot) {
        throw [System.ArgumentException]::new('Specify either TrackingScope or OperationalOutputRoot, not both.')
    }
    $nodeParameters = @{
        OperationCode = $OperationCode
        Name = $Name
        Mandatory = $Mandatory
        AggregationMode = $AggregationMode
        RunId = $RunId
        ServerId = $ServerId
        InstanceId = $InstanceId
        Target = $Target
        Association = $Association
    }
    $owned = $false
    $ancestors = [System.Collections.Generic.List[string]]::new()

    if ($null -ne $TrackingScope) {
        Assert-SsasHealthExecutionScope -Scope $TrackingScope
        $context = $TrackingScope.Context
        $parentId = [string]$TrackingScope.NodeId
        $parentType = (Get-SsasHealthExecutionCurrentAttempt -Context $context).Nodes[$parentId].NodeType
        $resolvedType = if ($NodeType -ne 'Auto') {
            $NodeType
        }
        else {
            switch ($parentType) {
                'Workflow' { 'Action' }
                'ServerScope' { 'Action' }
                'Action' { 'Activity' }
                'Activity' { 'Subactivity' }
                # The enclosing subactivity already accounts for this work; the hierarchy has no deeper level.
                default { return $null }
            }
        }
        $nodeId = Add-SsasHealthExecutionNode -Context $context -ParentNodeId $parentId -NodeType $resolvedType @nodeParameters -Pending:$Pending
    }
    else {
        $owned = $true
        $effectiveWorkflowId = if ($WorkflowId) {
            $WorkflowId
        }
        elseif ($WorkflowType -eq 'Operation' -or [string]::IsNullOrWhiteSpace($RunId)) {
            'op-' + [guid]::NewGuid().ToString('N').Substring(0, 12)
        }
        else {
            '{0}-{1}' -f $WorkflowType.ToLowerInvariant(), $RunId
        }
        $context = Open-SsasHealthExecutionContext -OperationalOutputRoot $OperationalOutputRoot -WorkflowId $effectiveWorkflowId `
            -WorkflowType $WorkflowType -RunId $RunId -EvidenceRoot $EvidenceRoot -Resume:$ResumeAttempt `
            -SnapshotIntervalMilliseconds $SnapshotIntervalMilliseconds
        try {
            $workflowNames = @{
                Estate = @('Workflow.Estate', 'Estate assessment workflow')
                Direct = @('Workflow.Direct', 'Direct assessment workflow')
                Offline = @('Workflow.Offline', 'Offline assessment workflow')
                Operation = @('Workflow.Operation', 'Individual operation')
            }
            $placements = @{
                PackageAssessment = @($false, 'Assess.Package', 'Assess combined package')
                PackageSeal = @($false, 'Package.Seal', 'Seal and verify evidence package')
                PackageImport = @($false, 'Package.Import', 'Import offline evidence')
                ServerCollection = @($true, 'Collect.Evidence', 'Collect evidence')
            }
            $resolvedType = if ($NodeType -eq 'Auto') { 'Activity' } else { $NodeType }
            $parentId = $null
            if ($resolvedType -eq 'Workflow') {
                $nodeId = Add-SsasHealthExecutionNode -Context $context -ParentNodeId $null -NodeType Workflow @nodeParameters -Pending:$Pending
            }
            else {
                $parentId = Add-SsasHealthExecutionNode -Context $context -ParentNodeId $null -NodeType Workflow `
                    -OperationCode $workflowNames[$WorkflowType][0] -Name $workflowNames[$WorkflowType][1] -RunId $RunId
                $ancestors.Add($parentId)
                if ($placements[$Placement][0] -and $resolvedType -ne 'ServerScope') {
                    $parentId = Add-SsasHealthExecutionNode -Context $context -ParentNodeId $parentId -NodeType ServerScope `
                        -OperationCode 'Server.Scope' -Name 'Server scope' -ServerId $ServerId -InstanceId $InstanceId -Target $Target
                    $ancestors.Add($parentId)
                }
                if ($resolvedType -in @('Activity', 'Subactivity')) {
                    $parentId = Add-SsasHealthExecutionNode -Context $context -ParentNodeId $parentId -NodeType Action `
                        -OperationCode $placements[$Placement][1] -Name $placements[$Placement][2]
                    $ancestors.Add($parentId)
                }
                $nodeId = Add-SsasHealthExecutionNode -Context $context -ParentNodeId $parentId -NodeType $resolvedType @nodeParameters -Pending:$Pending
            }
        }
        catch {
            $failure = $_
            try { Close-SsasHealthExecutionContext -Context $context } catch { $failure = $_ }
            throw $failure
        }
    }

    [pscustomobject]@{
        PSTypeName = 'SsasHealth.ExecutionOperation'
        Context = $context
        NodeId = $nodeId
        Owned = $owned
        Ancestors = @($ancestors.ToArray())
        SelfFor = $SelfFor
        Annotations = @{}
        Completed = $false
    }
}

function Enter-SsasHealthExecutionPendingOperation {
    # Move a registered Pending node to Running and start its monotonic timer.
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Operation
    )

    if ($null -eq $Operation) {
        return
    }
    $context = $Operation.Context
    $attempt = Get-SsasHealthExecutionCurrentAttempt -Context $context
    $clock = Get-SsasHealthExecutionClock
    $nodeType = $attempt.Nodes[[string]$Operation.NodeId].NodeType
    $snapshot = if ($nodeType -in @('Workflow', 'ServerScope', 'Action')) { 'Always' } else { 'Throttled' }
    $null = Write-SsasHealthExecutionEvent -Context $context -EventType NodeRunning -AttemptId $attempt.AttemptId -NodeId $Operation.NodeId -Clock $clock -Snapshot $snapshot
    $context.Timers[[string]$Operation.NodeId] = $clock.MonotonicMilliseconds
}

function Write-SsasHealthExecutionProgress {
    # Journal bounded progress; unknown totals stay unknown and 100% never implies success.
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Operation,
        [Parameter(Mandatory)]
        [long] $Completed,
        [AllowNull()]
        [Nullable[long]] $Total,
        [Parameter(Mandatory)]
        [string] $Unit,
        [switch] $Force,
        [int] $MinimumIntervalMilliseconds = 500
    )

    if ($null -eq $Operation) {
        return
    }
    $context = $Operation.Context
    $attempt = Get-SsasHealthExecutionCurrentAttempt -Context $context
    $node = $attempt.Nodes[[string]$Operation.NodeId]
    $null = ConvertTo-SsasHealthExecutionProgress -Completed $Completed -Total $Total -Unit $Unit
    if ($null -ne $node.Progress -and $node.Progress.Unit -ceq $Unit -and $Completed -lt [long]$node.Progress.Completed) {
        throw [System.ArgumentException]::new('Execution progress cannot move backwards.')
    }
    $clock = Get-SsasHealthExecutionClock
    $nodeId = [string]$Operation.NodeId
    $finished = $null -ne $Total -and $Completed -eq $Total
    if (-not $Force -and -not $finished -and $context.LastProgressMilliseconds.ContainsKey($nodeId) -and
        ($clock.MonotonicMilliseconds - $context.LastProgressMilliseconds[$nodeId]) -lt $MinimumIntervalMilliseconds) {
        return
    }
    $null = Write-SsasHealthExecutionEvent -Context $context -EventType NodeProgress -AttemptId $attempt.AttemptId -NodeId $nodeId -Clock $clock `
        -Data ([ordered]@{ Completed = $Completed; Total = $Total; Unit = $Unit })
    $context.LastProgressMilliseconds[$nodeId] = $clock.MonotonicMilliseconds
}

function Write-SsasHealthExecutionResult {
    # Stage evidence-completeness and triage outcomes; they are persisted with the node's final status.
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Operation,
        [ValidateSet('Complete', 'Incomplete')]
        [string] $EvidenceCompleteness,
        [System.Collections.IDictionary] $HealthTriage,
        [ValidateSet('Succeeded', 'Partial', 'Failed', 'Skipped', 'NotApplicable', 'Cancelled')]
        [string] $Status,
        [string] $StatusReasonCode
    )

    if ($null -eq $Operation) {
        return
    }
    foreach ($key in @('EvidenceCompleteness', 'HealthTriage', 'Status', 'StatusReasonCode')) {
        if ($PSBoundParameters.ContainsKey($key)) {
            $Operation.Annotations[$key] = $PSBoundParameters[$key]
        }
    }
}

function Close-SsasHealthExecutionDescendant {
    # Settle unfinished descendants of a node that is ending, deepest first.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Context,
        [Parameter(Mandatory)]
        [string] $NodeId,
        [AllowNull()]
        [System.Collections.IDictionary] $Outcome
    )

    $attempt = Get-SsasHealthExecutionCurrentAttempt -Context $Context
    foreach ($childId in @($attempt.Nodes[$NodeId].ChildIds)) {
        Close-SsasHealthExecutionDescendant -Context $Context -NodeId $childId -Outcome $Outcome
        $child = $attempt.Nodes[$childId]
        if ($child.Status -notin @('Pending', 'Running')) {
            continue
        }
        $childOutcome = if ($child.Status -eq 'Running') {
            if ($null -ne $Outcome) {
                $Outcome
            }
            else {
                [ordered]@{
                    Status = 'Failed'
                    StatusReasonCode = $null
                    Failure = [ordered]@{
                        Category = 'Tracking'
                        ReasonCode = 'ChildNotClosed'
                        Explanation = 'A child node was still running when its parent completed.'
                        ExceptionType = $null
                    }
                }
            }
        }
        elseif ($null -ne $Outcome -and $Outcome.Status -eq 'Cancelled') {
            [ordered]@{ Status = 'Cancelled'; StatusReasonCode = 'CancellationRequested'; Failure = $null }
        }
        else {
            [ordered]@{ Status = 'Skipped'; StatusReasonCode = $(if ($null -ne $Outcome) { 'UpstreamFailed' } else { 'NotExecuted' }); Failure = $null }
        }
        $null = Complete-SsasHealthExecutionNode -Context $Context -NodeId $childId -Outcome $childOutcome
    }
}

function Complete-SsasHealthExecutionNode {
    <#
    .SYNOPSIS
    Ends one node with a deterministic status and returns it.
    .DESCRIPTION
    An Outcome (derived from an error) is final. Otherwise the status is the
    explicit Status merged with the aggregate of the node's children, so a
    mandatory child failure can never leave a Succeeded parent.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Context,
        [Parameter(Mandatory)]
        [string] $NodeId,
        [string] $Status,
        [AllowNull()]
        [System.Collections.IDictionary] $Outcome,
        [string] $StatusReasonCode,
        [System.Collections.IDictionary] $Annotation = @{}
    )

    $attempt = Get-SsasHealthExecutionCurrentAttempt -Context $Context
    $node = $attempt.Nodes[$NodeId]
    if ($node.Status -notin @('Pending', 'Running')) {
        return $node.Status
    }
    Close-SsasHealthExecutionDescendant -Context $Context -NodeId $NodeId -Outcome $Outcome
    $children = @($node.ChildIds | ForEach-Object { $attempt.Nodes[$_] })
    $failure = $null
    $reason = $StatusReasonCode
    if ($null -ne $Outcome) {
        $final = [string]$Outcome.Status
        $failure = $Outcome.Failure
        $reason = $Outcome.StatusReasonCode
    }
    else {
        $aggregate = Resolve-SsasHealthExecutionAggregateStatus -Children $children -Mode $node.AggregationMode
        $final = if ($Status -in @('Skipped', 'NotApplicable', 'Cancelled')) {
            $Status
        }
        elseif ([string]::IsNullOrEmpty($Status)) {
            if ($aggregate) { $aggregate } else { 'Succeeded' }
        }
        else {
            Merge-SsasHealthExecutionStatus -First $Status -Second $aggregate
        }
        if ($final -eq 'Failed') {
            $failure = [ordered]@{
                Category = 'Operation'
                ReasonCode = $(if ($Status -eq 'Failed') { 'ReportedFailed' } else { 'ChildOperationFailed' })
                Explanation = $(if ($Status -eq 'Failed') {
                        'The operation reported a Failed result; see the operation-specific status for detail.'
                    }
                    else {
                        'One or more child operations failed; see the failing child node.'
                    })
                ExceptionType = $null
            }
        }
        if ($final -eq 'Cancelled' -and -not $reason) { $reason = 'CancellationRequested' }
        if ($final -eq 'Skipped' -and -not $reason) { $reason = 'AllChildrenSkipped' }
        if ($final -eq 'NotApplicable' -and -not $reason) { $reason = 'AllChildrenNotApplicable' }
        if ($final -in @('Skipped', 'NotApplicable', 'Cancelled') -and -not $reason) {
            throw [System.ArgumentException]::new("A $final status requires a reason code.")
        }
    }
    if ($reason) {
        Assert-SsasHealthExecutionLabel -Value $reason -Kind Reason
    }
    else {
        $reason = $null
    }
    $completeness = if ($Annotation.Contains('EvidenceCompleteness')) { $Annotation.EvidenceCompleteness } else { $null }
    $triage = if ($Annotation.Contains('HealthTriage')) { $Annotation.HealthTriage } else { $null }
    foreach ($child in $children) {
        if ($null -eq $completeness -and $null -ne $child.EvidenceCompleteness) { $completeness = $child.EvidenceCompleteness }
        if ($null -eq $triage -and $null -ne $child.HealthTriage) { $triage = $child.HealthTriage }
    }
    $clock = Get-SsasHealthExecutionClock
    $duration = $null
    if ($Context.Timers.ContainsKey($NodeId)) {
        $duration = [long][Math]::Max(0, [Math]::Round($clock.MonotonicMilliseconds - $Context.Timers[$NodeId]))
    }
    $snapshot = if ($node.NodeType -in @('Workflow', 'ServerScope', 'Action')) { 'Always' } else { 'Throttled' }
    $null = Write-SsasHealthExecutionEvent -Context $Context -EventType NodeEnded -AttemptId $attempt.AttemptId -NodeId $NodeId -Clock $clock -Snapshot $snapshot `
        -Data ([ordered]@{
            Status = $final
            DurationMs = $duration
            Failure = $failure
            StatusReasonCode = $reason
            EvidenceCompleteness = $completeness
            HealthTriage = $triage
        })
    $Context.Timers.Remove($NodeId)
    $Context.LastProgressMilliseconds.Remove($NodeId)
    $final
}

function Complete-SsasHealthExecutionOperation {
    <#
    .SYNOPSIS
    Ends an operation, its auto-created ancestors and, when it owns it, the workflow attempt.
    .DESCRIPTION
    Pass -ErrorRecord from a catch block to record a sanitized failure or
    cancellation. The error is never altered; the caller rethrows it.
    #>
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Operation,
        [ValidateSet('Succeeded', 'Partial', 'Failed', 'Cancelled', 'Skipped', 'NotApplicable')]
        [string] $Status,
        [System.Management.Automation.ErrorRecord] $ErrorRecord,
        [string] $StatusReasonCode
    )

    if ($null -eq $Operation -or $Operation.Completed) {
        return
    }
    $context = $Operation.Context
    $Operation.Completed = $true
    try {
        $outcome = if ($null -ne $ErrorRecord) { Get-SsasHealthExecutionFailure -ErrorRecord $ErrorRecord } else { $null }
        $annotation = $Operation.Annotations
        $explicitStatus = if ($Status) { $Status } elseif ($annotation.Contains('Status')) { [string]$annotation.Status } else { $null }
        $explicitReason = if ($StatusReasonCode) { $StatusReasonCode } elseif ($annotation.Contains('StatusReasonCode')) { [string]$annotation.StatusReasonCode } else { $null }
        $null = Complete-SsasHealthExecutionNode -Context $context -NodeId $Operation.NodeId -Status $explicitStatus `
            -Outcome $outcome -StatusReasonCode $explicitReason -Annotation $annotation
        $reversed = @($Operation.Ancestors)
        [Array]::Reverse($reversed)
        foreach ($ancestorId in $reversed) {
            $null = Complete-SsasHealthExecutionNode -Context $context -NodeId $ancestorId -Outcome $outcome
        }
    }
    finally {
        if ($Operation.Owned) {
            Close-SsasHealthExecutionContext -Context $context
        }
    }
}

function Register-SsasHealthExecutionSkippedOperation {
    # Record an operation that was deliberately not run, so it stays visible instead of absent.
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $TrackingScope,
        [Parameter(Mandatory)]
        [string] $OperationCode,
        [Parameter(Mandatory)]
        [string] $Name,
        [ValidateSet('Skipped', 'NotApplicable')]
        [string] $Status = 'Skipped',
        [Parameter(Mandatory)]
        [string] $StatusReasonCode,
        [bool] $Mandatory = $false
    )

    if ($null -eq $TrackingScope) {
        return
    }
    $operation = Enter-SsasHealthExecutionOperation -TrackingScope $TrackingScope -OperationCode $OperationCode -Name $Name -Mandatory $Mandatory -Pending
    Complete-SsasHealthExecutionOperation -Operation $operation -Status $Status -StatusReasonCode $StatusReasonCode
}

function Get-SsasHealthExecutionPackageRunId {
    # Best-effort RunId for naming a workflow; an unreadable package simply has no stable workflow name.
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $PackageRoot
    )

    if ([string]::IsNullOrWhiteSpace($PackageRoot)) {
        return $null
    }
    try {
        $path = Join-Path (Get-SsasHealthFullPath -Path $PackageRoot) 'package.json'
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
            return $null
        }
        $runId = [string](Read-SsasHealthJson -Path $path).RunId
        if ($runId -cmatch '^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$') {
            return $runId
        }
    }
    catch {
        return $null
    }
    $null
}

function Get-SsasHealthExecutionAssociation {
    # Link a server node to the same server in the immediately preceding attempt of a resumed or retried workflow.
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Operation,
        [Parameter(Mandatory)]
        [string] $ServerId
    )

    if ($null -eq $Operation) {
        return $null
    }
    $attempts = $Operation.Context.State.Attempts
    if ($attempts.Count -lt 2) {
        return $null
    }
    $current = $attempts[$attempts.Count - 1]
    $previous = $attempts[$attempts.Count - 2]
    $match = @($previous.Nodes.Values | Where-Object { $_.NodeType -eq 'ServerScope' -and $_.ServerId -ceq $ServerId } | Select-Object -First 1)
    if ($match.Count -eq 0 -or $current.Reason -notin @('Resume', 'Retry')) {
        return $null
    }
    [ordered]@{
        Kind = $current.Reason
        PreviousAttemptId = $previous.AttemptId
        PreviousNodeId = $match[0].NodeId
    }
}

function Write-SsasHealthExecutionFailure {
    # Record a caught error on an operation; if tracking also fails, surface both and never mask the original.
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Operation,
        [Parameter(Mandatory)]
        [System.Management.Automation.ErrorRecord] $ErrorRecord
    )

    try {
        Complete-SsasHealthExecutionOperation -Operation $Operation -ErrorRecord $ErrorRecord
    }
    catch {
        throw [System.AggregateException]::new(
            'The operation and execution tracking both failed.',
            [System.Exception[]]@($ErrorRecord.Exception, $_.Exception))
    }
}

function Get-SsasHealthExecutionSelf {
    # The node a tracked re-invocation runs under, or $null when the command is not being tracked.
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Scope,
        [Parameter(Mandatory)]
        [System.Management.Automation.CommandInfo] $Command
    )

    if ($null -ne $Scope -and [string]$Scope.SelfFor -ceq $Command.Name) {
        return $Scope
    }
    $null
}

function Invoke-SsasHealthTrackedCommand {
    <#
    .SYNOPSIS
    Runs a public command again inside a tracked node so its body needs no try/catch.
    .DESCRIPTION
    Returns Handled = $false when tracking is not requested or under -WhatIf, and the
    caller continues untracked. Otherwise the command is re-invoked with its own
    node as TrackingScope; the original error, if any, is always rethrown.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [System.Management.Automation.CommandInfo] $Command,
        [Parameter(Mandatory)]
        [System.Collections.IDictionary] $BoundParameters,
        [Parameter(Mandatory)]
        [System.Collections.IDictionary] $Specification
    )

    $notHandled = [pscustomobject]@{ Handled = $false; Output = $null }
    $scope = $BoundParameters['TrackingScope']
    $root = $BoundParameters['OperationalOutputRoot']
    if ($null -ne $scope -and [string]$scope.SelfFor -ceq $Command.Name) {
        # This is the tracked re-invocation: its body runs under the node created below.
        return $notHandled
    }
    if ($null -eq $scope -and [string]::IsNullOrWhiteSpace([string]$root)) {
        return $notHandled
    }
    if ($WhatIfPreference -or [bool]$BoundParameters['WhatIf']) {
        return $notHandled
    }
    $read = { param([string] $Key) if ($Key -and $BoundParameters.ContainsKey($Key)) { $BoundParameters[$Key] } }
    $runId = & $read $Specification.RunIdParameter
    if (-not $runId -and $Specification.RunIdFromPackageParameter) {
        $runId = Get-SsasHealthExecutionPackageRunId -PackageRoot (& $read $Specification.RunIdFromPackageParameter)
    }
    $evidenceRoots = foreach ($parameterName in @($Specification.EvidenceRootParameter)) {
        $value = & $read $parameterName
        if (-not [string]::IsNullOrWhiteSpace([string]$value)) {
            $evidencePath = Get-SsasHealthFullPath -Path ([string]$value)
            # Path-based commands receive a file inside normalized/1.0.0; the package root is above it.
            for ($level = 0; $level -lt [int]$Specification.EvidenceRootAncestorLevels; $level++) {
                $parentPath = [System.IO.Path]::GetDirectoryName($evidencePath)
                if ($parentPath) { $evidencePath = $parentPath }
            }
            $evidencePath
        }
    }
    $target = $null
    if ($Specification.TargetParameters) {
        $targetParameters = $Specification.TargetParameters
        $target = ConvertTo-SsasHealthExecutionTarget `
            -HostName ([string](& $read $targetParameters.HostName)) `
            -SsasInstance ([string](& $read $targetParameters.SsasInstance)) `
            -SqlInstance ([string](& $read $targetParameters.SqlInstance))
    }
    $enter = @{
        TrackingScope = $scope
        OperationalOutputRoot = [string]$root
        EvidenceRoot = @($evidenceRoots)
        WorkflowType = $(if ($Specification.WorkflowType) { $Specification.WorkflowType } else { 'Operation' })
        RunId = [string]$runId
        ResumeAttempt = [bool](& $read $Specification.ResumeParameter)
        NodeType = $(if ($Specification.NodeType) { $Specification.NodeType } else { 'Auto' })
        Placement = $(if ($Specification.Placement) { $Specification.Placement } else { 'PackageAssessment' })
        OperationCode = $Specification.OperationCode
        Name = $Specification.Name
        Mandatory = $(if ($Specification.Contains('Mandatory')) { [bool]$Specification.Mandatory } else { $true })
        ServerId = [string](& $read $Specification.ServerIdParameter)
        InstanceId = [string](& $read $Specification.InstanceIdParameter)
        Target = $target
        SelfFor = $Command.Name
    }
    if ($Specification.AggregationMode) { $enter.AggregationMode = $Specification.AggregationMode }
    $operation = Enter-SsasHealthExecutionOperation @enter
    if ($null -eq $operation) {
        return $notHandled
    }

    $forward = @{}
    foreach ($key in $BoundParameters.Keys) {
        $forward[$key] = $BoundParameters[$key]
    }
    $null = $forward.Remove('OperationalOutputRoot')
    $forward['TrackingScope'] = $operation
    try {
        $output = @(& $Command @forward)
    }
    catch {
        $original = $_
        Write-SsasHealthExecutionFailure -Operation $operation -ErrorRecord $original
        throw $original
    }
    $reported = @($output | Where-Object { $null -ne $_ -and $null -ne $_.PSObject.Properties['Status'] } | Select-Object -Last 1)
    $status = $null
    $reason = $null
    if ($reported.Count -eq 1) {
        $reportedStatus = [string]$reported[0].Status
        if ($reportedStatus -in @('NotCollected', 'NotStarted', 'NotImported', 'NotCreated', 'NotSealed')) {
            $status = 'Skipped'
            $reason = 'NotConfirmed'
        }
        elseif (-not $Specification.IgnoreResultStatus) {
            $status = 'Succeeded'
            switch ($reportedStatus) {
                { $_ -in @('Succeeded', 'Partial', 'Failed') } { $status = $_ }
                'Complete' { Write-SsasHealthExecutionResult -Operation $operation -EvidenceCompleteness Complete }
                'Incomplete' { Write-SsasHealthExecutionResult -Operation $operation -EvidenceCompleteness Incomplete }
            }
        }
    }
    $complete = @{ Operation = $operation }
    if ($status) { $complete.Status = $status }
    if ($reason) { $complete.StatusReasonCode = $reason }
    Complete-SsasHealthExecutionOperation @complete
    [pscustomobject]@{ Handled = $true; Output = $output }
}
