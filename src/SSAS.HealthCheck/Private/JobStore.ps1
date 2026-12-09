function Assert-SsasHealthJobPath {
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string] $Path)

    $current = [System.IO.Path]::GetFullPath($Path)
    while (-not [string]::IsNullOrEmpty($current)) {
        if (Test-Path -LiteralPath $current) {
            $item = Get-Item -LiteralPath $current -Force -ErrorAction Stop
            if ($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
                throw [System.IO.InvalidDataException]::new('Job storage paths cannot traverse links.')
            }
        }
        $parent = [System.IO.Directory]::GetParent($current)
        if ($null -eq $parent) { break }
        $current = $parent.FullName
    }
}

function Open-SsasHealthJobStoreLock {
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string] $Directory)

    $lockPath = Join-Path $Directory 'allocation.lock'
    Assert-SsasHealthJobPath -Path $lockPath
    $timer = [System.Diagnostics.Stopwatch]::StartNew()
    while ($true) {
        try {
            return [System.IO.File]::Open($lockPath, [System.IO.FileMode]::OpenOrCreate, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
        }
        catch [System.IO.IOException] {
            if ($_.Exception.GetBaseException().HResult -notin @(-2147024864, -2147024863, 11) -or $timer.Elapsed.TotalSeconds -ge 60) { throw }
            Start-Sleep -Milliseconds 20
        }
    }
}

function Initialize-SsasHealthJob {
    <#
    .SYNOPSIS
    Allocates a job and opens its first workflow journal.
    .DESCRIPTION
    This internal opt-in primitive does not alter existing workflow entry points.
    The caller owns the returned execution context and must close it.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $OperationalOutputRoot,
        [Parameter(Mandatory)]
        [ValidatePattern('\A[A-Za-z][A-Za-z0-9_.-]{0,63}\z')]
        [string] $WorkflowName,
        [Parameter(Mandatory)]
        [ValidateSet('Estate', 'Direct', 'Offline', 'Operation')]
        [string] $WorkflowType,
        [string[]] $EvidenceRoot = @(),
        [ValidateNotNullOrEmpty()]
        [string] $JobName,
        [string] $RequestedBy,
        [ValidatePattern('^[A-Za-z0-9-]{36}$')]
        [string] $CorrelationId,
        [ValidatePattern('^SSASHC-[0-9]{8}-[0-9]{4,}$')]
        [string] $ParentJobId,
        [string[]] $WorkflowNames = @()
    )

    $paths = Resolve-SsasHealthExecutionStorePath -OperationalOutputRoot $OperationalOutputRoot -WorkflowId 'jobs' -EvidenceRoot $EvidenceRoot -ReadOnly
    Assert-SsasHealthJobPath -Path $paths.Directory
    foreach ($directory in @($paths.Root, $paths.Directory)) {
        if (-not (Test-Path -LiteralPath $directory)) {
            $null = [System.IO.Directory]::CreateDirectory($directory)
            Protect-SsasHealthExecutionDirectory -Path $directory
        }
        $item = Get-Item -LiteralPath $directory -ErrorAction Stop
        if ($item -isnot [System.IO.DirectoryInfo] -or $item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
            throw [System.IO.InvalidDataException]::new('Job storage paths must be non-link directories.')
        }
    }

    $day = [DateTime]::UtcNow.ToString('yyyyMMdd', [Globalization.CultureInfo]::InvariantCulture)
    $lock = Open-SsasHealthJobStoreLock -Directory $paths.Directory
    $context = $null
    try {
        $index = Join-Path $paths.Directory 'index.jsonl'
        Assert-SsasHealthJobPath -Path $index
        if (-not (Test-Path -LiteralPath $index) -and @(Get-ChildItem -LiteralPath $paths.Directory -Force -Directory -Filter 'SSASHC-*' -ErrorAction Stop).Count -gt 0) {
            throw [System.IO.InvalidDataException]::new('Job index is missing. Run Get-SsasHealthJob -List -Rebuild before allocating another job.')
        }
        $counterPath = Join-Path $paths.Directory "counter-$day.txt"
        $counter = [long]0
        if (Test-Path -LiteralPath $counterPath) {
            $item = Get-Item -LiteralPath $counterPath -Force -ErrorAction Stop
            if ($item -isnot [System.IO.FileInfo] -or $item.Attributes -band [System.IO.FileAttributes]::ReparsePoint -or
                -not [long]::TryParse([System.IO.File]::ReadAllText($counterPath), [ref]$counter) -or $counter -lt 1) {
                throw [System.IO.InvalidDataException]::new('Job allocation counter is invalid.')
            }
        }
        do {
            if ($counter -eq [long]::MaxValue) { throw [System.InvalidOperationException]::new('Job allocation counter is exhausted.') }
            $counter++
            $jobId = 'SSASHC-{0}-{1:d4}' -f $day, $counter
            $jobDirectory = Join-Path $paths.Directory $jobId
        } while (Test-Path -LiteralPath $jobDirectory)

        $temporaryPath = "$counterPath.$([guid]::NewGuid().ToString('N')).tmp"
        try {
            [System.IO.File]::WriteAllText($temporaryPath, $counter.ToString([Globalization.CultureInfo]::InvariantCulture), [System.Text.UTF8Encoding]::new($false))
            [System.IO.File]::Move($temporaryPath, $counterPath, $true)
        }
        finally {
            if (Test-Path -LiteralPath $temporaryPath) { Remove-Item -LiteralPath $temporaryPath -Force -ErrorAction Stop }
        }
        $null = [System.IO.Directory]::CreateDirectory($jobDirectory)
        Protect-SsasHealthExecutionDirectory -Path $jobDirectory
        $workflowId = "$jobId.$WorkflowName"
        $context = Open-SsasHealthExecutionContext -OperationalOutputRoot $jobDirectory -WorkflowId $workflowId -WorkflowType $WorkflowType -EvidenceRoot $EvidenceRoot
        $attempt = Get-SsasHealthExecutionCurrentAttempt -Context $context
        $metadata = $null
        if ($JobName) {
            $metadata = [ordered]@{
                JobName = $JobName; JobType = $WorkflowType; JobDefinitionVersion = '1.0.0'
                RequestedBy = if ($RequestedBy) { $RequestedBy } else { '' }
                ExecutionContext = [ordered]@{ Host = [System.Environment]::MachineName }
                ConfigurationReference = 'request.json'
                CorrelationId = if ($CorrelationId) { $CorrelationId } else { [guid]::NewGuid().ToString('D') }
                ParentJobId = if ($ParentJobId) { $ParentJobId } else { $null }
                WorkflowReferences = @(if (@($WorkflowNames).Count -gt 0) { @($WorkflowNames | ForEach-Object { "$jobId.$_" }) } else { "$jobId.$WorkflowName" })
            }
        }
        $jobData = [ordered]@{ JobId = $jobId; JobGuid = [guid]::NewGuid().ToString('D') }
        if ($null -ne $metadata) { $jobData.InitialStatus = 'Created'; $jobData.Metadata = $metadata }
        $null = Write-SsasHealthExecutionEvent -Context $context -EventType JobCreated -AttemptId $attempt.AttemptId -NodeId $null -Durable -Data $jobData
        Save-SsasHealthJobSnapshot -Context $context
        [System.IO.File]::AppendAllText($index, ('"{0}"' -f $jobId) + "`n", [System.Text.UTF8Encoding]::new($false))
        $context
    }
    catch {
        if ($null -ne $context) {
            $context.JournalStream.Dispose()
            $context.LockStream.Dispose()
            $context.Closed = $true
        }
        throw
    }
    finally { $lock.Dispose() }
}

function Save-SsasHealthJobSnapshot {
    [CmdletBinding()]
    param([Parameter(Mandatory)] [object] $Context)

    $path = Join-Path $Context.Paths.Root 'job.json'
    Assert-SsasHealthJobPath -Path $path
    $temporaryPath = "$path.$([guid]::NewGuid().ToString('N')).tmp"
    try {
        Write-SsasHealthJson -InputObject $Context.State.Job -Path $temporaryPath
        $schema = Join-Path $PSScriptRoot '../../../schemas/raw/job.schema.json'
        if (-not (Test-Json -LiteralPath $temporaryPath -SchemaFile $schema -ErrorAction Stop)) {
            throw [System.IO.InvalidDataException]::new('Job snapshot does not match its schema.')
        }
        [System.IO.File]::Move($temporaryPath, $path, $true)
    }
    finally {
        if (Test-Path -LiteralPath $temporaryPath) { Remove-Item -LiteralPath $temporaryPath -Force -ErrorAction Stop }
    }
}

function Write-SsasHealthJobTransition {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [object] $Context,
        [Parameter(Mandatory)] [string] $State,
        [switch] $Recovery
    )

    $attempt = Get-SsasHealthExecutionCurrentAttempt -Context $Context
    $null = Write-SsasHealthExecutionEvent -Context $Context -EventType JobStateChanged -AttemptId $attempt.AttemptId -NodeId $null -Durable `
        -Data ([ordered]@{ State = $State; Recovery = [bool]$Recovery })
    try {
        Save-SsasHealthJobSnapshot -Context $Context
    }
    catch {
        $Context.Faulted = $_.Exception
        throw (ConvertTo-SsasHealthTrackingException -Message 'Job snapshot persistence failed; the journal remains authoritative.' -InnerException $_.Exception)
    }
}

function Complete-SsasHealthJobCreationAttempt {
    [CmdletBinding()]
    param([Parameter(Mandatory)] [object] $Context)

    $attempt = Get-SsasHealthExecutionCurrentAttempt -Context $Context
    $null = Write-SsasHealthExecutionEvent -Context $Context -EventType AttemptEnded -AttemptId $attempt.AttemptId -NodeId $null `
        -Data ([ordered]@{ Status = 'Skipped' }) -Snapshot Always -Durable
    Close-SsasHealthExecutionContext -Context $Context
}

function Read-SsasHealthJob {
    <#
    .SYNOPSIS
    Replays a job's workflow journal without modifying the job or its snapshot.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $OperationalOutputRoot,
        [Parameter(Mandatory)] [ValidatePattern('^SSASHC-[0-9]{8}-[0-9]{4,}$')] [string] $JobId,
        [ValidatePattern('\A[A-Za-z][A-Za-z0-9_.-]{0,63}\z')] [string] $WorkflowName,
        [switch] $IncludeWorkflow,
        [switch] $AllowUncommitted
    )

    $jobs = Resolve-SsasHealthExecutionStorePath -OperationalOutputRoot $OperationalOutputRoot -WorkflowId 'jobs' -ReadOnly
    Assert-SsasHealthJobPath -Path $jobs.Directory
    $jobDirectory = Join-Path $jobs.Directory $JobId
    Assert-SsasHealthJobPath -Path $jobDirectory
    if (-not $WorkflowName) {
        $prefix = "$JobId."
        $directories = if (Test-Path -LiteralPath $jobDirectory -PathType Container) {
            Get-ChildItem -LiteralPath $jobDirectory -Force -Directory -Filter "$prefix*" -ErrorAction Stop
        }
        $directories = @($directories | Where-Object { $_.Name.StartsWith($prefix, [StringComparison]::Ordinal) })
        if ($directories.Count -eq 0 -and $AllowUncommitted) { return }
        if ($directories.Count -eq 0) { throw [System.IO.FileNotFoundException]::new('No workflow exists for the requested job.') }
        if ($directories.Count -ne 1) { throw [System.IO.InvalidDataException]::new('The job must contain exactly one workflow directory.') }
        $WorkflowName = $directories[0].Name.Substring($prefix.Length)
        if ($WorkflowName -cnotmatch '\A[A-Za-z][A-Za-z0-9_.-]{0,63}\z') {
            throw [System.IO.InvalidDataException]::new('The job workflow directory name is invalid.')
        }
    }
    $workflowId = "$JobId.$WorkflowName"
    $paths = Resolve-SsasHealthExecutionStorePath -OperationalOutputRoot $jobDirectory -WorkflowId $workflowId -ReadOnly
    Assert-SsasHealthJobPath -Path $paths.JournalPath
    if (-not (Test-Path -LiteralPath $paths.JournalPath -PathType Leaf)) {
        if ($AllowUncommitted) { return }
        throw [System.IO.FileNotFoundException]::new('No journal exists for the requested job and workflow.')
    }
    $journal = Read-SsasHealthExecutionJournal -Path $paths.JournalPath -WorkflowId $workflowId
    $state = Initialize-SsasHealthExecutionState -WorkflowId $workflowId
    foreach ($record in $journal.Records) { Invoke-SsasHealthExecutionReducer -State $state -Record $record }
    if ($AllowUncommitted -and $null -eq $state.Job) { return }
    if ($null -ne $journal.TailBytes) { throw [System.IO.InvalidDataException]::new('The job journal has an incomplete final record.') }
    if ($null -eq $state.Job -or $state.Job.JobId -cne $JobId) {
        throw [System.IO.InvalidDataException]::new('The journal does not contain the requested job.')
    }
    if (-not $state.Job.JobStatus) { $state.Job.JobStatus = [string]$state.Job.State }
    if (-not $state.Job.JobName) { $state.Job.JobName = $state.Job.JobId }
    if (-not $state.Job.JobType) { $state.Job.JobType = $state.WorkflowType }
    if (-not $state.Job.JobDefinitionVersion) { $state.Job.JobDefinitionVersion = '1.0.0' }
    if (-not $state.Job.WorkflowReferences) { $state.Job.WorkflowReferences = @($state.WorkflowId) }
    if (-not $state.Job.Contains('RequestedBy')) { $state.Job.RequestedBy = '' }
    if (-not $state.Job.Contains('ExecutionContext')) { $state.Job.ExecutionContext = @{} }
    if (-not $state.Job.Contains('ConfigurationReference')) { $state.Job.ConfigurationReference = '' }
    if (-not $state.Job.Contains('CorrelationId')) { $state.Job.CorrelationId = $state.Job.JobGuid }
    if (-not $state.Job.Contains('ParentJobId')) { $state.Job.ParentJobId = $null }
    if (-not $state.Job.Contains('StartedAtUtc')) { $state.Job.StartedAtUtc = $null }
    if (-not $state.Job.Contains('CompletedAtUtc')) { $state.Job.CompletedAtUtc = $null }
    $ownerActive = $false
    $currentAttempt = if ($state.Attempts.Count -gt 0) { $state.Attempts[$state.Attempts.Count - 1] } else { $null }
    if ($currentAttempt -and $currentAttempt.Status -ceq 'Running' -and (Test-Path -LiteralPath $paths.LockPath -PathType Leaf)) {
        try {
            $probe = [IO.File]::Open($paths.LockPath, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
            $probe.Dispose()
        }
        catch [IO.IOException] { $ownerActive = $true }
    }
    if ($currentAttempt -and $currentAttempt.Status -ceq 'Running' -and -not $ownerActive) {
        Invoke-SsasHealthExecutionReducer -State $state -Record ([ordered]@{
                Sequence = [long]$state.LastSequence + 1; TimestampUtc = $currentAttempt.LastEventAtUtc
                AttemptId = $currentAttempt.AttemptId; EventType = 'AttemptInterrupted'; NodeId = $null; Data = @{}
            })
    }
    if (Test-Path -LiteralPath (Join-Path $jobDirectory 'cancel.request')) {
        if ($state.Job.JobStatus -ceq 'Running') { $state.Job.JobStatus = 'Cancelling'; $state.Job.State = 'Cancelling' }
    }

    if ($IncludeWorkflow) { $state.Job.Workflows = @((ConvertTo-SsasHealthExecutionSnapshot -State $state)) }
    [pscustomobject]$state.Job
}

function Read-SsasHealthJobIndex {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $OperationalOutputRoot,
        [switch] $Rebuild
    )

    $paths = Resolve-SsasHealthExecutionStorePath -OperationalOutputRoot $OperationalOutputRoot -WorkflowId 'jobs' -ReadOnly
    Assert-SsasHealthJobPath -Path $paths.Directory
    if (-not (Test-Path -LiteralPath $paths.Directory)) { return }
    $index = Join-Path $paths.Directory 'index.jsonl'
    Assert-SsasHealthJobPath -Path $index
    $pattern = 'SSASHC-[0-9]{8}-[0-9]{4,}'
    if ($Rebuild) {
        $lock = Open-SsasHealthJobStoreLock -Directory $paths.Directory
        $temporary = "$index.$([guid]::NewGuid().ToString('N')).tmp"
        try {
            $jobs = @(foreach ($directory in Get-ChildItem -LiteralPath $paths.Directory -Force -Directory -Filter 'SSASHC-*' -ErrorAction Stop) {
                if ($directory.Name -cmatch "\A$pattern\z") {
                    Read-SsasHealthJob -OperationalOutputRoot $paths.Root -JobId $directory.Name -AllowUncommitted
                }
            })
            $jobs = @($jobs | Sort-Object { $_.JobId.Substring(0, 16) }, { $_.JobId.Length }, JobId)
            $lines = [string[]]@($jobs | ForEach-Object { '"{0}"' -f $_.JobId })
            $text = if ($lines.Count -gt 0) { ($lines -join "`n") + "`n" } else { '' }
            [System.IO.File]::WriteAllText($temporary, $text, [System.Text.UTF8Encoding]::new($false))
            [System.IO.File]::Move($temporary, $index, $true)
            $jobs
        }
        finally {
            $lock.Dispose()
            if (Test-Path -LiteralPath $temporary) { Remove-Item -LiteralPath $temporary -Force -ErrorAction Stop }
        }
        return
    }
    if (-not (Test-Path -LiteralPath $index -PathType Leaf)) {
        throw [System.IO.FileNotFoundException]::new('Job index is missing. Run Get-SsasHealthJob -List -Rebuild.')
    }
    $stream = [System.IO.File]::Open($index, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]'ReadWrite, Delete')
    $reader = [System.IO.StreamReader]::new($stream, [System.Text.UTF8Encoding]::new($false, $true))
    try { $text = $reader.ReadToEnd() }
    finally { $reader.Dispose() }
    if ($text.Length -eq 0) { return }
    if (-not $text.EndsWith("`n")) { throw [System.IO.InvalidDataException]::new('Job index has an incomplete final record. Rebuild the index.') }
    $ids = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $jobs = @(foreach ($line in $text.TrimEnd("`n").Split("`n")) {
        if ($line.TrimEnd("`r") -cnotmatch ('\A"(' + $pattern + ')"\z') -or -not $ids.Add($Matches[1])) {
            throw [System.IO.InvalidDataException]::new('Job index contains an invalid or duplicate entry. Rebuild the index.')
        }
        Read-SsasHealthJob -OperationalOutputRoot $paths.Root -JobId $Matches[1]
    })
    $jobs | Sort-Object { $_.JobId.Substring(0, 16) }, { $_.JobId.Length }, JobId
}
