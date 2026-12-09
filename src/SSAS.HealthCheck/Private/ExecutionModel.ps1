# Execution tracking vocabulary: lifecycle states, aggregation and sanitized failure mapping.
# Execution status is independent of evidence completeness and of health triage.

$script:SsasHealthExecutionSchemaVersion = '1.0.0'
$script:SsasHealthJobTransitionMap = @{
    Created = @('Validating', 'Cancelling', 'Cancelled')
    Validating = @('Queued', 'Failed', 'Cancelling', 'Cancelled', 'Interrupted')
    Queued = @('Initializing', 'Running', 'Cancelling', 'Cancelled', 'Interrupted')
    Running = @('Pausing', 'Cancelling', 'Completed', 'CompletedWithWarnings', 'Failed', 'Interrupted')
    Pausing = @('Paused', 'Cancelling', 'Failed', 'Interrupted')
    Paused = @('Running', 'Cancelling', 'Cancelled', 'Interrupted')
    Cancelling = @('Cancelled', 'Completed', 'CompletedWithWarnings', 'Failed', 'Interrupted')
    Interrupted = @('Running', 'Failed', 'Cancelling', 'Cancelled')
    Failed = @('Running')
    # Version 1 aliases remain readable and resumable.
    Initializing = @('Queued', 'Running', 'Failed', 'CancelRequested', 'Interrupted')
    CancelRequested = @('Cancelling', 'Cancelled', 'Completed', 'CompletedWithWarnings', 'Failed', 'Interrupted')
}
# Terminal states are final; recovery may only move an unfinished Pending/Running node to Interrupted.
$script:SsasHealthExecutionTransitionMap = @{
    Pending = @('Running', 'Skipped', 'NotApplicable', 'Cancelled', 'Interrupted')
    Running = @('Succeeded', 'Partial', 'Failed', 'Cancelled', 'Skipped', 'NotApplicable', 'Interrupted')
}
$script:SsasHealthExecutionNodeTypeList = @('Workflow', 'ServerScope', 'Action', 'Activity', 'Subactivity')
$script:SsasHealthExecutionChildTypeMap = @{
    Workflow = @('Workflow', 'ServerScope', 'Action', 'Activity')
    ServerScope = @('Action')
    Action = @('Activity')
    Activity = @('ServerScope', 'Action', 'Subactivity')
    Subactivity = @()
}
# Higher rank wins when an explicit result is merged with the aggregate of a node's children.
$script:SsasHealthExecutionSeverityRank = @{
    Interrupted = 8; Cancelled = 7; Failed = 6; Partial = 5; Succeeded = 4; Skipped = 3; NotApplicable = 2
}
# Skipping these reasons is expected and does not make a mandatory child's parent Partial.
$script:SsasHealthExecutionBenignSkipReasons = @('ResumedVerifiedSuccess', 'NotApproved', 'NotConfigured', 'NotRequired')

function Get-SsasHealthExecutionClock {
    # Wall-clock time labels events; the monotonic counter alone measures durations.
    [CmdletBinding()]
    param()

    [pscustomobject]@{
        UtcNow = [DateTimeOffset]::UtcNow
        MonotonicMilliseconds = [double][System.Diagnostics.Stopwatch]::GetTimestamp() * 1000.0 /
            [double][System.Diagnostics.Stopwatch]::Frequency
    }
}

function ConvertTo-SsasHealthExecutionTimestamp {
    # Normalize to one UTC round-trip format; ConvertFrom-Json may have already produced a DateTime.
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Value
    )

    if ($null -eq $Value) {
        return $null
    }
    if ($Value -is [DateTimeOffset]) {
        return $Value.UtcDateTime.ToString('o')
    }
    if ($Value -is [DateTime]) {
        return $Value.ToUniversalTime().ToString('o')
    }
    $parsed = [DateTimeOffset]::MinValue
    $styles = [System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal
    if (-not [DateTimeOffset]::TryParse([string]$Value, [System.Globalization.CultureInfo]::InvariantCulture, $styles, [ref]$parsed)) {
        throw [System.IO.InvalidDataException]::new('Execution record contains an invalid timestamp.')
    }
    $parsed.UtcDateTime.ToString('o')
}

function Get-SsasHealthExecutionSafeLabel {
    # Catalog identifiers are reviewed, but an unexpected character must degrade to a fallback, not break collection.
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $Text,
        [Parameter(Mandatory)]
        [string] $Fallback
    )

    if ($Text -cmatch '^[A-Za-z0-9][A-Za-z0-9 ._:()/#-]{0,79}$') {
        return $Text
    }
    $Fallback
}

function Test-SsasHealthExecutionTransition {
    # A status may change only along the documented lifecycle; terminal states never move.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $From,
        [Parameter(Mandatory)]
        [string] $To
    )

    $script:SsasHealthExecutionTransitionMap.ContainsKey($From) -and
        $To -in @($script:SsasHealthExecutionTransitionMap[$From])
}

function Merge-SsasHealthExecutionStatus {
    # Return the more severe of two terminal statuses; Interrupted > Cancelled > Failed > Partial > Succeeded.
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $First,
        [AllowNull()]
        [string] $Second
    )

    if (-not $First) { return $Second }
    if (-not $Second) { return $First }
    $ranks = $script:SsasHealthExecutionSeverityRank
    if ($ranks[$Second] -gt $ranks[$First]) { $Second } else { $First }
}

function Resolve-SsasHealthExecutionAggregateStatus {
    <#
    .SYNOPSIS
    Derives a parent status from its children without consulting any other source.
    .DESCRIPTION
    Returns $null without children and Running while any child is unfinished.
    Skipped and NotApplicable children are neutral, except that a mandatory child
    skipped for a non-benign reason counts as Partial. Interrupted and Cancelled
    children are always visible in the parent. Sequential parents fail on a
    mandatory failure; independent parents fail only when every relevant child
    failed and are otherwise Partial when any child failed or was partial.
    #>
    [CmdletBinding()]
    param(
        [AllowEmptyCollection()]
        [object[]] $Children = @(),
        [ValidateSet('Independent', 'Sequential')]
        [string] $Mode = 'Independent'
    )

    if (@($Children).Count -eq 0) {
        return $null
    }
    if (@($Children | Where-Object { $_.Status -in @('Pending', 'Running') }).Count -gt 0) {
        return 'Running'
    }
    $effective = foreach ($child in @($Children)) {
        $status = [string]$child.Status
        if ($status -ceq 'Failed' -and [string]$child.StatusReasonCode -ceq 'RetryScheduled') {
            continue
        }
        if ($status -in @('Skipped', 'NotApplicable')) {
            if ($status -eq 'Skipped' -and [bool]$child.Mandatory -and
                [string]$child.StatusReasonCode -notin $script:SsasHealthExecutionBenignSkipReasons) {
                [pscustomobject]@{ Status = 'Partial'; Mandatory = $true }
            }
            continue
        }
        [pscustomobject]@{ Status = $status; Mandatory = [bool]$child.Mandatory }
    }
    $effective = @($effective)
    if ($effective.Count -eq 0) {
        if (@($Children | Where-Object Status -ne 'NotApplicable').Count -eq 0) { return 'NotApplicable' }
        return 'Skipped'
    }
    if (@($effective | Where-Object Status -eq 'Interrupted').Count -gt 0) { return 'Interrupted' }
    if (@($effective | Where-Object Status -eq 'Cancelled').Count -gt 0) { return 'Cancelled' }
    if ($Mode -eq 'Sequential' -and @($effective | Where-Object { $_.Mandatory -and $_.Status -eq 'Failed' }).Count -gt 0) {
        return 'Failed'
    }
    if (@($effective | Where-Object Status -ne 'Failed').Count -eq 0) { return 'Failed' }
    if (@($effective | Where-Object { $_.Status -in @('Failed', 'Partial') }).Count -gt 0) { return 'Partial' }
    'Succeeded'
}

function ConvertTo-SsasHealthExecutionProgress {
    # Percent is derived only from a known total; a finished count never implies success.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateRange(0, [long]::MaxValue)]
        [long] $Completed,
        [AllowNull()]
        [Nullable[long]] $Total,
        [Parameter(Mandatory)]
        [ValidatePattern('^[A-Za-z][A-Za-z0-9 ]{0,31}$')]
        [string] $Unit
    )

    if ($null -ne $Total -and ($Total -lt 0 -or $Completed -gt $Total)) {
        throw [System.ArgumentException]::new('Execution progress must satisfy 0 <= completed <= total.')
    }
    $percent = $null
    if ($null -ne $Total) {
        # A zero total means nothing was outstanding, so the processing is finished.
        $percent = if ($Total -eq 0) { 100.0 } else { [Math]::Round(100.0 * $Completed / $Total, 1) }
    }
    [ordered]@{
        Completed = $Completed
        Total = $Total
        Unit = $Unit
        Percent = $percent
    }
}

function Assert-SsasHealthExecutionLabel {
    # Operation codes and names come from reviewed source text, never from runtime data.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [string] $Value,
        [Parameter(Mandatory)]
        [ValidateSet('Code', 'Name', 'Reason')]
        [string] $Kind
    )

    $pattern = switch ($Kind) {
        'Code' { '^[A-Z][A-Za-z0-9]*(\.[A-Za-z0-9]+){0,5}$' }
        'Name' { '^[A-Za-z0-9][A-Za-z0-9 ._:()/#-]{0,254}$' }
        'Reason' { '^[A-Z][A-Za-z0-9]{2,63}$' }
    }
    if ($Value -cnotmatch $pattern) {
        throw [System.ArgumentException]::new("Execution $Kind label is not a safe reviewed identifier.")
    }
}

function ConvertTo-SsasHealthExecutionTarget {
    # Keep only values shaped like host or instance names; anything else is unknown, never partially logged.
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $HostName,
        [AllowNull()]
        [string] $SsasInstance,
        [AllowNull()]
        [string] $SqlInstance
    )

    $safe = {
        param([string] $Text)
        if ([string]::IsNullOrWhiteSpace($Text) -or $Text.Length -gt 255 -or $Text -notmatch '^[A-Za-z0-9._:\\/\[\]-]+$') {
            return $null
        }
        $Text
    }
    $target = [ordered]@{
        HostName = & $safe $HostName
        SsasInstance = & $safe $SsasInstance
        SqlInstance = & $safe $SqlInstance
    }
    if ($null -eq $target.HostName -and $null -eq $target.SsasInstance -and $null -eq $target.SqlInstance) {
        return $null
    }
    $target
}

function Get-SsasHealthExecutionFailure {
    <#
    .SYNOPSIS
    Maps an error to a sanitized category, reason code and fixed explanation.
    .DESCRIPTION
    Exception messages and error details are inspected only to choose a category.
    They are never copied into the result, so credentials, connection strings,
    query text and paths cannot reach execution tracking.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [System.Management.Automation.ErrorRecord] $ErrorRecord
    )

    $exception = $ErrorRecord.Exception
    for ($depth = 0; $depth -lt 6 -and $null -ne $exception; $depth++) {
        if ($exception -is [System.Management.Automation.ActionPreferenceStopException] -and $null -ne $exception.ErrorRecord) {
            $exception = $exception.ErrorRecord.Exception
        }
        elseif ($null -ne $exception.InnerException -and (
                $exception.GetType() -in @(
                    [System.Management.Automation.RuntimeException],
                    [System.Management.Automation.MethodInvocationException],
                    [System.Management.Automation.CmdletInvocationException]))) {
            $exception = $exception.InnerException
        }
        else {
            break
        }
    }
    $typeName = $exception.GetType().FullName
    $message = [string]$exception.Message
    $category = 'Unknown'
    $reason = 'UnclassifiedFailure'
    $explanation = 'The operation failed for an unclassified reason; details were intentionally not recorded.'
    $cancelled = $false
    $table = @{
        InvalidInput = @('Validation', 'An input value or parameter combination was rejected by validation.')
        AccessDenied = @('Authorization', 'The operating system or a remote service denied access.')
        OperationTimedOut = @('Timeout', 'The operation exceeded its time limit.')
        PathNotFound = @('Storage', 'A required file or directory was not found.')
        ResourceLocked = @('Storage', 'A required file or lock is held by another process.')
        IoFailure = @('Storage', 'A file system operation failed.')
        PrivacyValidationRejected = @('Privacy', 'Privacy validation rejected content; no content was recorded.')
        EvidenceInvalid = @('Integrity', 'Package, manifest, schema, or evidence integrity validation failed.')
        ToolUnavailable = @('Dependency', 'A required module or command is unavailable.')
        RemoteOperationFailed = @('Connectivity', 'A call to the target system failed.')
        TrackingFailed = @('Tracking', 'Execution tracking could not record state.')
        MultipleFailures = @('Operation', 'The operation and a follow-up step both failed.')
        OperationFailed = @('Operation', 'The operation failed; details were intentionally not recorded.')
    }
    if ($exception.Data.Contains('SsasHealth.ExecutionTracking')) {
        $reason = 'TrackingFailed'
    }
    elseif ($exception -is [System.OperationCanceledException]) {
        $cancelled = $true
    }
    elseif ($exception -is [System.AggregateException]) {
        $reason = 'MultipleFailures'
        if (@($exception.InnerExceptions | Where-Object { $_.Data.Contains('SsasHealth.ExecutionTracking') }).Count -gt 0) {
            $reason = 'TrackingFailed'
        }
    }
    elseif ($exception -is [System.IO.InvalidDataException]) {
        $reason = if ($message -match '^Privacy validation') { 'PrivacyValidationRejected' } else { 'EvidenceInvalid' }
    }
    elseif ($exception -is [System.IO.FileNotFoundException] -or $exception -is [System.IO.DirectoryNotFoundException]) {
        $reason = 'PathNotFound'
    }
    elseif ($exception -is [System.UnauthorizedAccessException] -or $exception -is [System.Security.SecurityException]) {
        $reason = 'AccessDenied'
    }
    elseif ($exception -is [System.TimeoutException]) {
        $reason = 'OperationTimedOut'
    }
    elseif ($exception -is [System.IO.IOException]) {
        # Win32 sharing and lock violations carry these low-word HRESULT values.
        $reason = if (($exception.HResult -band 0xFFFF) -in @(32, 33)) { 'ResourceLocked' } else { 'IoFailure' }
    }
    elseif ($exception -is [System.ArgumentException] -or $exception -is [System.FormatException] -or
        $exception -is [System.Management.Automation.ParameterBindingException] -or
        $exception -is [System.Management.Automation.ValidationMetadataException]) {
        $reason = 'InvalidInput'
    }
    elseif ($typeName -match '(Cim|Socket|Http|WebException|AnalysisServices|Connection|SqlException)') {
        $reason = 'RemoteOperationFailed'
    }
    elseif ($exception -is [System.InvalidOperationException]) {
        $reason = if ($message -match ' is unavailable') { 'ToolUnavailable' } else { 'OperationFailed' }
    }
    if ($cancelled) {
        return [ordered]@{ Status = 'Cancelled'; StatusReasonCode = 'CancellationRequested'; Failure = $null }
    }
    if ($table.ContainsKey($reason)) {
        $category = $table[$reason][0]
        $explanation = $table[$reason][1]
    }
    [ordered]@{
        Status = 'Failed'
        StatusReasonCode = $null
        Failure = [ordered]@{
            Category = $category
            ReasonCode = $reason
            Explanation = $explanation
            ExceptionType = if ($typeName -match '^[A-Za-z_][A-Za-z0-9_.]{0,199}$') { $typeName } else { $null }
        }
    }
}
