function Get-SsasHealthXEventCapturePath {
    # Bind a bounded output to validated run/server/engine identity and prevent overwriting captures.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $OutputRoot,
        [Parameter(Mandatory)]
        [ValidatePattern('^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$')]
        [string] $RunId,
        [Parameter(Mandatory)]
        [ValidatePattern('^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$')]
        [string] $ServerId,
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string] $InstanceId,
        [Parameter(Mandatory)]
        [ValidateSet('SSAS', 'SqlServer')]
        [string] $Engine
    )

    $root = Get-SsasHealthFullPath -Path $OutputRoot
    if (-not (Test-Path -LiteralPath $root -PathType Container)) {
        throw [System.IO.DirectoryNotFoundException]::new("Evidence staging directory does not exist: $root")
    }
    if ((Get-Item -LiteralPath $root -ErrorAction Stop).Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
        throw [System.IO.InvalidDataException]::new('Evidence staging directory cannot be a symbolic link or reparse point.')
    }

    foreach ($inputName in @('package.json', 'inventory.csv')) {
        $inputPath = Join-Path $root $inputName
        if (-not (Test-Path -LiteralPath $inputPath -PathType Leaf)) {
            throw [System.IO.FileNotFoundException]::new("Required Direct package input is missing: $inputName")
        }
        if ((Get-Item -LiteralPath $inputPath -ErrorAction Stop).Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
            throw [System.IO.InvalidDataException]::new("Direct package input cannot be a symbolic link or reparse point: $inputName")
        }
    }
    if (Test-Path -LiteralPath (Join-Path $root 'manifest.json')) {
        throw [System.IO.InvalidDataException]::new('XEvents evidence must be added before the Direct package is sealed.')
    }

    $packagePath = Join-Path $root 'package.json'
    $package = Read-SsasHealthJson -Path $packagePath
    if ([string]$package.PackageSchemaVersion -cne '1.0.0' -or
        [string]$package.RunId -cne $RunId -or
        [string]$package.CollectionMode -cne 'Direct') {
        throw [System.IO.InvalidDataException]::new('XEvents capture requires matching Direct package metadata.')
    }

    $inventory = Read-SsasHealthInventory -Path (Join-Path $root 'inventory.csv')
    $inventoryServer = @($inventory | Where-Object { [string]$_.ServerId -ceq $ServerId })
    if ($inventoryServer.Count -ne 1 -or [string]$inventoryServer[0].InstanceId -cne $InstanceId) {
        throw [System.IO.InvalidDataException]::new('XEvents server and instance identifiers must match one inventory row.')
    }

    $relativeDirectory = "runs/$RunId/$ServerId/xevents"
    $directory = $root
    foreach ($segment in @('runs', $RunId, $ServerId, 'xevents')) {
        $directory = Join-Path $directory $segment
        if (Test-Path -LiteralPath $directory) {
            $item = Get-Item -LiteralPath $directory -ErrorAction Stop
            if ($item -isnot [System.IO.DirectoryInfo] -or $item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
                throw [System.IO.InvalidDataException]::new('XEvents output path contains a non-directory or reparse point.')
            }
        }
    }

    $fileName = if ($Engine -eq 'SSAS') { 'ssas-xevents.json' } else { 'sqlserver-xevents.json' }
    $outputPath = Join-Path $directory $fileName
    if (Test-Path -LiteralPath $outputPath) {
        throw [System.IO.IOException]::new('XEvents output already exists; refusing to overwrite it.')
    }

    [pscustomobject]@{
        Root = $root
        Directory = $directory
        OutputPath = $outputPath
        RelativePath = "$relativeDirectory/$fileName"
    }
}

function Wait-SsasHealthXEventCaptureDuration {
    # Observe cancellation during the capture wait; in-flight engine requests remain synchronous.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateRange(1, 300)]
        [int] $DurationSeconds,
        [System.Threading.CancellationToken] $CancellationToken = [System.Threading.CancellationToken]::None
    )

    $deadlineUtc = [DateTime]::UtcNow.AddSeconds($DurationSeconds)
    while ([DateTime]::UtcNow -lt $deadlineUtc) {
        if ($CancellationToken.IsCancellationRequested) {
            throw [System.OperationCanceledException]::new('XEvents capture was cancelled.')
        }
        $remainingMilliseconds = [int][Math]::Ceiling(($deadlineUtc - [DateTime]::UtcNow).TotalMilliseconds)
        [System.Threading.Thread]::Sleep([Math]::Min(100, [Math]::Max(1, $remainingMilliseconds)))
    }
    if ($CancellationToken.IsCancellationRequested) {
        throw [System.OperationCanceledException]::new('XEvents capture was cancelled.')
    }
}

function ConvertTo-SsasHealthXEventXmlDocument {
    # Parse engine XML as data with DTD/external resolution disabled; never execute its contents.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string] $Xml
    )

    if ($Xml.Length -gt 8388608) {
        throw [System.IO.InvalidDataException]::new('XEvents response exceeds the in-memory XML size limit.')
    }

    $settings = [System.Xml.XmlReaderSettings]::new()
    $settings.DtdProcessing = [System.Xml.DtdProcessing]::Prohibit
    $settings.XmlResolver = $null
    $settings.MaxCharactersInDocument = 8388608
    $settings.MaxCharactersFromEntities = 0
    $stringReader = [System.IO.StringReader]::new($Xml)
    $reader = $null
    try {
        $reader = [System.Xml.XmlReader]::Create($stringReader, $settings)
        $document = [System.Xml.XmlDocument]::new()
        $document.XmlResolver = $null
        $document.Load($reader)
        $document
    }
    finally {
        if ($null -ne $reader) {
            $reader.Dispose()
        }
        $stringReader.Dispose()
    }
}

function Get-SsasHealthXEventXmlValue {
    # Read one XML field; structural validation remains with the owning parser.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [System.Xml.XmlNode] $Node,
        [Parameter(Mandatory)]
        [ValidateSet('SESSION_NAME', 'EVENT_NAME', 'EVENT_CREATION_TIME')]
        [string] $ElementName
    )

    $element = $Node.SelectSingleNode("./*[local-name()='$ElementName']")
    if ($null -eq $element) {
        return $null
    }
    $element.InnerText
}

function ConvertFrom-SsasHealthSSASXEventRow {
    # Keep only owned-session event names/timestamps and reject unapproved event metadata.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string] $Xml,
        [Parameter(Mandatory)]
        [ValidatePattern('^SsasHealth_XE_[A-F0-9]{32}$')]
        [string] $SessionName
    )

    $allowedEvents = @{
        'auditserverstartsandstops' = 'AuditServerStartsAndStops'
    }
    $document = ConvertTo-SsasHealthXEventXmlDocument -Xml $Xml
    $events = [System.Collections.Generic.List[object]]::new()
    $rejectedEventCount = 0
    $truncated = $false
    foreach ($row in $document.SelectNodes("//*[local-name()='row']")) {
        $rowSession = Get-SsasHealthXEventXmlValue -Node $row -ElementName 'SESSION_NAME'
        if ($rowSession -cne $SessionName) {
            continue
        }

        $eventName = Get-SsasHealthXEventXmlValue -Node $row -ElementName 'EVENT_NAME'
        $canonicalName = if ($null -ne $eventName) { $allowedEvents[[string]$eventName] } else { $null }
        $timestampText = Get-SsasHealthXEventXmlValue -Node $row -ElementName 'EVENT_CREATION_TIME'
        $timestamp = [DateTimeOffset]::MinValue
        if (-not $canonicalName -or
            -not [DateTimeOffset]::TryParse(
                [string]$timestampText,
                [System.Globalization.CultureInfo]::InvariantCulture,
                [System.Globalization.DateTimeStyles]::AssumeUniversal,
                [ref]$timestamp
            )) {
            $rejectedEventCount++
            continue
        }

        if ($events.Count -ge 2500) {
            $truncated = $true
            continue
        }
        $events.Add([pscustomobject][ordered]@{
                EventName = $canonicalName
                EventTimeUtc = $timestamp.ToUniversalTime().ToString('o')
            })
    }

    [pscustomobject]@{
        Events = @($events | Sort-Object EventTimeUtc, EventName)
        RejectedEventCount = $rejectedEventCount
        Truncated = $truncated
        BufferDroppedEventCount = $null
        BufferTruncated = $null
    }
}

function Get-SsasHealthSqlXEventDataValue {
    # Select a single SQL event data value/text without copying arbitrary actions or payloads.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [System.Xml.XmlNode] $EventNode,
        [Parameter(Mandatory)]
        [ValidateSet('wait_type', 'duration', 'signal_duration', 'opcode')]
        [string] $FieldName,
        [switch] $PreferText
    )

    foreach ($dataNode in $EventNode.SelectNodes("./*[local-name()='data']")) {
        $nameAttribute = $dataNode.Attributes['name']
        if ($null -eq $nameAttribute) {
            throw [System.IO.InvalidDataException]::new('SQL Server XEvents data field is missing its name attribute.')
        }
        if ([string]$nameAttribute.Value -cne $FieldName) {
            continue
        }
        $childName = if ($PreferText) { 'text' } else { 'value' }
        $valueNode = $dataNode.SelectSingleNode("./*[local-name()='$childName']")
        if ($null -eq $valueNode -and $PreferText) {
            $valueNode = $dataNode.SelectSingleNode("./*[local-name()='value']")
        }
        if ($null -ne $valueNode) {
            return $valueNode.InnerText
        }
        return $null
    }
    $null
}

function ConvertFrom-SsasHealthSqlXEventTarget {
    # Project approved wait fields while retaining explicit truncation/loss accounting.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string] $TargetData
    )

    $document = ConvertTo-SsasHealthXEventXmlDocument -Xml $TargetData
    $root = $document.DocumentElement
    if ($null -eq $root -or $root.LocalName -cne 'RingBufferTarget') {
        throw [System.IO.InvalidDataException]::new('SQL Server XEvents response is not a ring-buffer target.')
    }
    $droppedCount = $null
    if ($null -ne $root.Attributes['droppedCount']) {
        $parsedDroppedCount = 0L
        if (-not [long]::TryParse(
                $root.Attributes['droppedCount'].Value,
                [System.Globalization.NumberStyles]::Integer,
                [System.Globalization.CultureInfo]::InvariantCulture,
                [ref]$parsedDroppedCount
            ) -or $parsedDroppedCount -lt 0) {
            throw [System.IO.InvalidDataException]::new('SQL Server XEvents ring-buffer drop count is invalid.')
        }
        $droppedCount = $parsedDroppedCount
    }

    $bufferTruncated = $null
    if ($null -ne $root.Attributes['truncated']) {
        $truncatedValue = [string]$root.Attributes['truncated'].Value
        if ($truncatedValue -notin @('0', '1', 'false', 'true')) {
            throw [System.IO.InvalidDataException]::new('SQL Server XEvents ring-buffer truncated indicator is invalid.')
        }
        $bufferTruncated = $truncatedValue -in @('1', 'true')
    }

    $events = [System.Collections.Generic.List[object]]::new()
    $rejectedEventCount = 0
    $truncatedByOutputLimit = $false
    foreach ($eventNode in $document.SelectNodes("//*[local-name()='event']")) {
        $eventNameAttribute = $eventNode.Attributes['name']
        $timestampAttribute = $eventNode.Attributes['timestamp']
        if ($null -eq $eventNameAttribute -or $null -eq $timestampAttribute) {
            throw [System.IO.InvalidDataException]::new('SQL Server XEvents event is missing its name or timestamp attribute.')
        }
        if ([string]$eventNameAttribute.Value -ine 'wait_info') {
            $rejectedEventCount++
            continue
        }

        $timestamp = [DateTimeOffset]::MinValue
        $timestampText = [string]$timestampAttribute.Value
        $waitType = Get-SsasHealthSqlXEventDataValue -EventNode $eventNode -FieldName 'wait_type' -PreferText
        $durationText = Get-SsasHealthSqlXEventDataValue -EventNode $eventNode -FieldName 'duration'
        $signalDurationText = Get-SsasHealthSqlXEventDataValue -EventNode $eventNode -FieldName 'signal_duration'
        $opcodeText = Get-SsasHealthSqlXEventDataValue -EventNode $eventNode -FieldName 'opcode'
        $duration = 0L
        $signalDuration = 0L
        $opcode = 0L
        $valid = [DateTimeOffset]::TryParse(
            $timestampText,
            [System.Globalization.CultureInfo]::InvariantCulture,
            [System.Globalization.DateTimeStyles]::AssumeUniversal,
            [ref]$timestamp
        ) -and
        [long]::TryParse([string]$durationText, [System.Globalization.NumberStyles]::Integer, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$duration) -and
        [long]::TryParse([string]$signalDurationText, [System.Globalization.NumberStyles]::Integer, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$signalDuration) -and
        [long]::TryParse([string]$opcodeText, [System.Globalization.NumberStyles]::Integer, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$opcode) -and
        [string]$waitType -match '^[A-Za-z0-9_]{1,128}$' -and
        $duration -ge 0 -and $signalDuration -ge 0 -and $opcode -ge 0
        if (-not $valid) {
            $rejectedEventCount++
            continue
        }

        if ($events.Count -ge 2500) {
            $truncatedByOutputLimit = $true
            continue
        }
        $events.Add([pscustomobject][ordered]@{
                EventName = 'wait_info'
                EventTimeUtc = $timestamp.ToUniversalTime().ToString('o')
                WaitType = [string]$waitType
                DurationMs = $duration
                SignalDurationMs = $signalDuration
                Opcode = $opcode
            })
    }

    [pscustomobject]@{
        Events = @($events | Sort-Object EventTimeUtc, WaitType)
        RejectedEventCount = $rejectedEventCount
        Truncated = $truncatedByOutputLimit
        BufferDroppedEventCount = $droppedCount
        BufferTruncated = $bufferTruncated
    }
}

function Write-SsasHealthXEventEvidence {
    # Schema/size-check staged metadata before atomic publication; this never creates engine sessions.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Evidence,
        [Parameter(Mandatory)]
        [string] $OutputPath
    )

    $outputDirectory = Split-Path -Parent $OutputPath
    if (-not (Test-Path -LiteralPath $outputDirectory -PathType Container)) {
        $null = New-Item -ItemType Directory -Path $outputDirectory -Force -ErrorAction Stop
    }
    $temporaryPath = Join-Path $outputDirectory ".$([guid]::NewGuid().ToString('N')).tmp"
    try {
        $json = ConvertTo-Json -InputObject $Evidence -Depth 20
        $bytes = [System.Text.Encoding]::UTF8.GetByteCount($json)
        if ($bytes -gt 1048576) {
            throw [System.IO.InvalidDataException]::new('XEvents evidence exceeds the 1 MiB output limit.')
        }
        [System.IO.File]::WriteAllText(
            $temporaryPath,
            $json + [Environment]::NewLine,
            [System.Text.UTF8Encoding]::new($false)
        )
        $schemaPath = Join-Path $PSScriptRoot '../../../schemas/raw/xevent-evidence.schema.json'
        if (-not (Test-Json -LiteralPath $temporaryPath -SchemaFile $schemaPath -ErrorAction Stop)) {
            throw [System.IO.InvalidDataException]::new('XEvents evidence does not match its output schema.')
        }
        if (Test-Path -LiteralPath $OutputPath) {
            throw [System.IO.IOException]::new('XEvents output already exists; refusing to overwrite it.')
        }
        Move-Item -LiteralPath $temporaryPath -Destination $OutputPath -ErrorAction Stop
    }
    finally {
        if (Test-Path -LiteralPath $temporaryPath) {
            Remove-Item -LiteralPath $temporaryPath -Force -ErrorAction Stop
        }
    }
}
