function Write-SsasHealthAssessmentLog {
    # Append only fixed lifecycle fields to a regular JSONL file; reject truncated records and links.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $PackageRoot,
        [Parameter(Mandatory)]
        [ValidatePattern('^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$')]
        [string] $RunId,
        [Parameter(Mandatory)]
        [ValidateSet('BaselineStarted', 'BaselineCompleted', 'BaselineFailed')]
        [string] $EventName,
        [Parameter(Mandatory)]
        [ValidateSet('Started', 'Succeeded', 'Partial', 'Failed')]
        [string] $Status
    )

    if (($EventName -eq 'BaselineStarted' -and $Status -ne 'Started') -or
        ($EventName -eq 'BaselineCompleted' -and $Status -notin @('Succeeded', 'Partial')) -or
        ($EventName -eq 'BaselineFailed' -and $Status -ne 'Failed')) {
        throw [System.ArgumentException]::new('Assessment log event and status are inconsistent.')
    }
    $root = Get-SsasHealthFullPath -Path $PackageRoot
    $rootItem = Get-Item -LiteralPath $root -ErrorAction Stop
    if ($rootItem -isnot [System.IO.DirectoryInfo] -or
        $rootItem.Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
        throw [System.IO.InvalidDataException]::new('Log package root must be a non-link directory.')
    }
    $logsPath = Join-Path $root 'logs'
    if (-not (Test-Path -LiteralPath $logsPath)) {
        $null = New-Item -ItemType Directory -Path $logsPath -ErrorAction Stop
    }
    $logsItem = Get-Item -LiteralPath $logsPath -ErrorAction Stop
    if ($logsItem -isnot [System.IO.DirectoryInfo] -or
        $logsItem.Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
        throw [System.IO.InvalidDataException]::new('Logs path must be a non-link directory.')
    }
    $path = Join-Path $logsPath 'assessment.jsonl'
    if (Test-Path -LiteralPath $path) {
        $item = Get-Item -LiteralPath $path -ErrorAction Stop
        if ($item -isnot [System.IO.FileInfo] -or
            $item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
            throw [System.IO.InvalidDataException]::new('Assessment log must be a regular non-link file.')
        }
    }
    $entry = [ordered]@{
        SchemaVersion = '1.0.0'
        TimestampUtc = [DateTimeOffset]::UtcNow.ToString('o')
        RunId = $RunId
        Event = $EventName
        Status = $Status
    }
    $line = ConvertTo-Json -InputObject $entry -Compress
    $stream = [System.IO.File]::Open($path, [System.IO.FileMode]::OpenOrCreate, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
    try {
        if ($stream.Length -gt 0) {
            $null = $stream.Seek(-1, [System.IO.SeekOrigin]::End)
            if ($stream.ReadByte() -ne 10) {
                throw [System.IO.InvalidDataException]::new('Assessment log has an incomplete final JSONL record.')
            }
        }
        $null = $stream.Seek(0, [System.IO.SeekOrigin]::End)
        $bytes = [System.Text.UTF8Encoding]::new($false).GetBytes($line + "`n")
        $stream.Write($bytes, 0, $bytes.Length)
        $stream.Flush()
    }
    finally {
        $stream.Dispose()
    }
}
