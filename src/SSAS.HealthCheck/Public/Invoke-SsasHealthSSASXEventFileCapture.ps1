function Invoke-SsasHealthSSASXEventFileCapture {
    <#
    .SYNOPSIS
    Previews the gated SSAS event_file capture.

    .DESCRIPTION
    No live profile is approved. This command never connects to SSAS,
    creates a trace, or reads or writes XEL or evidence. WhatIf reports
    NotCollected. An approved, confirmed request fails closed.

    .PARAMETER ServerId
    Opaque inventory alias for the requested target.

    .PARAMETER ApproveXEventCapture
    Explicit authorization to attempt XEvents capture; it cannot bypass the capability and privacy gate.

    .PARAMETER DurationSeconds
    Requested capture duration from 1 through 300 seconds.

    .PARAMETER CancellationToken
    Optional token checked before the capability gate on a confirmed request.

    .NOTES
    A file target may persist implicit fields including queries, identities,
    error text, and job or lock details; an evidence allowlist does not filter
    XEL. Neither the raw field set nor SSAS rollover enforcement is verified.

    .EXAMPLE
    Invoke-SsasHealthSSASXEventFileCapture -ServerId SYN-01 -DurationSeconds 30 -WhatIf
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
    param(
        [Parameter(Mandatory)]
        [ValidatePattern('\A[A-Za-z0-9][A-Za-z0-9._-]{0,63}\z')]
        [string] $ServerId,
        [switch] $ApproveXEventCapture,
        [ValidateRange(1, 300)]
        [int] $DurationSeconds = 30,
        [System.Threading.CancellationToken] $CancellationToken = [System.Threading.CancellationToken]::None
    )

    if (-not $ApproveXEventCapture -and -not $WhatIfPreference) {
        throw [System.InvalidOperationException]::new('Pass -ApproveXEventCapture to authorize temporary SSAS XEvents instrumentation.')
    }
    if (-not $PSCmdlet.ShouldProcess($ServerId, "Request $DurationSeconds seconds of SSAS event_file capture (live profile unavailable)")) {
        return [pscustomobject]@{
            Status = 'NotCollected'
            ServerId = $ServerId
            Target = 'event_file'
            RequestedDurationSeconds = $DurationSeconds
        }
    }

    if ($CancellationToken.IsCancellationRequested) {
        throw [System.OperationCanceledException]::new('SSAS event_file capture was cancelled before session creation.')
    }
    throw [System.NotSupportedException]::new(
        'No approved SSAS event_file profile: build-specific event fields, implicit payload suppression, and native rollover and byte limits are unverified.'
    )
}
