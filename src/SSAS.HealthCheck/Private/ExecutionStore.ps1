# Execution tracking storage: access-controlled paths, append-only journal, atomic snapshot and event reducer.
# The journal is authoritative. execution.json is derived from it and may lag by at most the throttle interval.

$script:SsasHealthExecutionEventTypeList = @(
    'AttemptStarted', 'AttemptInterrupted', 'AttemptEnded', 'NodeCreated', 'NodeRunning', 'NodeProgress',
    'NodeEnded', 'JournalTailDiscarded', 'SnapshotRebuilt', 'JobCreated', 'JobStateChanged',
    'WorkflowStarted', 'WorkflowEnded', 'ActivityRetry', 'ActivityWarning', 'EventProcessed'
)
$script:SsasHealthExecutionMaxRecoveryEntries = 50

function Test-SsasHealthExecutionPathContained {
    # Lexical containment on normalized paths; callers separately reject reparse points.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Parent,
        [Parameter(Mandatory)]
        [string] $Child
    )

    $comparison = if ($IsWindows) { [System.StringComparison]::OrdinalIgnoreCase } else { [System.StringComparison]::Ordinal }
    $separators = [char[]]@([System.IO.Path]::DirectorySeparatorChar, [System.IO.Path]::AltDirectorySeparatorChar)
    $parentFull = (Get-SsasHealthFullPath -Path $Parent).TrimEnd($separators) + [System.IO.Path]::DirectorySeparatorChar
    $childFull = (Get-SsasHealthFullPath -Path $Child).TrimEnd($separators) + [System.IO.Path]::DirectorySeparatorChar
    $childFull.StartsWith($parentFull, $comparison)
}

function Protect-SsasHealthExecutionDirectory {
    # Directories created by tracking are limited to the current user, Administrators and SYSTEM on Windows.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Path
    )

    if (-not $IsWindows) {
        return
    }
    $security = [System.Security.AccessControl.DirectorySecurity]::new()
    $security.SetAccessRuleProtection($true, $false)
    $inheritance = [System.Security.AccessControl.InheritanceFlags]::ContainerInherit -bor
        [System.Security.AccessControl.InheritanceFlags]::ObjectInherit
    $identities = @(
        [System.Security.Principal.WindowsIdentity]::GetCurrent().User,
        [System.Security.Principal.SecurityIdentifier]::new([System.Security.Principal.WellKnownSidType]::BuiltinAdministratorsSid, $null),
        [System.Security.Principal.SecurityIdentifier]::new([System.Security.Principal.WellKnownSidType]::LocalSystemSid, $null)
    )
    foreach ($identity in $identities) {
        $security.AddAccessRule([System.Security.AccessControl.FileSystemAccessRule]::new(
                $identity,
                [System.Security.AccessControl.FileSystemRights]::FullControl,
                $inheritance,
                [System.Security.AccessControl.PropagationFlags]::None,
                [System.Security.AccessControl.AccessControlType]::Allow))
    }
    [System.IO.FileSystemAclExtensions]::SetAccessControl([System.IO.DirectoryInfo]::new($Path), $security)
}

function Resolve-SsasHealthExecutionStorePath {
    <#
    .SYNOPSIS
    Validates the operational output root and returns the per-workflow tracking paths.
    .DESCRIPTION
    The root must not be, or live inside, an evidence package, so tracking files
    (which contain real server names) can never be sealed into a manifest.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string] $OperationalOutputRoot,
        [Parameter(Mandatory)]
        [ValidatePattern('^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$')]
        [string] $WorkflowId,
        [string[]] $EvidenceRoot = @(),
        [switch] $ReadOnly
    )

    $root = Get-SsasHealthFullPath -Path $OperationalOutputRoot
    foreach ($evidencePath in @($EvidenceRoot | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })) {
        if (Test-SsasHealthExecutionPathContained -Parent $evidencePath -Child $root) {
            throw [System.ArgumentException]::new('OperationalOutputRoot must be outside the evidence package; execution tracking contains server identities.')
        }
    }
    foreach ($marker in @('package.json', 'manifest.json')) {
        if (Test-Path -LiteralPath (Join-Path $root $marker)) {
            throw [System.ArgumentException]::new('OperationalOutputRoot appears to be an evidence package and cannot hold execution tracking.')
        }
    }
    $directory = Join-Path $root $WorkflowId
    foreach ($candidate in @($root, $directory)) {
        if (Test-Path -LiteralPath $candidate) {
            $item = Get-Item -LiteralPath $candidate -ErrorAction Stop
            if ($item -isnot [System.IO.DirectoryInfo] -or $item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
                throw [System.IO.InvalidDataException]::new('Execution tracking paths must be non-link directories.')
            }
        }
        elseif (-not $ReadOnly) {
            $null = New-Item -ItemType Directory -Path $candidate -ErrorAction Stop
            Protect-SsasHealthExecutionDirectory -Path $candidate
        }
    }
    $paths = [pscustomobject]@{
        Root = $root
        Directory = $directory
        SnapshotPath = Join-Path $directory 'execution.json'
        JournalPath = Join-Path $directory 'execution-events.jsonl'
        LockPath = Join-Path $directory 'execution.lock'
    }
    foreach ($filePath in @($paths.SnapshotPath, $paths.JournalPath, $paths.LockPath)) {
        if (Test-Path -LiteralPath $filePath) {
            $item = Get-Item -LiteralPath $filePath -ErrorAction Stop
            if ($item -isnot [System.IO.FileInfo] -or $item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
                throw [System.IO.InvalidDataException]::new('Execution tracking files must be regular non-link files.')
            }
        }
    }
    $paths
}

function Initialize-SsasHealthExecutionState {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $WorkflowId
    )

    @{
        WorkflowId = $WorkflowId
        WorkflowType = $null
        RunId = $null
        ExecutionHost = $null
        CreatedAtUtc = $null
        LastUpdatedAtUtc = $null
        LastSequence = [long]0
        Job = $null
        Attempts = [System.Collections.Generic.List[hashtable]]::new()
        Recovery = [System.Collections.Generic.List[object]]::new()
        ProcessedEventIds = @{}
    }
}

function Compress-SsasHealthExecutionAttempt {
    # Earlier attempts keep workflow, server and action nodes; deeper detail stays only in the journal.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [hashtable] $Attempt
    )

    $removed = @($Attempt.Nodes.Values | Where-Object { $_.NodeType -in @('Activity', 'Subactivity') } | ForEach-Object { $_.NodeId })
    foreach ($nodeId in $removed) {
        $null = $Attempt.Nodes.Remove($nodeId)
    }
    foreach ($node in $Attempt.Nodes.Values) {
        $node.ChildIds = [System.Collections.Generic.List[string]]::new([string[]]@($node.ChildIds | Where-Object { $_ -notin $removed }))
    }
    $Attempt.Detail = 'Compacted'
}

function Assert-SsasHealthExecutionRecord {
    # Strict envelope validation; any violation in the journal is corruption, never tolerated.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Record,
        [Parameter(Mandatory)]
        [long] $ExpectedSequence,
        [Parameter(Mandatory)]
        [string] $WorkflowId
    )

    if ($Record -isnot [System.Collections.IDictionary]) {
        throw [System.IO.InvalidDataException]::new("Execution journal record $ExpectedSequence is not an object.")
    }
    foreach ($key in @('SchemaVersion', 'Sequence', 'TimestampUtc', 'WorkflowId', 'AttemptId', 'EventType', 'NodeId', 'Data')) {
        if (-not $Record.Contains($key)) {
            throw [System.IO.InvalidDataException]::new("Execution journal record $ExpectedSequence is missing '$key'.")
        }
    }
    if ([string]$Record.SchemaVersion -cne $script:SsasHealthExecutionSchemaVersion) {
        throw [System.IO.InvalidDataException]::new("Execution journal record $ExpectedSequence has an unsupported schema version.")
    }
    if (($Record.Sequence -isnot [int] -and $Record.Sequence -isnot [long]) -or [long]$Record.Sequence -ne $ExpectedSequence) {
        throw [System.IO.InvalidDataException]::new("Execution journal sequence is not contiguous at record $ExpectedSequence.")
    }
    if ([string]$Record.WorkflowId -cne $WorkflowId) {
        throw [System.IO.InvalidDataException]::new("Execution journal record $ExpectedSequence belongs to a different workflow.")
    }
    if ([string]$Record.AttemptId -cnotmatch '^at-[0-9a-f]{12}$' -or
        [string]$Record.EventType -cnotin $script:SsasHealthExecutionEventTypeList -or
        ($null -ne $Record.NodeId -and [string]$Record.NodeId -cnotmatch '^n-[0-9]{5}$') -or
        $Record.Data -isnot [System.Collections.IDictionary]) {
        throw [System.IO.InvalidDataException]::new("Execution journal record $ExpectedSequence has an invalid envelope.")
    }
    $null = ConvertTo-SsasHealthExecutionTimestamp -Value $Record.TimestampUtc
    foreach ($optional in @('JobId', 'EventId', 'CorrelationId', 'Severity', 'Outcome')) {
        if ($Record.Contains($optional) -and $null -eq $Record[$optional]) {
            throw [System.IO.InvalidDataException]::new("Execution journal record $ExpectedSequence has a null '$optional'.")
        }
    }
}

function Read-SsasHealthExecutionJournal {
    # Parse the whole journal without modifying it; an unterminated final record is reported, not accepted.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Path,
        [Parameter(Mandatory)]
        [string] $WorkflowId
    )

    # A live writer holds the journal open for writing, so read with shared access and never lock it.
    $readStream = [System.IO.File]::Open($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
    try {
        $bytes = [byte[]]::new([int]$readStream.Length)
        $offset = 0
        while ($offset -lt $bytes.Length) {
            $count = $readStream.Read($bytes, $offset, $bytes.Length - $offset)
            if ($count -le 0) { break }
            $offset += $count
        }
        if ($offset -lt $bytes.Length) {
            [System.Array]::Resize([ref]$bytes, $offset)
        }
    }
    finally {
        $readStream.Dispose()
    }
    $records = [System.Collections.Generic.List[hashtable]]::new()
    $offset = 0
    $tail = $null
    $encoding = [System.Text.UTF8Encoding]::new($false, $true)
    while ($offset -lt $bytes.Length) {
        $newline = [Array]::IndexOf($bytes, [byte]10, $offset)
        if ($newline -lt 0) {
            $tail = [byte[]]$bytes[$offset..($bytes.Length - 1)]
            break
        }
        $sequence = [long]$records.Count + 1
        try {
            $line = $encoding.GetString($bytes, $offset, $newline - $offset)
            $record = ConvertFrom-Json -InputObject $line -AsHashtable -Depth 20 -ErrorAction Stop
        }
        catch {
            throw [System.IO.InvalidDataException]::new("Execution journal record $sequence is corrupt and is not the final record.", $_.Exception)
        }
        Assert-SsasHealthExecutionRecord -Record $record -ExpectedSequence $sequence -WorkflowId $WorkflowId
        $records.Add($record)
        $offset = $newline + 1
    }
    [pscustomobject]@{
        Records = $records
        ValidLength = [long]$offset
        TailBytes = $tail
    }
}

function Invoke-SsasHealthExecutionReducer {
    # The only code that mutates execution state, for both live events and journal replay.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [hashtable] $State,
        [Parameter(Mandatory)]
        [System.Collections.IDictionary] $Record
    )

    $invalid = { param([string] $Text) throw [System.IO.InvalidDataException]::new("Execution journal record $($Record.Sequence) is inconsistent: $Text") }
    $timestamp = ConvertTo-SsasHealthExecutionTimestamp -Value $Record.TimestampUtc
    $data = $Record.Data
    $type = [string]$Record.EventType
    $attemptId = [string]$Record.AttemptId
    $attempt = $null
    foreach ($candidate in $State.Attempts) {
        if ($candidate.AttemptId -ceq $attemptId) { $attempt = $candidate }
    }
    if ($type -ne 'AttemptStarted' -and $type -notin @('JournalTailDiscarded', 'SnapshotRebuilt') -and $null -eq $attempt) {
        & $invalid 'unknown attempt.'
    }
    $node = $null
    if ($null -ne $Record.NodeId -and $null -ne $attempt) {
        if (-not $attempt.Nodes.TryGetValue([string]$Record.NodeId, [ref]$node) -and $type -ne 'NodeCreated') {
            & $invalid 'unknown node.'
        }
    }

    switch ($type) {
        'JobCreated' {
            $guid = [guid]::Empty
            if ($null -ne $State.Job -or $null -ne $Record.NodeId -or
                -not $data.Contains('JobId') -or -not $data.Contains('JobGuid') -or
                [string]$data.JobId -cnotmatch '^SSASHC-[0-9]{8}-[0-9]{4,}$' -or
                -not [guid]::TryParseExact([string]$data.JobGuid, 'D', [ref]$guid) -or $guid -eq [guid]::Empty -or
                -not $State.WorkflowId.StartsWith("$($data.JobId).", [StringComparison]::Ordinal)) {
                & $invalid 'invalid job identity or duplicate job.'
            }
            $status = if ($data.Contains('InitialStatus')) { [string]$data.InitialStatus } else { 'Queued' }
            if ($status -cnotin @('Created', 'Queued')) { & $invalid 'invalid initial job state.' }
            $metadata = if ($data.Contains('Metadata')) { $data.Metadata } else { @{} }
            if ($metadata -isnot [System.Collections.IDictionary]) { & $invalid 'invalid job metadata.' }
            $State.Job = [ordered]@{
                SchemaVersion = $(if ($metadata.Count -gt 0) { '2.0.0' } else { '1.0.0' })
                JobId = [string]$data.JobId; JobGuid = $guid.ToString('D')
                JobName = if ($metadata.JobName) { [string]$metadata.JobName } else { [string]$data.JobId }
                JobType = if ($metadata.JobType) { [string]$metadata.JobType } else { 'Operation' }
                JobDefinitionVersion = if ($metadata.JobDefinitionVersion) { [string]$metadata.JobDefinitionVersion } else { '1.0.0' }
                JobStatus = $status; State = $status
                WorkflowId = $State.WorkflowId; WorkflowReferences = [string[]]@(
                    if ($metadata.WorkflowReferences) { $metadata.WorkflowReferences } else { $State.WorkflowId }
                )
                CreatedAtUtc = $timestamp; StartedAtUtc = $null; CompletedAtUtc = $null
                RequestedBy = [string]$metadata.RequestedBy
                ExecutionContext = if ($metadata.ExecutionContext -is [System.Collections.IDictionary]) { $metadata.ExecutionContext } else { @{} }
                ConfigurationReference = [string]$metadata.ConfigurationReference
                CorrelationId = if ($metadata.CorrelationId) { [string]$metadata.CorrelationId } else { $guid.ToString('D') }
                ParentJobId = $metadata.ParentJobId
                LastUpdatedAtUtc = $timestamp; LastEventSequence = [long]$Record.Sequence
            }
        }
        'JobStateChanged' {
            $job = $State.Job
            $next = [string]$data.State
            $from = if ($job -and $job.JobStatus) { [string]$job.JobStatus } elseif ($job) { [string]$job.State } else { $null }
            if ($null -eq $job -or $null -ne $Record.NodeId -or $data.Count -ne 2 -or
                -not $data.Contains('State') -or -not $data.Contains('Recovery') -or $data.Recovery -isnot [bool] -or
                -not $script:SsasHealthJobTransitionMap.ContainsKey($from) -or
                $next -cnotin @($script:SsasHealthJobTransitionMap[$from])) {
                & $invalid 'job state transition is not allowed.'
            }
            $previousAttempt = if ($State.Attempts.Count -gt 1) { $State.Attempts[$State.Attempts.Count - 2] } else { $null }
            $isResumeRecovery = $from -cin @('Interrupted', 'Failed') -and $next -ceq 'Running'
            $isInterruptionRecovery = $next -ceq 'Interrupted'
            if (($isInterruptionRecovery -and (-not $data.Recovery -or $null -eq $previousAttempt -or
                        $previousAttempt.Status -cne 'Interrupted' -or $null -ne $attempt.RootNodeId)) -or
                ($data.Recovery -and -not $isResumeRecovery -and -not $isInterruptionRecovery) -or
                (-not $data.Recovery -and $isResumeRecovery)) {
                & $invalid 'job recovery transition is invalid.'
            }
            if ($next -cin @('Completed', 'CompletedWithWarnings')) {
                $root = if ($null -ne $attempt.RootNodeId) { $attempt.Nodes[[string]$attempt.RootNodeId] } else { $null }
                if ($null -eq $root -or $root.Status -cnotin @('Succeeded', 'Partial') -or
                    @($attempt.Nodes.Values | Where-Object { $_.Mandatory -and $_.Status -in @('Pending', 'Running') }).Count -gt 0 -or
                    ($next -ceq 'Completed' -and $root.Status -cne 'Succeeded')) {
                    & $invalid 'job success requires a finished successful workflow and mandatory children.'
                }
            }
            $job.State = $next
            $job.JobStatus = $next
            if ($next -ceq 'Running' -and $null -eq $job.StartedAtUtc) { $job.StartedAtUtc = $timestamp }
            if ($next -cin @('Completed', 'CompletedWithWarnings', 'Failed', 'Cancelled')) { $job.CompletedAtUtc = $timestamp }
            $job.LastUpdatedAtUtc = $timestamp
            $job.LastEventSequence = [long]$Record.Sequence
        }
        'AttemptStarted' {
            if ($State.Job -and $State.Job.WorkflowReferences) {
                # Job execution keeps all attempts so failed/resumable activity decisions stay auditable.
            }
            $last = if ($State.Attempts.Count -gt 0) { $State.Attempts[$State.Attempts.Count - 1] } else { $null }
            if ($null -ne $last -and $last.Status -in @('Running')) { & $invalid 'previous attempt is unfinished.' }
            if ([int]$data.AttemptNumber -ne $State.Attempts.Count + 1) { & $invalid 'attempt number is not sequential.' }
            if ([string]$data.Reason -cnotin @('Initial', 'Resume', 'Retry') -or
                [string]$data.WorkflowType -cnotin @('Estate', 'Direct', 'Offline', 'Operation')) {
                & $invalid 'attempt reason or workflow type is invalid.'
            }
            if ($null -ne $last -and [string]$data.PreviousAttemptId -cne $last.AttemptId) { & $invalid 'previous attempt link is wrong.' }
            if ($null -eq $last -and $null -ne $data.PreviousAttemptId) { & $invalid 'first attempt cannot reference a previous attempt.' }
            foreach ($earlier in $State.Attempts) {
                if (-not $State.Job -and $earlier.Detail -ne 'Compacted') { Compress-SsasHealthExecutionAttempt -Attempt $earlier }
            }
            if ($null -eq $State.CreatedAtUtc) {
                $State.CreatedAtUtc = $timestamp
                $State.WorkflowType = [string]$data.WorkflowType
                $State.RunId = $data.RunId
                $State.ExecutionHost = $data.ExecutionHost
            }
            $State.Attempts.Add(@{
                    AttemptId = $attemptId
                    AttemptNumber = [int]$data.AttemptNumber
                    Reason = [string]$data.Reason
                    PreviousAttemptId = $data.PreviousAttemptId
                    StartedAtUtc = $timestamp
                    EndedAtUtc = $null
                    Status = 'Running'
                    Detail = 'Complete'
                    RootNodeId = $null
                    Nodes = [System.Collections.Generic.Dictionary[string, hashtable]]::new()
                    NextOrdinal = 1
                    LastEventAtUtc = $timestamp
                })
        }
        'NodeCreated' {
            if ($attempt.Status -ne 'Running') { & $invalid 'node created in a finished attempt.' }
            $spec = $data.Node
            $expectedId = 'n-{0:d5}' -f $attempt.NextOrdinal
            if ([string]$Record.NodeId -cne $expectedId -or $attempt.Nodes.ContainsKey($expectedId)) { & $invalid 'node id is not sequential.' }
            if ([string]$spec.NodeType -cnotin $script:SsasHealthExecutionNodeTypeList -or
                [string]$data.Status -cnotin @('Pending', 'Running')) {
                & $invalid 'node type or initial status is invalid.'
            }
            $parent = $null
            if ($null -eq $spec.ParentNodeId) {
                if ($spec.NodeType -ne 'Workflow' -or $null -ne $attempt.RootNodeId) { & $invalid 'only one workflow root is allowed.' }
            }
            else {
                if (-not $attempt.Nodes.TryGetValue([string]$spec.ParentNodeId, [ref]$parent)) { & $invalid 'parent node is unknown.' }
                if ($spec.NodeType -notin @($script:SsasHealthExecutionChildTypeMap[$parent.NodeType])) { & $invalid 'node type violates the hierarchy.' }
                if ($parent.Status -notin @('Pending', 'Running')) { & $invalid 'parent node is already finished.' }
            }
            $created = @{
                SchemaVersion = $script:SsasHealthExecutionSchemaVersion
                WorkflowId = [string]$Record.WorkflowId
                AttemptId = $attemptId
                NodeId = $expectedId
                ParentNodeId = $spec.ParentNodeId
                NodeType = [string]$spec.NodeType
                OperationCode = [string]$spec.OperationCode
                ActivityName = [string]$spec.ActivityName
                Ordinal = $attempt.NextOrdinal
                RunId = $spec.RunId
                ServerId = $spec.ServerId
                InstanceId = $spec.InstanceId
                ExecutionHost = $spec.ExecutionHost
                Target = $spec.Target
                StartedAtUtc = if ($data.Status -eq 'Running') { $timestamp } else { $null }
                EndedAtUtc = $null
                LastUpdatedAtUtc = $timestamp
                DurationMs = $null
                Status = [string]$data.Status
                Mandatory = [bool]$spec.Mandatory
                AggregationMode = [string]$spec.AggregationMode
                Progress = $null
                Failure = $null
                StatusReasonCode = $null
                Association = $spec.Association
                EvidenceCompleteness = $null
                HealthTriage = $null
                ChildIds = [System.Collections.Generic.List[string]]::new()
            }
            $attempt.Nodes[$expectedId] = $created
            if ($null -ne $parent) { $parent.ChildIds.Add($expectedId) } else { $attempt.RootNodeId = $expectedId }
            $attempt.NextOrdinal++
        }
        'NodeRunning' {
            if (-not (Test-SsasHealthExecutionTransition -From $node.Status -To 'Running')) { & $invalid 'node cannot start from its current status.' }
            $node.Status = 'Running'
            $node.StartedAtUtc = $timestamp
            $node.LastUpdatedAtUtc = $timestamp
        }
        'NodeProgress' {
            if ($node.Status -ne 'Running') { & $invalid 'progress recorded for a node that is not running.' }
            $total = if ($null -ne $data.Total) { [long]$data.Total } else { $null }
            $node.Progress = ConvertTo-SsasHealthExecutionProgress -Completed ([long]$data.Completed) -Total $total -Unit ([string]$data.Unit)
            $node.LastUpdatedAtUtc = $timestamp
        }
        'NodeEnded' {
            $status = [string]$data.Status
            if (-not (Test-SsasHealthExecutionTransition -From $node.Status -To $status)) { & $invalid 'node status transition is not allowed.' }
            if ($status -eq 'Failed' -and $null -eq $data.Failure) { & $invalid 'a failed node must carry a failure.' }
            if ($status -eq 'Interrupted') { & $invalid 'interruption is recorded only by recovery.' }
            $node.Status = $status
            $node.EndedAtUtc = $timestamp
            $node.LastUpdatedAtUtc = $timestamp
            $node.DurationMs = if ($null -ne $data.DurationMs) { [long]$data.DurationMs } else { $null }
            $node.Failure = $data.Failure
            $node.StatusReasonCode = $data.StatusReasonCode
            $node.EvidenceCompleteness = $data.EvidenceCompleteness
            $node.HealthTriage = $data.HealthTriage
        }
        'AttemptEnded' {
            $root = if ($attempt.RootNodeId) { $attempt.Nodes[[string]$attempt.RootNodeId] } else { $null }
            if ($attempt.Status -ne 'Running' -or ($null -eq $root -and [string]$data.Status -cne 'Skipped') -or
                ($null -ne $root -and $root.Status -in @('Pending', 'Running'))) { & $invalid 'attempt ended before its workflow node finished.' }
            if ($null -ne $root -and [string]$data.Status -cne $root.Status) { & $invalid 'attempt status differs from its workflow node.' }
            $attempt.Status = if ($null -ne $root) { $root.Status } else { 'Skipped' }
            $attempt.EndedAtUtc = $timestamp
        }
        'AttemptInterrupted' {
            if ($attempt.Status -ne 'Running') { & $invalid 'only a running attempt can be interrupted.' }
            foreach ($open in @($attempt.Nodes.Values | Where-Object { $_.Status -in @('Pending', 'Running') })) {
                $open.Status = 'Interrupted'
                $open.StatusReasonCode = 'ProcessTerminated'
            }
            $attempt.Status = 'Interrupted'
            if ($null -ne $State.Job -and [string]$State.Job.JobStatus -notin @('Completed', 'CompletedWithWarnings', 'Failed', 'Cancelled')) {
                $State.Job.JobStatus = 'Interrupted'
                $State.Job.State = 'Interrupted'
                $State.Job.LastUpdatedAtUtc = $timestamp
                $State.Job.LastEventSequence = [long]$Record.Sequence
            }
            $State.Recovery.Add([ordered]@{
                    Sequence = [long]$Record.Sequence
                    TimestampUtc = $timestamp
                    Kind = 'AttemptInterrupted'
                    AttemptId = $attemptId
                    DiscardedByteCount = $null
                    Reason = 'NoEndRecordedForAttempt'
                })
        }
        'JournalTailDiscarded' {
            $State.Recovery.Add([ordered]@{
                    Sequence = [long]$Record.Sequence
                    TimestampUtc = $timestamp
                    Kind = 'JournalTailDiscarded'
                    AttemptId = $null
                    DiscardedByteCount = [long]$data.DiscardedByteCount
                    Reason = 'IncompleteFinalRecord'
                })
        }
        'SnapshotRebuilt' {
            $State.Recovery.Add([ordered]@{
                    Sequence = [long]$Record.Sequence
                    TimestampUtc = $timestamp
                    Kind = 'SnapshotRebuilt'
                    AttemptId = $null
                    DiscardedByteCount = $null
                    Reason = [string]$data.Reason
                })
        }
        'EventProcessed' {
                if (-not $data.SourceEventId -or -not $data.Handler) { & $invalid 'event deduplication metadata is invalid.' }
                if (-not $State.ContainsKey('ProcessedEventIds')) { $State.ProcessedEventIds = @{} }
                if (-not $State.ProcessedEventIds.ContainsKey([string]$data.SourceEventId)) {
                    $State.ProcessedEventIds[[string]$data.SourceEventId] = [string]$data.Handler
                }
        }
        { $_ -in @('WorkflowStarted', 'WorkflowEnded', 'ActivityRetry', 'ActivityWarning') } { }
    }
    if ($null -ne $attempt) { $attempt.LastEventAtUtc = $timestamp }
    while ($State.Recovery.Count -gt $script:SsasHealthExecutionMaxRecoveryEntries) { $State.Recovery.RemoveAt(0) }
    $State.LastSequence = [long]$Record.Sequence
    $State.LastUpdatedAtUtc = $timestamp
}

function ConvertTo-SsasHealthExecutionNodeTree {
    # Nest flat nodes into the hierarchical document form; live durations apply only to running nodes.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [hashtable] $Attempt,
        [Parameter(Mandatory)]
        [string] $NodeId,
        [hashtable] $LiveDuration = @{}
    )

    $node = $Attempt.Nodes[$NodeId]
    $duration = $node.DurationMs
    if ($node.Status -eq 'Running' -and $LiveDuration.ContainsKey($NodeId)) {
        $duration = [long]$LiveDuration[$NodeId]
    }
    [ordered]@{
        SchemaVersion = $node.SchemaVersion
        WorkflowId = $node.WorkflowId
        AttemptId = $node.AttemptId
        NodeId = $node.NodeId
        ParentNodeId = $node.ParentNodeId
        NodeType = $node.NodeType
        OperationCode = $node.OperationCode
        ActivityName = $node.ActivityName
        Ordinal = $node.Ordinal
        RunId = $node.RunId
        ServerId = $node.ServerId
        InstanceId = $node.InstanceId
        ExecutionHost = $node.ExecutionHost
        Target = $node.Target
        StartedAtUtc = $node.StartedAtUtc
        EndedAtUtc = $node.EndedAtUtc
        LastUpdatedAtUtc = $node.LastUpdatedAtUtc
        DurationMs = $duration
        Status = $node.Status
        Mandatory = $node.Mandatory
        AggregationMode = $node.AggregationMode
        Progress = $node.Progress
        Failure = $node.Failure
        StatusReasonCode = $node.StatusReasonCode
        Association = $node.Association
        EvidenceCompleteness = $node.EvidenceCompleteness
        HealthTriage = $node.HealthTriage
        Children = @($node.ChildIds | ForEach-Object {
                ConvertTo-SsasHealthExecutionNodeTree -Attempt $Attempt -NodeId $_ -LiveDuration $LiveDuration
            })
    }
}

function ConvertTo-SsasHealthExecutionSnapshot {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [hashtable] $State,
        [hashtable] $LiveDuration = @{}
    )

    $attempts = foreach ($attempt in $State.Attempts) {
        [ordered]@{
            AttemptId = $attempt.AttemptId
            AttemptNumber = $attempt.AttemptNumber
            Reason = $attempt.Reason
            PreviousAttemptId = $attempt.PreviousAttemptId
            StartedAtUtc = $attempt.StartedAtUtc
            EndedAtUtc = $attempt.EndedAtUtc
            LastEventAtUtc = $attempt.LastEventAtUtc
            Status = $attempt.Status
            Detail = $attempt.Detail
            Root = if ($null -ne $attempt.RootNodeId) {
                ConvertTo-SsasHealthExecutionNodeTree -Attempt $attempt -NodeId $attempt.RootNodeId -LiveDuration $LiveDuration
            }
            else {
                $null
            }
        }
    }
    $current = if ($State.Attempts.Count -gt 0) { $State.Attempts[$State.Attempts.Count - 1] } else { $null }
    [ordered]@{
        SchemaVersion = $script:SsasHealthExecutionSchemaVersion
        WorkflowId = $State.WorkflowId
        WorkflowType = $State.WorkflowType
        RunId = $State.RunId
        ExecutionHost = $State.ExecutionHost
        CreatedAtUtc = $State.CreatedAtUtc
        LastUpdatedAtUtc = $State.LastUpdatedAtUtc
        LastEventSequence = $State.LastSequence
        CurrentAttemptId = if ($null -ne $current) { $current.AttemptId } else { $null }
        Status = if ($null -ne $current) { $current.Status } else { 'Pending' }
        Attempts = @($attempts)
        Recovery = @($State.Recovery.ToArray())
    }
}

function ConvertTo-SsasHealthExecutionShareable {
    # Replace every identity-bearing field with a stable opaque alias so the copy can leave the operator's host.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [System.Collections.IDictionary] $Document
    )

    $serverIds = [System.Collections.Generic.SortedSet[string]]::new([System.StringComparer]::Ordinal)
    $collect = {
        param([System.Collections.IDictionary] $Node)
        if ($null -ne $Node.ServerId) { $null = $serverIds.Add([string]$Node.ServerId) }
        foreach ($child in @($Node.Children)) { & $collect $child }
    }
    foreach ($attempt in @($Document.Attempts)) {
        if ($null -ne $attempt.Root) { & $collect $attempt.Root }
    }
    $aliases = @{}
    $index = 1
    foreach ($serverId in $serverIds) {
        $aliases[$serverId] = 'server-{0:d4}' -f $index++
    }
    $rewrite = {
        param([System.Collections.IDictionary] $Node)
        if ($null -ne $Node.ServerId) { $Node.ServerId = $aliases[[string]$Node.ServerId] }
        if ($Node.OperationCode -ceq 'Collect.DeepDive') { $Node.ActivityName = 'Orchestrate Deep Dive captures' }
        if ($null -ne $Node.ExecutionHost) { $Node.ExecutionHost = 'execution-host' }
        $Node.Target = $null
        foreach ($child in @($Node.Children)) { & $rewrite $child }
    }
    foreach ($attempt in @($Document.Attempts)) {
        if ($null -ne $attempt.Root) { & $rewrite $attempt.Root }
    }
    if ($null -ne $Document.ExecutionHost) { $Document.ExecutionHost = 'execution-host' }
    $Document
}

function Write-SsasHealthExecutionSnapshot {
    # Replace execution.json atomically; a failed write or failed validation keeps the previous snapshot.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Path,
        [Parameter(Mandatory)]
        [System.Collections.IDictionary] $Document,
        [switch] $Validate
    )

    $schemaPath = Join-Path $PSScriptRoot '../../../schemas/raw/execution.schema.json'
    $temporaryPath = "$Path.$([guid]::NewGuid().ToString('N')).tmp"
    try {
        Write-SsasHealthJson -InputObject $Document -Path $temporaryPath
        if ($Validate -and -not (Test-Json -LiteralPath $temporaryPath -SchemaFile $schemaPath -ErrorAction Stop)) {
            throw [System.IO.InvalidDataException]::new('Execution snapshot does not match its schema.')
        }
        for ($attempt = 1; $attempt -le 5; $attempt++) {
            try {
                [System.IO.File]::Move($temporaryPath, $Path, $true)
                break
            }
            catch [System.IO.IOException] {
                # A concurrent reader can briefly block replacement on Windows.
                if ($attempt -eq 5) { throw }
                Start-Sleep -Milliseconds 100
            }
        }
    }
    finally {
        if (Test-Path -LiteralPath $temporaryPath -PathType Leaf) {
            Remove-Item -LiteralPath $temporaryPath -Force -ErrorAction Stop
        }
    }
}
