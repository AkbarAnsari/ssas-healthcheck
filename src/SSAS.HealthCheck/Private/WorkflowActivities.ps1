function Invoke-SsasHealthWaitForPathActivity {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string] $Path,
        [object] $TrackingScope
    )

    $null = $TrackingScope
    if (-not (Test-Path -LiteralPath $Path)) {
        throw [IO.IOException]::new("Required path is not available: $Path")
    }
    [pscustomobject]@{ Status = 'Succeeded'; Path = $Path }
}

function Invoke-SsasHealthDelayActivity {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [ValidateRange(0, 300000)] [int] $Milliseconds,
        [object] $TrackingScope
    )

    $null = $TrackingScope
    Start-Sleep -Milliseconds $Milliseconds
    [pscustomobject]@{ Status = 'Succeeded'; Milliseconds = $Milliseconds }
}
