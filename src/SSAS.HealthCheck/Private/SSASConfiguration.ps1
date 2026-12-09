function ConvertFrom-SsasHealthSSASConfiguration {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [string] $ConfigurationXml,
        [AllowEmptyString()]
        [string] $LogText,
        [AllowEmptyString()]
        [string] $TimeZoneId,
        [ValidateSet('', 'Host', 'Supplied')]
        [string] $TimeZoneSource = ''
    )

    $policy = Get-SsasHealthPrivacyPolicy
    $settings = [System.Collections.Generic.List[object]]::new()
    $ignoredSettingCount = 0
    $configurationStatus = 'Succeeded'
    $configurationErrorCode = $null
    $xml = $null
    try {
        if ([string]::IsNullOrWhiteSpace($ConfigurationXml) -or
            [System.Text.Encoding]::UTF8.GetByteCount($ConfigurationXml) -gt 4194304) {
            throw [System.IO.InvalidDataException]::new('Configuration input is empty or oversized.')
        }
        $readerSettings = [System.Xml.XmlReaderSettings]::new()
        $readerSettings.DtdProcessing = [System.Xml.DtdProcessing]::Prohibit
        $readerSettings.XmlResolver = $null
        $readerSettings.MaxCharactersInDocument = 4194304
        $reader = [System.Xml.XmlReader]::Create([System.IO.StringReader]::new($ConfigurationXml), $readerSettings)
        try {
            $xml = [System.Xml.XmlDocument]::new()
            $xml.XmlResolver = $null
            $xml.Load($reader)
        }
        finally {
            $reader.Dispose()
        }
        if ($xml.DocumentElement.LocalName -cne 'ConfigurationSettings') {
            throw [System.IO.InvalidDataException]::new('Configuration root element is unsupported.')
        }
    }
    catch [System.Xml.XmlException] {
        $configurationStatus = 'Failed'
        $configurationErrorCode = 'InvalidConfigurationXml'
    }
    catch [System.IO.InvalidDataException] {
        $configurationStatus = 'Failed'
        $configurationErrorCode = 'InvalidConfigurationXml'
    }

    if ($configurationStatus -eq 'Succeeded') {
        $nodes = @($xml.DocumentElement.SelectNodes('.//*'))
        foreach ($allowlisted in @($policy.SsasConfigSettings)) {
            $matchingNodes = @($nodes | Where-Object { $_.LocalName -ceq [string]$allowlisted.Name })
            if ($matchingNodes.Count -eq 0) {
                continue
            }
            if ($matchingNodes.Count -ne 1) {
                $ignoredSettingCount++
                continue
            }
            $value = 0L
            if (-not [long]::TryParse(
                    [string]$matchingNodes[0].InnerText,
                    [System.Globalization.NumberStyles]::AllowLeadingSign,
                    [System.Globalization.CultureInfo]::InvariantCulture,
                    [ref]$value
                ) -or $value -lt -1 -or $value -gt 2147483647) {
                $ignoredSettingCount++
                continue
            }
            $settings.Add([pscustomobject]@{
                    Category = [string]$allowlisted.Category
                    Name = [string]$allowlisted.Name
                    Value = $value
                    Unit = [string]$allowlisted.Unit
                })
        }
        if ($ignoredSettingCount -gt 0) {
            $configurationStatus = 'Partial'
            $configurationErrorCode = 'UnsupportedAllowlistedSetting'
        }
    }

    $errorCount = 0
    $warningCount = 0
    $lineCount = 0
    $timestampedLineCount = 0
    $explicitOffsetTimestampCount = 0
    $convertedTimestamps = [System.Collections.Generic.List[DateTimeOffset]]::new()
    $unconvertedTimestampCount = 0
    $timeZone = $null
    if (-not [string]::IsNullOrWhiteSpace($TimeZoneId)) {
        try {
            $timeZone = [System.TimeZoneInfo]::FindSystemTimeZoneById($TimeZoneId)
        }
        catch [System.TimeZoneNotFoundException] {
            $timeZone = $null
        }
        catch [System.InvalidTimeZoneException] {
            $timeZone = $null
        }
        catch [System.ArgumentException] {
            $timeZone = $null
        }
    }
    $timestampPattern = [regex]::new(
        '^\s*(?<timestamp>\d{4}-\d{2}-\d{2}[ T]\d{2}:\d{2}:\d{2}(?:[.,]\d{1,7})?(?:Z|[+-]\d{2}:\d{2})?)',
        [System.Text.RegularExpressions.RegexOptions]::CultureInvariant
    )
    $lineReader = [System.IO.StringReader]::new($LogText)
    try {
        while ($null -ne ($line = $lineReader.ReadLine())) {
            $lineCount++
            if ([regex]::IsMatch($line, '\b(?:ERROR|FATAL)\b', [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)) {
                $errorCount++
            }
            if ([regex]::IsMatch($line, '\bWARN(?:ING)?\b', [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)) {
                $warningCount++
            }
            $match = $timestampPattern.Match($line)
            if (-not $match.Success) {
                continue
            }
            $timestampedLineCount++
            $timestampText = $match.Groups['timestamp'].Value.Replace(',', '.')
            $hasOffset = $timestampText -match '(?:Z|[+-]\d{2}:\d{2})$'
            if ($hasOffset) {
                $explicitOffsetTimestampCount++
                $timestamp = [DateTimeOffset]::MinValue
                if ([DateTimeOffset]::TryParse(
                        $timestampText,
                        [System.Globalization.CultureInfo]::InvariantCulture,
                        [System.Globalization.DateTimeStyles]::RoundtripKind,
                        [ref]$timestamp
                    )) {
                    $convertedTimestamps.Add($timestamp.ToUniversalTime())
                }
                else {
                    $unconvertedTimestampCount++
                }
                continue
            }

            $localTimestamp = [DateTime]::MinValue
            if (-not [DateTime]::TryParse(
                    $timestampText,
                    [System.Globalization.CultureInfo]::InvariantCulture,
                    [System.Globalization.DateTimeStyles]::None,
                    [ref]$localTimestamp
                )) {
                $unconvertedTimestampCount++
                continue
            }
            if ($null -eq $timeZone -or $timeZone.IsAmbiguousTime($localTimestamp) -or $timeZone.IsInvalidTime($localTimestamp)) {
                $unconvertedTimestampCount++
                continue
            }
            try {
                $convertedTimestamps.Add([System.TimeZoneInfo]::ConvertTimeToUtc($localTimestamp, $timeZone))
            }
            catch [System.ArgumentException] {
                $unconvertedTimestampCount++
            }
        }
    }
    finally {
        $lineReader.Dispose()
    }

    $firstTimestampUtc = $null
    $lastTimestampUtc = $null
    $timestampNormalization = 'Unknown'
    if ($timestampedLineCount -gt 0 -and $unconvertedTimestampCount -eq 0 -and
        $convertedTimestamps.Count -eq $timestampedLineCount) {
        $firstTimestampUtc = ([DateTimeOffset]$convertedTimestamps[0]).ToUniversalTime().ToString('o')
        $lastTimestampUtc = ([DateTimeOffset]$convertedTimestamps[$convertedTimestamps.Count - 1]).ToUniversalTime().ToString('o')
        $timestampNormalization = if ($explicitOffsetTimestampCount -eq $timestampedLineCount) {
            'ExplicitOffset'
        }
        elseif ($TimeZoneSource -eq 'Host' -and $null -ne $timeZone) {
            'HostTimeZone'
        }
        elseif ($TimeZoneSource -eq 'Supplied' -and $null -ne $timeZone) {
            'SuppliedTimeZone'
        }
        else {
            'ExplicitOffset'
        }
    }
    elseif ($timestampedLineCount -gt 0) {
        $timestampNormalization = if ($convertedTimestamps.Count -gt 0) { 'Partial' } else { 'Unknown' }
    }

    [pscustomobject]@{
        ConfigurationStatus = $configurationStatus
        ConfigurationErrorCode = $configurationErrorCode
        Settings = @($settings.ToArray())
        IgnoredSettingCount = $ignoredSettingCount
        LogStatus = 'Succeeded'
        LogErrorCode = $null
        LogSummary = [pscustomobject]@{
            LineCount = $lineCount
            ErrorCount = $errorCount
            WarningCount = $warningCount
            TimestampedLineCount = $timestampedLineCount
            FirstTimestampUtc = $firstTimestampUtc
            LastTimestampUtc = $lastTimestampUtc
            TimestampNormalization = $timestampNormalization
        }
    }
}

function Get-SsasHealthSSASConfigFileContent {
    [CmdletBinding()]
    param()

    $reader = {
        param($dataDirectory, $logDirectory)

        function Read-BoundedFile {
            param(
                [string] $Path,
                [long] $MaximumBytes
            )
            $stream = $null
            $textReader = $null
            try {
                if (-not [System.IO.Path]::IsPathRooted($Path) -or
                    $Path.StartsWith('\\?\', [System.StringComparison]::OrdinalIgnoreCase) -or
                    $Path.StartsWith('\\.\', [System.StringComparison]::OrdinalIgnoreCase) -or
                    $Path -match '[\x00-\x1f*?"<>|]') {
                    return [pscustomobject]@{ Status = 'Failed'; ErrorCode = 'InvalidTargetPath'; Content = $null }
                }
                $item = Get-Item -LiteralPath $Path -ErrorAction Stop
                if ($item -isnot [System.IO.FileInfo] -or
                    $item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
                    return [pscustomobject]@{ Status = 'Failed'; ErrorCode = 'UnsafeInputFile'; Content = $null }
                }
                if ($item.Length -gt $MaximumBytes) {
                    return [pscustomobject]@{ Status = 'Failed'; ErrorCode = 'InputFileTooLarge'; Content = $null }
                }
                $stream = [System.IO.File]::Open(
                    $item.FullName,
                    [System.IO.FileMode]::Open,
                    [System.IO.FileAccess]::Read,
                    [System.IO.FileShare]::Read
                )
                if ($stream.Length -gt $MaximumBytes) {
                    return [pscustomobject]@{ Status = 'Failed'; ErrorCode = 'InputFileTooLarge'; Content = $null }
                }
                $textReader = [System.IO.StreamReader]::new(
                    $stream,
                    [System.Text.Encoding]::UTF8,
                    $true,
                    4096,
                    $true
                )
                [pscustomobject]@{
                    Status = 'Succeeded'
                    ErrorCode = $null
                    Content = $textReader.ReadToEnd()
                }
            }
            catch [System.UnauthorizedAccessException] {
                [pscustomobject]@{ Status = 'Failed'; ErrorCode = 'AccessDenied'; Content = $null }
            }
            catch [System.IO.IOException] {
                [pscustomobject]@{ Status = 'Failed'; ErrorCode = 'FileReadFailed'; Content = $null }
            }
            catch [System.Management.Automation.ItemNotFoundException] {
                [pscustomobject]@{ Status = 'Failed'; ErrorCode = 'FileReadFailed'; Content = $null }
            }
            catch [System.ArgumentException] {
                [pscustomobject]@{ Status = 'Failed'; ErrorCode = 'InvalidTargetPath'; Content = $null }
            }
            finally {
                if ($null -ne $textReader) {
                    $textReader.Dispose()
                }
                if ($null -ne $stream) {
                    $stream.Dispose()
                }
            }
        }

        $expandedDataDirectory = [System.Environment]::ExpandEnvironmentVariables([string]$dataDirectory)
        $expandedLogDirectory = [System.Environment]::ExpandEnvironmentVariables([string]$logDirectory)
        $configurationCandidates = [System.Collections.Generic.List[string]]::new()
        if ([System.IO.Path]::IsPathRooted($expandedDataDirectory) -and
            -not $expandedDataDirectory.StartsWith('\\?\', [System.StringComparison]::OrdinalIgnoreCase) -and
            -not $expandedDataDirectory.StartsWith('\\.\', [System.StringComparison]::OrdinalIgnoreCase)) {
            $normalizedDataDirectory = [System.IO.Path]::GetFullPath($expandedDataDirectory)
            $configurationCandidates.Add((Join-Path $normalizedDataDirectory 'Config\msmdsrv.ini'))
            if ([System.IO.Path]::GetFileName($normalizedDataDirectory.TrimEnd('\')) -ieq 'Data') {
                $configurationCandidates.Add((Join-Path (Split-Path -Parent $normalizedDataDirectory) 'Config\msmdsrv.ini'))
            }
        }
        $configurationResult = $null
        foreach ($candidate in $configurationCandidates) {
            $configurationResult = Read-BoundedFile -Path $candidate -MaximumBytes 4194304
            if ($configurationResult.Status -eq 'Succeeded') {
                break
            }
        }
        if ($null -eq $configurationResult) {
            $configurationResult = [pscustomobject]@{ Status = 'Failed'; ErrorCode = 'InvalidTargetPath'; Content = $null }
        }
        $logPath = if ([System.IO.Path]::IsPathRooted($expandedLogDirectory) -and
            -not $expandedLogDirectory.StartsWith('\\?\', [System.StringComparison]::OrdinalIgnoreCase) -and
            -not $expandedLogDirectory.StartsWith('\\.\', [System.StringComparison]::OrdinalIgnoreCase)) {
            Join-Path ([System.IO.Path]::GetFullPath($expandedLogDirectory)) 'msmdsrv.log'
        }
        else {
            ''
        }
        $logResult = if ($logPath) {
            Read-BoundedFile -Path $logPath -MaximumBytes 16777216
        }
        else {
            [pscustomobject]@{ Status = 'Failed'; ErrorCode = 'InvalidTargetPath'; Content = $null }
        }
        [pscustomobject]@{
            Configuration = $configurationResult
            Log = $logResult
            TimeZoneId = [System.TimeZoneInfo]::Local.Id
        }
    }
    $reader
}

function Test-SsasHealthConfigSourcePath {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Path,
        [Parameter(Mandatory)]
        [long] $MaximumBytes
    )

    $fullPath = Get-SsasHealthFullPath -Path $Path
    if (-not (Test-Path -LiteralPath $fullPath -PathType Leaf)) {
        throw [System.IO.FileNotFoundException]::new('An offline SSAS configuration input file is missing.')
    }
    $item = Get-Item -LiteralPath $fullPath -ErrorAction Stop
    if ($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
        throw [System.IO.InvalidDataException]::new('Offline SSAS configuration inputs cannot be symbolic links or reparse points.')
    }
    if ($item.Length -gt $MaximumBytes) {
        throw [System.IO.InvalidDataException]::new('An offline SSAS configuration input exceeds its size limit.')
    }
    $fullPath
}

function Read-SsasHealthConfigSourceText {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Path,
        [Parameter(Mandatory)]
        [long] $MaximumBytes
    )

    $stream = [System.IO.File]::Open(
        $Path,
        [System.IO.FileMode]::Open,
        [System.IO.FileAccess]::Read,
        [System.IO.FileShare]::Read
    )
    try {
        if ($stream.Length -gt $MaximumBytes) {
            throw [System.IO.InvalidDataException]::new('An offline SSAS configuration input exceeds its size limit.')
        }
        $reader = [System.IO.StreamReader]::new(
            $stream,
            [System.Text.Encoding]::UTF8,
            $true,
            4096,
            $true
        )
        try {
            $reader.ReadToEnd()
        }
        finally {
            $reader.Dispose()
        }
    }
    finally {
        $stream.Dispose()
    }
}
