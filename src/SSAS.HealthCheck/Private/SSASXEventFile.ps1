function Invoke-SsasHealthSSASXEventFileLifecycle {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [scriptblock] $CreateSession,
        [Parameter(Mandatory)]
        [scriptblock] $DeleteSession,
        [scriptblock] $ReportCapture,
        [Parameter(Mandatory)]
        [ValidateRange(1, 300)]
        [int] $DurationSeconds,
        [System.Threading.CancellationToken] $CancellationToken = [System.Threading.CancellationToken]::None
    )

    # There is no live adapter. A future adapter must acknowledge non-overwriting
    # creation before returning and must never delete an unconfirmed trace.
    if ($CancellationToken.IsCancellationRequested) {
        throw [System.OperationCanceledException]::new('SSAS event_file capture was cancelled before session creation.')
    }
    $captureId = [guid]::NewGuid().ToString('N')
    $traceId = 'SsasHealth_XEF_' + $captureId.ToUpperInvariant()
    $created = $false
    $captureFailed = $false
    $cleanupFailed = $false
    $ErrorActionPreference = 'Stop'
    $startedAtUtc = [DateTime]::UtcNow
    $clock = [System.Diagnostics.Stopwatch]::StartNew()
    try {
        & $CreateSession $traceId $false *> $null
        $created = $true

        $remainingMilliseconds = [int][Math]::Max(0, [Math]::Floor($DurationSeconds * 1000 - $clock.Elapsed.TotalMilliseconds))
        $null = $CancellationToken.WaitHandle.WaitOne($remainingMilliseconds)
    }
    catch {
        $captureFailed = $true
    }
    finally {
        if ($created) {
            try {
                & $DeleteSession $traceId *> $null
            }
            catch {
                $cleanupFailed = $true
            }
        }
    }

    if ($cleanupFailed) {
        throw [System.InvalidOperationException]::new("SSAS event_file owned trace cleanup failed. Ask the DBA to verify trace $traceId.")
    }
    if (-not $created) {
        throw [System.InvalidOperationException]::new("SSAS event_file trace creation was not acknowledged. No delete was attempted; ask the DBA to verify trace $traceId.")
    }
    if ($CancellationToken.IsCancellationRequested) {
        throw [System.OperationCanceledException]::new('SSAS event_file capture was cancelled; the owned trace was deleted.')
    }
    if ($captureFailed) {
        throw [System.InvalidOperationException]::new('SSAS event_file capture failed; the owned trace was deleted.')
    }

    # Keep operational logging outside the trace lifetime and never pass transport output to it.
    $endedAtUtc = [DateTime]::UtcNow
    if ($null -ne $ReportCapture) {
        try {
            & $ReportCapture $captureId $startedAtUtc $endedAtUtc *> $null
        }
        catch {
            throw [System.InvalidOperationException]::new('SSAS event_file reporting failed after owned trace deletion.')
        }
    }

    [pscustomobject]@{
        CaptureId = $captureId
        Status = 'Succeeded'
        StartedAtUtc = $startedAtUtc.ToString('o')
        EndedAtUtc = $endedAtUtc.ToString('o')
    }
}
