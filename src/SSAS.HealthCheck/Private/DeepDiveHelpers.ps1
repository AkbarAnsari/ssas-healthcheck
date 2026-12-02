function Wait-SsasHealthDeepDiveInterval {
    # Wait cooperatively between synchronous samples; cancellation never interrupts an active query.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateRange(1, 60000)]
        [int] $Milliseconds,
        [System.Threading.CancellationToken] $CancellationToken = [System.Threading.CancellationToken]::None
    )

    $CancellationToken.ThrowIfCancellationRequested()
    if ($CancellationToken.CanBeCanceled) {
        if ($CancellationToken.WaitHandle.WaitOne($Milliseconds)) {
            $CancellationToken.ThrowIfCancellationRequested()
        }
    }
    else {
        Start-Sleep -Milliseconds $Milliseconds
    }
}
