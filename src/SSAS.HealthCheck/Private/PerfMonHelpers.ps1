function Get-SsasHealthPerfMonCounterPath {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [System.Collections.IDictionary] $Counter,
        [string] $InstanceName
    )

    $path = [string]$Counter.CounterPath
    if ([string]$Counter.CounterGroup -ceq 'Windows') {
        return $path
    }
    if ($InstanceName -notmatch '^[A-Za-z0-9][A-Za-z0-9._$-]{0,62}$') {
        throw [System.ArgumentException]::new('A safe PerfMon instance name is required for SSAS counters.')
    }
    $path.Replace('MSOLAP$*:', ('MSOLAP$' + $InstanceName + ':'))
}

function Invoke-SsasHealthPerfMonTool {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateSet('logman.exe', 'relog.exe')]
        [string] $ToolName,
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [string[]] $Arguments
    )

    $systemDirectory = [System.Environment]::GetFolderPath([System.Environment+SpecialFolder]::System)
    if ([string]::IsNullOrWhiteSpace($systemDirectory)) {
        throw [System.InvalidOperationException]::new("$ToolName is unavailable on this system.")
    }
    $toolPath = Join-Path $systemDirectory $ToolName
    if (-not (Test-Path -LiteralPath $toolPath -PathType Leaf)) {
        throw [System.InvalidOperationException]::new("$ToolName is unavailable on this system.")
    }
    $tool = Get-Item -LiteralPath $toolPath -ErrorAction Stop
    if ($tool.Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
        throw [System.IO.InvalidDataException]::new("$ToolName resolved to an unsafe executable.")
    }

    $null = & $tool.FullName @Arguments 2>$null
    if ($LASTEXITCODE -ne 0) {
        throw [System.InvalidOperationException]::new("$ToolName failed with exit code $LASTEXITCODE.")
    }
}

function ConvertFrom-SsasHealthPerfMonCsv {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string] $Path,
        [Parameter(Mandatory)]
        [System.Collections.IDictionary[]] $CounterDefinitions,
        [Parameter(Mandatory)]
        [string] $InstanceName,
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string] $CollectorHostName,
        [Parameter(Mandatory)]
        [int] $MaximumSampleRounds,
        [Parameter(Mandatory)]
        [DateTime] $CaptureStartedAtUtc,
        [Parameter(Mandatory)]
        [DateTime] $CaptureEndedAtUtc
    )

    $csvItem = Get-Item -LiteralPath $Path -ErrorAction Stop
    if ($csvItem -isnot [System.IO.FileInfo] -or
        $csvItem.Attributes -band [System.IO.FileAttributes]::ReparsePoint -or
        $csvItem.Length -le 0 -or
        $csvItem.Length -gt 8388608) {
        throw [System.IO.InvalidDataException]::new('Converted PerfMon CSV is missing, unsafe, empty, or too large.')
    }

    $rows = @(Import-Csv -LiteralPath $Path -ErrorAction Stop)
    if ($rows.Count -eq 0 -or $rows.Count -gt $MaximumSampleRounds) {
        throw [System.IO.InvalidDataException]::new('Converted PerfMon CSV has no samples or exceeds the approved sample limit.')
    }

    $properties = @($rows[0].PSObject.Properties)
    if ($properties.Count -lt 2) {
        throw [System.IO.InvalidDataException]::new('Converted PerfMon CSV has no counter columns.')
    }
    $timestampColumn = [string]$properties[0].Name
    $timeZone = [System.TimeZoneInfo]::Local
    $utcTimeZone = $timestampColumn -match '\(UTC\)'
    if (-not $utcTimeZone -and
        $timestampColumn -match '\(([^()]*)\)\(\d+\)$' -and
        $Matches[1] -notin @($timeZone.Id, $timeZone.StandardName, $timeZone.DisplayName)) {
        throw [System.IO.InvalidDataException]::new('Converted PerfMon CSV declares an unexpected time zone.')
    }

    $counterByColumn = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $columnByCounterId = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::Ordinal)
    foreach ($property in @($properties | Select-Object -Skip 1)) {
        $columnName = [string]$property.Name
        $normalizedPath = $columnName
        if ($normalizedPath.StartsWith('\\', [System.StringComparison]::Ordinal)) {
            $hostSeparator = $normalizedPath.IndexOf('\', 2)
            if ($hostSeparator -le 2 -or
                -not [string]::Equals(
                    $normalizedPath.Substring(2, $hostSeparator - 2),
                    $CollectorHostName,
                    [System.StringComparison]::OrdinalIgnoreCase
                )) {
                throw [System.IO.InvalidDataException]::new('Converted PerfMon CSV contains an invalid counter path.')
            }
            $normalizedPath = $normalizedPath.Substring($hostSeparator)
        }
        $matchedCounter = $null
        foreach ($counter in $CounterDefinitions) {
            $approvedPath = Get-SsasHealthPerfMonCounterPath -Counter $counter -InstanceName $InstanceName
            if ([string]::Equals($normalizedPath, $approvedPath, [System.StringComparison]::OrdinalIgnoreCase)) {
                if ($null -ne $matchedCounter) {
                    throw [System.IO.InvalidDataException]::new('Converted PerfMon CSV counter path is ambiguous.')
                }
                $matchedCounter = $counter
            }
        }
        if ($null -eq $matchedCounter -or $columnByCounterId.ContainsKey([string]$matchedCounter.CounterId)) {
            throw [System.IO.InvalidDataException]::new('Converted PerfMon CSV contains an unsupported or duplicate counter path.')
        }
        $counterByColumn.Add($columnName, $matchedCounter)
        $columnByCounterId.Add([string]$matchedCounter.CounterId, $columnName)
    }

    $samples = [System.Collections.Generic.List[object]]::new()
    $failures = [System.Collections.Generic.List[object]]::new()
    $lastTimestampByCounter = [System.Collections.Generic.Dictionary[string, DateTime]]::new([System.StringComparer]::Ordinal)
    foreach ($counter in $CounterDefinitions) {
        if (-not $columnByCounterId.ContainsKey([string]$counter.CounterId)) {
            $failures.Add([ordered]@{
                CounterId = [string]$counter.CounterId
                SampleIndex = 0
                ErrorCode = 'CounterPathMissing'
            })
        }
    }

    for ($sampleIndex = 0; $sampleIndex -lt $rows.Count; $sampleIndex++) {
        $row = $rows[$sampleIndex]
        $timestampText = [string]$row.PSObject.Properties[$timestampColumn].Value
        $localTimestamp = [DateTime]::MinValue
        if (-not [DateTime]::TryParse(
                $timestampText,
                [System.Globalization.CultureInfo]::CurrentCulture,
                [System.Globalization.DateTimeStyles]::AllowWhiteSpaces,
                [ref]$localTimestamp
            )) {
            throw [System.IO.InvalidDataException]::new('Converted PerfMon CSV contains an invalid timestamp.')
        }
        if ($utcTimeZone) {
            $timestampUtc = [DateTime]::SpecifyKind($localTimestamp, [DateTimeKind]::Utc)
        }
        else {
            $localTimestamp = [DateTime]::SpecifyKind($localTimestamp, [DateTimeKind]::Unspecified)
            if ($timeZone.IsInvalidTime($localTimestamp) -or $timeZone.IsAmbiguousTime($localTimestamp)) {
                throw [System.IO.InvalidDataException]::new('Converted PerfMon CSV timestamp cannot be unambiguously converted to UTC.')
            }
            $timestampUtc = [System.TimeZoneInfo]::ConvertTimeToUtc($localTimestamp, $timeZone)
        }
        if ($timestampUtc -lt $CaptureStartedAtUtc -or $timestampUtc -gt $CaptureEndedAtUtc) {
            throw [System.IO.InvalidDataException]::new('Converted PerfMon CSV timestamp is outside the capture window.')
        }

        foreach ($column in $counterByColumn.Keys) {
            $counter = $counterByColumn[$column]
            $valueText = [string]$row.PSObject.Properties[$column].Value
            $value = 0.0
            $parsedValue = [double]::TryParse(
                $valueText,
                [System.Globalization.NumberStyles]::Float,
                [System.Globalization.CultureInfo]::CurrentCulture,
                [ref]$value
            )
            if (-not $parsedValue -or -not [double]::IsFinite($value) -or $value -lt 0) {
                $failures.Add([ordered]@{
                    CounterId = [string]$counter.CounterId
                    SampleIndex = $sampleIndex
                    ErrorCode = 'InvalidCounterValue'
                })
                continue
            }

            $sampleWindowSeconds = $null
            $previousTimestamp = [DateTime]::MinValue
            if ($lastTimestampByCounter.TryGetValue([string]$counter.CounterId, [ref]$previousTimestamp)) {
                $sampleWindowSeconds = ($timestampUtc - $previousTimestamp).TotalSeconds
                if ($sampleWindowSeconds -le 0) {
                    $failures.Add([ordered]@{
                        CounterId = [string]$counter.CounterId
                        SampleIndex = $sampleIndex
                        ErrorCode = 'NonIncreasingTimestamp'
                    })
                    continue
                }
            }
            $samples.Add([ordered]@{
                CounterId = [string]$counter.CounterId
                SampleIndex = $sampleIndex
                TimestampUtc = $timestampUtc.ToString('o')
                SampleWindowSeconds = $sampleWindowSeconds
                InstanceName = $null
                Value = $value
                Unit = [string]$counter.Unit
            })
            $lastTimestampByCounter[[string]$counter.CounterId] = $timestampUtc
        }
    }

    [pscustomobject]@{
        SampleRoundCount = $rows.Count
        Samples = @($samples.ToArray())
        Failures = @($failures.ToArray())
    }
}

function Invoke-SsasHealthPerfMonLogmanCapture {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [System.Collections.IDictionary[]] $CounterDefinitions,
        [Parameter(Mandatory)]
        [ValidatePattern('^[A-Za-z0-9][A-Za-z0-9._$-]{0,62}$')]
        [string] $InstanceName,
        [Parameter(Mandatory)]
        [ValidateRange(2, 300)]
        [int] $DurationSeconds,
        [Parameter(Mandatory)]
        [ValidateRange(1, 60)]
        [int] $SampleIntervalSeconds,
        [System.Threading.CancellationToken] $CancellationToken = [System.Threading.CancellationToken]::None
    )

    $captureId = [guid]::NewGuid().ToString('N')
    $workingRoot = [System.IO.Path]::GetFullPath([System.IO.Path]::GetTempPath())
    $workingRootItem = Get-Item -LiteralPath $workingRoot -ErrorAction Stop
    if ($workingRootItem -isnot [System.IO.DirectoryInfo] -or
        $workingRootItem.Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
        throw [System.IO.InvalidDataException]::new('PerfMon temporary root is missing or unsafe.')
    }
    $workingDirectory = Join-Path $workingRoot "ssas-health-perfmon-$captureId"
    if (Test-Path -LiteralPath $workingDirectory) {
        throw [System.IO.IOException]::new('PerfMon temporary work directory already exists.')
    }
    $null = New-Item -ItemType Directory -Path $workingDirectory -ErrorAction Stop
    $workingDirectoryItem = Get-Item -LiteralPath $workingDirectory -ErrorAction Stop
    if ($workingDirectoryItem -isnot [System.IO.DirectoryInfo] -or
        $workingDirectoryItem.Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
        throw [System.IO.InvalidDataException]::new('PerfMon temporary directory is unsafe.')
    }
    $blgPath = Join-Path $workingDirectory "$captureId.blg"
    $csvPath = Join-Path $workingDirectory "$captureId.csv"
    $collectorName = "SSASHC_$captureId"
    $counterPaths = @($CounterDefinitions | ForEach-Object {
            Get-SsasHealthPerfMonCounterPath -Counter $_ -InstanceName $InstanceName
        })
    if ($counterPaths.Count -eq 0 -or @($counterPaths | Select-Object -Unique).Count -ne $counterPaths.Count) {
        $null = Remove-Item -LiteralPath $workingDirectory -Recurse -Force -ErrorAction Stop
        throw [System.IO.InvalidDataException]::new('PerfMon capture profile is empty or contains duplicate paths.')
    }

    $maximumSampleRounds = [int]($DurationSeconds / $SampleIntervalSeconds)
    $duration = [TimeSpan]::FromSeconds($DurationSeconds).ToString('hh\:mm\:ss')
    $interval = [TimeSpan]::FromSeconds($SampleIntervalSeconds).ToString('hh\:mm\:ss')
    $creationAttempted = $false
    $startAttempted = $false
    $primaryError = $null
    $ownedCollectorCleanupFailed = $false
    $cleanupErrors = [System.Collections.Generic.List[string]]::new()
    $captureStartedAtUtc = [DateTime]::UtcNow
    $captureEndedAtUtc = $null
    $parsedCsv = $null
    try {
        try {
            $creationAttempted = $true
            $createArguments = @(
                'create', 'counter', $collectorName,
                '-f', 'bin', '-o', $blgPath,
                '-si', $interval, '-rf', $duration,
                '-sc', [string]$maximumSampleRounds,
                '-max', '8', '-m', '-y', '-c'
            ) + $counterPaths
            Invoke-SsasHealthPerfMonTool -ToolName 'logman.exe' -Arguments $createArguments

            $startAttempted = $true
            Invoke-SsasHealthPerfMonTool -ToolName 'logman.exe' -Arguments @('start', $collectorName)
            $captureStartedAtUtc = [DateTime]::UtcNow
            $remainingMilliseconds = $DurationSeconds * 1000
            while ($remainingMilliseconds -gt 0) {
                $waitMilliseconds = [int][Math]::Min(60000, $remainingMilliseconds)
                Wait-SsasHealthDeepDiveInterval `
                    -Milliseconds $waitMilliseconds `
                    -CancellationToken $CancellationToken
                $CancellationToken.ThrowIfCancellationRequested()
                $remainingMilliseconds -= $waitMilliseconds
            }
        }
        catch {
            $primaryError = if ($CancellationToken.IsCancellationRequested) {
                [System.OperationCanceledException]::new('Logman capture was cancelled.')
            }
            else {
                $_.Exception
            }
        }
        finally {
            if ($startAttempted) {
                try {
                    Invoke-SsasHealthPerfMonTool -ToolName 'logman.exe' -Arguments @('stop', $collectorName)
                }
                catch {
                    $cleanupErrors.Add($_.Exception.GetType().FullName)
                }
            }
            if ($creationAttempted) {
                try {
                    Invoke-SsasHealthPerfMonTool -ToolName 'logman.exe' -Arguments @('delete', $collectorName)
                }
                catch {
                    $cleanupErrors.Add($_.Exception.GetType().FullName)
                }
            }
            $captureEndedAtUtc = [DateTime]::UtcNow
        }

        if ($cleanupErrors.Count -gt 0) {
            $ownedCollectorCleanupFailed = $true
            $cleanupSummary = $cleanupErrors -join ', '
            if ($null -ne $primaryError) {
                throw [System.InvalidOperationException]::new(
                    "Logman capture failed ($($primaryError.GetType().FullName)) and owned collector cleanup failed ($cleanupSummary)."
                )
            }
            throw [System.InvalidOperationException]::new("Owned logman collector cleanup failed ($cleanupSummary).")
        }
        if ($null -ne $primaryError) {
            if ($primaryError -is [System.OperationCanceledException]) {
                throw [System.OperationCanceledException]::new('Logman capture was cancelled; the owned collector was stopped and deleted.')
            }
            throw [System.InvalidOperationException]::new("Logman capture failed ($($primaryError.GetType().FullName)); the owned collector was stopped and deleted.")
        }

        $blgItem = Get-Item -LiteralPath $blgPath -ErrorAction Stop
        if ($blgItem -isnot [System.IO.FileInfo] -or
            $blgItem.Attributes -band [System.IO.FileAttributes]::ReparsePoint -or
            $blgItem.Length -le 0 -or
            $blgItem.Length -gt 8388608) {
            throw [System.IO.InvalidDataException]::new('Logman did not produce a safe BLG within the approved size limit.')
        }
        Invoke-SsasHealthPerfMonTool -ToolName 'relog.exe' -Arguments @($blgPath, '-f', 'csv', '-o', $csvPath, '-y')
        $parsedCsv = ConvertFrom-SsasHealthPerfMonCsv `
            -Path $csvPath `
            -CounterDefinitions $CounterDefinitions `
            -InstanceName $InstanceName `
            -CollectorHostName $env:COMPUTERNAME `
            -MaximumSampleRounds $maximumSampleRounds `
            -CaptureStartedAtUtc $captureStartedAtUtc `
            -CaptureEndedAtUtc $captureEndedAtUtc
    }
    catch {
        $primaryError = if ($CancellationToken.IsCancellationRequested) {
            [System.OperationCanceledException]::new('Logman capture was cancelled.')
        }
        else {
            $_.Exception
        }
    }

    $temporaryCleanupError = $null
    try {
        Remove-Item -LiteralPath $workingDirectory -Recurse -Force -ErrorAction Stop
    }
    catch {
        $temporaryCleanupError = $_.Exception
    }
    if ($null -ne $temporaryCleanupError) {
        if ($null -ne $primaryError) {
            throw [System.InvalidOperationException]::new(
                "PerfMon processing failed ($($primaryError.GetType().FullName)) and temporary-file cleanup failed ($($temporaryCleanupError.GetType().FullName))."
            )
        }
        throw [System.IO.IOException]::new("PerfMon temporary-file cleanup failed ($($temporaryCleanupError.GetType().FullName)).")
    }
    if ($null -ne $primaryError) {
        if ($ownedCollectorCleanupFailed) {
            throw [System.InvalidOperationException]::new(
                "Logman capture or CSV processing failed ($($primaryError.GetType().FullName)) and owned collector cleanup failed."
            )
        }
        if ($primaryError -is [System.OperationCanceledException]) {
            throw [System.OperationCanceledException]::new('Logman capture was cancelled and temporary files were removed.')
        }
        throw [System.InvalidOperationException]::new("Logman capture or CSV processing failed ($($primaryError.GetType().FullName)).")
    }

    [pscustomobject]@{
        StartedAtUtc = $captureStartedAtUtc.ToString('o')
        EndedAtUtc = $captureEndedAtUtc.ToString('o')
        SampleRoundCount = $parsedCsv.SampleRoundCount
        Samples = @($parsedCsv.Samples)
        Failures = @($parsedCsv.Failures)
    }
}
