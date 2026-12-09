function Get-SsasHealthFullPath {
    # Normalize paths; containment and reparse-point validation belong to the owning operation.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Path
    )

    [System.IO.Path]::GetFullPath($Path)
}

function Get-SsasHealthSha256 {
    # Hash literal file bytes; callers validate identity and paths before accepting the digest.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Path
    )

    (Get-FileHash -LiteralPath $Path -Algorithm SHA256 -ErrorAction Stop).Hash.ToLowerInvariant()
}

function Write-SsasHealthJson {
    # Serialize trusted projected data as UTF-8; this helper does not sanitize an arbitrary payload.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $InputObject,
        [Parameter(Mandatory)]
        [string] $Path
    )

    $parent = Split-Path -Parent $Path
    if (-not (Test-Path -LiteralPath $parent -PathType Container)) {
        $null = New-Item -ItemType Directory -Path $parent -Force -ErrorAction Stop
    }

    $json = ConvertTo-Json -InputObject $InputObject -Depth 100
    [System.IO.File]::WriteAllText($Path, $json + [Environment]::NewLine, [System.Text.UTF8Encoding]::new($false))
}

function Get-SsasHealthRelativePath {
    # Reject paths outside the package root before producing the portable manifest path.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Root,
        [Parameter(Mandatory)]
        [string] $Path
    )

    $rootFull = (Get-SsasHealthFullPath -Path $Root).TrimEnd([System.IO.Path]::DirectorySeparatorChar, [System.IO.Path]::AltDirectorySeparatorChar) + [System.IO.Path]::DirectorySeparatorChar
    $pathFull = Get-SsasHealthFullPath -Path $Path
    if (-not $pathFull.StartsWith($rootFull, [System.StringComparison]::OrdinalIgnoreCase)) {
        throw "Artifact path is outside the package root: $Path"
    }

    [System.IO.Path]::GetRelativePath($rootFull, $pathFull).Replace('\', '/')
}

function Test-SsasHealthSafeRelativePath {
    # Screening predicate only; import also checks containment, file type and parent links.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Path
    )

    if ([string]::IsNullOrWhiteSpace($Path) -or
        [System.IO.Path]::IsPathRooted($Path) -or
        $Path.Contains(':') -or
        $Path -match '(^|[\\/])\.\.([\\/]|$)' -or
        $Path -match '(^|[\\/])\.([\\/]|$)') {
        return $false
    }

    return $true
}

function Read-SsasHealthJson {
    # Deserialize data without executing it; role-specific schema validation is a separate step.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Path
    )

    try {
        Get-Content -LiteralPath $Path -Raw -ErrorAction Stop | ConvertFrom-Json -AsHashtable -Depth 100 -ErrorAction Stop
    }
    catch {
        $exception = [System.IO.InvalidDataException]::new("Invalid JSON file '$Path'.", $_.Exception)
        throw $exception
    }
}

function Get-SsasHealthArtifactKind {
    # Classify reviewed path segments; a kind alone does not establish evidence eligibility.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $RelativePath
    )

    $normalized = $RelativePath.ToLowerInvariant()
    foreach ($segment in @('ssas/dmv', 'ssas/config', 'ssas/model', 'host', 'jobs', 'perf', 'azure', 'xevents', 'deepdive', 'notes')) {
        if ($normalized.StartsWith($segment + '/') -or $normalized.Contains('/' + $segment + '/')) {
            return $segment
        }
    }

    'other'
}

function Get-SsasHealthExplicitEvidenceTimestamp {
    # Use known explicit offset-bearing timestamps only, never filesystem mtime as collection time.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Path,
        [Parameter(Mandatory)]
        [string] $RelativePath
    )

    $result = @{
        CollectedAtUtc = $null
        OriginalTimestamp = $null
        OriginalTimeZone = $null
        OriginalUtcOffset = $null
        TimestampStatus = 'NotInspected'
        TimestampSourceField = $null
    }
    $normalizedPath = $RelativePath.Replace('\', '/')
    $isDmvSnapshot = $normalizedPath -match '(?i)/deepdive/dmv-snapshots-[0-9a-f]{32}\.json$'
    $timestampField = if ($normalizedPath -match '(?i)/collection-status\.json$') {
        'EndedAtUtc'
    }
    elseif ($isDmvSnapshot) {
        'EndedAtUtc'
    }
    elseif ($normalizedPath -match '(?i)/(host-config|storage-config|collector-status|config-summary)\.json$') {
        'CollectedAtUtc'
    }
    elseif ($normalizedPath -match '(?i)/(performance-counters|sql-agent)\.json$') {
        'CapturedAtUtc'
    }
    else {
        return $result
    }

    $item = Get-Item -LiteralPath $Path -ErrorAction Stop
    $timestampInspectionLimit = if ($isDmvSnapshot) { 8MB } else { 1MB }
    if ($item.Length -gt $timestampInspectionLimit) {
        $result.TimestampStatus = 'Uninspected'
        return $result
    }
    $document = $null
    try {
        $json = [System.IO.File]::ReadAllText($Path)
        $options = [System.Text.Json.JsonDocumentOptions]::new()
        $options.MaxDepth = 100
        $document = [System.Text.Json.JsonDocument]::Parse($json, $options)
    }
    catch [System.Text.Json.JsonException] {
        $result.TimestampStatus = 'Invalid'
        $result.TimestampSourceField = $timestampField
        return $result
    }
    try {
        $rootElement = $document.RootElement
        $timestampElement = [System.Text.Json.JsonElement]::new()
        if ($rootElement.ValueKind -ne [System.Text.Json.JsonValueKind]::Object -or
            -not $rootElement.TryGetProperty($timestampField, [ref]$timestampElement) -or
            $timestampElement.ValueKind -eq [System.Text.Json.JsonValueKind]::Null) {
            $result.TimestampStatus = 'Missing'
            $result.TimestampSourceField = $timestampField
            return $result
        }
        if ($timestampElement.ValueKind -ne [System.Text.Json.JsonValueKind]::String) {
            $result.TimestampStatus = 'Invalid'
            $result.TimestampSourceField = $timestampField
            return $result
        }
        $rawTimestamp = $timestampElement.GetString()
    }
    finally {
        $document.Dispose()
    }

    $result.OriginalTimestamp = $rawTimestamp
    $result.TimestampSourceField = $timestampField
    if ($rawTimestamp -notmatch '(?i)(Z|[+-]\d{2}:\d{2})$') {
        $result.TimestampStatus = 'Invalid'
        return $result
    }

    $parsedTimestamp = [DateTimeOffset]::MinValue
    $parsed = [DateTimeOffset]::TryParse(
        $rawTimestamp,
        [System.Globalization.CultureInfo]::InvariantCulture,
        [System.Globalization.DateTimeStyles]::RoundtripKind,
        [ref]$parsedTimestamp
    )
    if (-not $parsed) {
        $result.TimestampStatus = 'Invalid'
        return $result
    }

    $result.CollectedAtUtc = $parsedTimestamp.UtcDateTime.ToString('o', [System.Globalization.CultureInfo]::InvariantCulture)
    $result.OriginalUtcOffset = $parsedTimestamp.ToString('zzz', [System.Globalization.CultureInfo]::InvariantCulture)
    $result.TimestampStatus = 'DeclaredValid'
    $result
}

function Assert-SsasHealthManifestTimestampState {
    # Reject timestamp claims inconsistent with their original source, offset, or declared status.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [System.Collections.IDictionary] $Artifact,
        [AllowNull()]
        [string] $RawOriginalTimestamp
    )

    foreach ($field in @('CollectedAtUtc', 'FileLastWriteTimeUtc')) {
        if ($Artifact.Contains($field) -and $null -ne $Artifact[$field]) {
            $rawValue = $Artifact[$field]
            if ($rawValue -is [DateTime]) {
                if ($rawValue.Kind -ne [DateTimeKind]::Utc) {
                    throw [System.IO.InvalidDataException]::new("Manifest timestamp '$field' must be UTC.")
                }
                $parsed = [DateTimeOffset]$rawValue
            }
            elseif ($rawValue -is [DateTimeOffset]) {
                $parsed = $rawValue
            }
            else {
                $value = [string]$rawValue
                if ($value -notmatch '(?i)(Z|[+-]\d{2}:\d{2})$') {
                    throw [System.IO.InvalidDataException]::new("Manifest timestamp '$field' requires an explicit UTC or numeric offset.")
                }
                $parsed = [DateTimeOffset]::MinValue
                if (-not [DateTimeOffset]::TryParse(
                        $value,
                        [System.Globalization.CultureInfo]::InvariantCulture,
                        [System.Globalization.DateTimeStyles]::RoundtripKind,
                        [ref]$parsed
                    )) {
                    throw [System.IO.InvalidDataException]::new("Manifest timestamp '$field' is invalid.")
                }
            }
            if ($field -eq 'CollectedAtUtc' -and $parsed.Offset -ne [TimeSpan]::Zero) {
                throw [System.IO.InvalidDataException]::new('CollectedAtUtc must be normalized to UTC.')
            }
        }
    }

    if (-not $Artifact.Contains('TimestampStatus')) {
        return
    }
    $timestampStatus = [string]$Artifact.TimestampStatus
    if ($timestampStatus -notin @('DeclaredValid', 'Missing', 'Invalid', 'Uninspected', 'NotInspected')) {
        throw [System.IO.InvalidDataException]::new('Manifest TimestampStatus is unsupported.')
    }
    if ($timestampStatus -eq 'DeclaredValid') {
        if ($null -eq $Artifact.CollectedAtUtc -or
            [string]::IsNullOrWhiteSpace([string]$Artifact.TimestampSourceField) -or
            [string]::IsNullOrWhiteSpace([string]$Artifact.OriginalTimestamp)) {
            throw [System.IO.InvalidDataException]::new('DeclaredValid timestamp metadata is incomplete.')
        }
        $originalTimestamp = if ($PSBoundParameters.ContainsKey('RawOriginalTimestamp')) {
            $RawOriginalTimestamp
        }
        else {
            [string]$Artifact.OriginalTimestamp
        }
        $original = [DateTimeOffset]::MinValue
        if (-not [DateTimeOffset]::TryParse(
                $originalTimestamp,
                [System.Globalization.CultureInfo]::InvariantCulture,
                [System.Globalization.DateTimeStyles]::RoundtripKind,
                [ref]$original
            ) -or $original.ToUniversalTime().ToString('o') -ne ([DateTimeOffset]$Artifact.CollectedAtUtc).ToUniversalTime().ToString('o') -or
            [string]$Artifact.OriginalUtcOffset -cne $original.ToString('zzz', [System.Globalization.CultureInfo]::InvariantCulture)) {
            throw [System.IO.InvalidDataException]::new('Original and normalized timestamp metadata are inconsistent.')
        }
    }
    elseif ($null -ne $Artifact.CollectedAtUtc) {
        throw [System.IO.InvalidDataException]::new('A timestamp without a valid declared source must not be used as CollectedAtUtc.')
    }
}

function Get-SsasHealthRawEvidenceSchemaPath {
    # Resolve known raw artifact roles to installed schemas, never an evidence-supplied schema path.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $RelativePath
    )

    $normalized = $RelativePath.Replace('\', '/')
    $schemaName = switch -Regex ($normalized) {
        '(?i)^runs/[^/]+/[^/]+/host/host-config\.json$' { 'windows-host-config.schema.json'; break }
        '(?i)^runs/[^/]+/[^/]+/host/storage-config\.json$' { 'windows-storage-config.schema.json'; break }
        '(?i)^runs/[^/]+/[^/]+/host/collector-status\.json$' { 'windows-host-collector-status.schema.json'; break }
        '(?i)^runs/[^/]+/[^/]+/perf/performance-counters\.json$' { 'windows-perf-evidence.schema.json'; break }
        '(?i)^runs/[^/]+/[^/]+/perf/deep-dive/deep-dive-perfmon-[0-9a-f]{32}\.json$' { 'windows-deep-dive-perfmon.schema.json'; break }
        '(?i)^runs/[^/]+/[^/]+/azure/vm-inventory\.json$' { 'azure-vm-evidence.schema.json'; break }
        '(?i)^runs/[^/]+/[^/]+/azure/monitor-metrics\.json$' { 'azure-monitor-metrics.schema.json'; break }
        '(?i)^runs/[^/]+/[^/]+/azure/disks\.json$' { 'azure-disks.schema.json'; break }
        '(?i)^runs/[^/]+/[^/]+/azure/network\.json$' { 'azure-network.schema.json'; break }
        '(?i)^runs/[^/]+/[^/]+/azure/extensions\.json$' { 'azure-extensions.schema.json'; break }
        '(?i)^runs/[^/]+/[^/]+/jobs/sql-agent\.json$' { 'sql-agent-evidence.schema.json'; break }
        '(?i)^runs/[^/]+/[^/]+/xevents/(ssas|sqlserver)-xevents\.json$' { 'xevent-evidence.schema.json'; break }
        '(?i)^runs/[^/]+/[^/]+/deepdive/dmv-snapshots-[0-9a-f]{32}\.json$' { 'ssas-dmv-snapshots.schema.json'; break }
        '(?i)^runs/[^/]+/[^/]+/ssas/dmv/collector-status\.json$' { 'ssas-dmv-collector-status.schema.json'; break }
        '(?i)^runs/[^/]+/[^/]+/ssas/config/config-summary\.json$' { 'ssas-config-evidence.schema.json'; break }
        '(?i)^runs/[^/]+/[^/]+/collection-status\.json$' { 'direct-run-status.schema.json'; break }
        default { $null }
    }
    if ($schemaName) {
        Join-Path $PSScriptRoot "../../../schemas/raw/$schemaName"
    }
}

function Read-SsasHealthInventory {
    # Require unique safe server IDs and known platforms before callers partition evidence.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string] $Path
    )

    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        throw [System.IO.FileNotFoundException]::new("Inventory file is missing: $Path")
    }
    if ((Get-Item -LiteralPath $Path -ErrorAction Stop).Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
        throw [System.IO.InvalidDataException]::new('Inventory cannot be a symbolic link or reparse point.')
    }

    $inventory = @(Import-Csv -LiteralPath $Path -ErrorAction Stop)
    if ($inventory.Count -eq 0) {
        throw [System.IO.InvalidDataException]::new('Inventory must contain at least one server.')
    }
    $requiredColumns = @('ServerId', 'InstanceId', 'Platform')
    $columns = @($inventory[0].PSObject.Properties.Name)
    foreach ($column in $requiredColumns) {
        if ($column -notin $columns) {
            throw [System.IO.InvalidDataException]::new("Inventory is missing required column '$column'.")
        }
    }

    $seenServerIds = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($server in $inventory) {
        $serverId = [string]$server.ServerId
        if ($serverId -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$' -or
            [string]::IsNullOrWhiteSpace([string]$server.InstanceId) -or
            [string]$server.Platform -notin @('OnPremises', 'AzureVM', 'AzureAnalysisServices')) {
            throw [System.IO.InvalidDataException]::new('Inventory requires a safe ServerId, non-empty InstanceId, and Platform OnPremises or AzureVM, or AzureAnalysisServices.')
        }
        $server.Platform = switch ([string]$server.Platform) {
            { $_ -ieq 'AzureVM' } { 'AzureVM'; break }
            { $_ -ieq 'AzureAnalysisServices' } { 'AzureAnalysisServices'; break }
            default { 'OnPremises' }
        }
        if (-not $seenServerIds.Add($serverId)) {
            throw [System.IO.InvalidDataException]::new("Duplicate ServerId value: $serverId")
        }
        $timeZoneProperty = $server.PSObject.Properties['SqlAgentTimeZoneId']
        if ($timeZoneProperty -and -not [string]::IsNullOrWhiteSpace([string]$timeZoneProperty.Value)) {
            $null = Resolve-SsasHealthTimeZoneInfo -TimeZoneId ([string]$timeZoneProperty.Value)
        }
    }

    @($inventory)
}

function ConvertFrom-SsasHealthXmlRow {
    # Read XMLA fields as strings with external resolution disabled; privacy is enforced by callers.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string] $Xml
    )

    $settings = [System.Xml.XmlReaderSettings]::new()
    $settings.DtdProcessing = [System.Xml.DtdProcessing]::Prohibit
    $settings.XmlResolver = $null
    $textReader = [System.IO.StringReader]::new($Xml)
    $reader = [System.Xml.XmlReader]::Create($textReader, $settings)
    $document = [System.Xml.XmlDocument]::new()
    $document.XmlResolver = $null
    try {
        $document.Load($reader)
    }
    catch {
        throw [System.IO.InvalidDataException]::new('SSAS returned malformed or non-XML output.', $_.Exception)
    }
    finally {
        $reader.Dispose()
        $textReader.Dispose()
    }

    $rows = [System.Collections.Generic.List[object]]::new()
    foreach ($rowNode in $document.SelectNodes("//*[local-name()='row']")) {
        $row = [ordered]@{}
        foreach ($field in $rowNode.ChildNodes) {
            if ($field.NodeType -eq [System.Xml.XmlNodeType]::Element) {
                $row[$field.LocalName] = $field.InnerText
            }
        }
        $rows.Add([pscustomobject]$row)
    }

    @($rows.ToArray())
}

function Assert-SsasHealthDmvQueryCatalog {
    # Query selectors must come from the reviewed data catalog; no arbitrary DMV identifiers.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [System.Collections.IDictionary] $Catalog
    )

    if ($Catalog.QueryLibraryVersion -ne '1.0.0' -or $Catalog.DiscoveryQuery -ne 'DISCOVER_SCHEMA_ROWSETS') {
        throw [System.IO.InvalidDataException]::new('Unsupported DMV query library contract.')
    }

    $allowedRowsets = @(
        'DBSCHEMA_CATALOGS', 'DISCOVER_PROPERTIES', 'DISCOVER_SESSIONS',
        'DISCOVER_CONNECTIONS', 'DISCOVER_COMMANDS', 'DISCOVER_JOBS',
        'DISCOVER_LOCKS', 'DISCOVER_TRANSACTIONS',
        'DISCOVER_OBJECT_MEMORY_USAGE', 'DISCOVER_MEMORYGRANT',
        'TMSCHEMA_MODEL', 'TMSCHEMA_TABLES', 'TMSCHEMA_COLUMNS',
        'TMSCHEMA_MEASURES', 'TMSCHEMA_PARTITIONS',
        'TMSCHEMA_RELATIONSHIPS', 'TMSCHEMA_DATA_SOURCES',
        'DISCOVER_CALC_DEPENDENCY'
    )
    $seenRowsets = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($entry in @($Catalog.Rowsets)) {
        if ([string]$entry.Rowset -notin $allowedRowsets -or -not $seenRowsets.Add([string]$entry.Rowset)) {
            throw [System.IO.InvalidDataException]::new('DMV catalog contains an unsupported or duplicate rowset name.')
        }
        if ($entry.Required -isnot [bool]) {
            throw [System.IO.InvalidDataException]::new("DMV rowset '$($entry.Rowset)' must declare Required as a boolean.")
        }
    }
}

function Assert-SsasHealthPerfCounterCatalog {
    # Require the complete fixed path/unit allowlist before any counter request.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [System.Collections.IDictionary] $Catalog
    )

    if ($Catalog.QueryLibraryVersion -ne '1.1.0' -or
        $Catalog.Provider -ne 'WindowsPerformanceCounter' -or
        $Catalog.SamplingMode -ne 'OneSecondDelta') {
        throw [System.IO.InvalidDataException]::new('Unsupported Windows performance counter catalog contract.')
    }

    $allowedCounters = @{
        'processor-total' = @{ Path = '\Processor(_Total)\% Processor Time'; Unit = 'Percent'; Group = 'Windows' }
        'memory-available-mb' = @{ Path = '\Memory\Available MBytes'; Unit = 'Megabytes'; Group = 'Windows' }
        'memory-pages-per-second' = @{ Path = '\Memory\Pages/sec'; Unit = 'PagesPerSecond'; Group = 'Windows' }
        'system-processor-queue' = @{ Path = '\System\Processor Queue Length'; Unit = 'Count'; Group = 'Windows' }
        'physical-disk-read-latency' = @{ Path = '\PhysicalDisk(_Total)\Avg. Disk sec/Read'; Unit = 'Seconds'; Group = 'Windows' }
        'physical-disk-write-latency' = @{ Path = '\PhysicalDisk(_Total)\Avg. Disk sec/Write'; Unit = 'Seconds'; Group = 'Windows' }
        'physical-disk-queue' = @{ Path = '\PhysicalDisk(_Total)\Current Disk Queue Length'; Unit = 'Count'; Group = 'Windows' }
        'ssas-current-lock-waits' = @{ Path = '\MSOLAP$*:Locks\Current lock waits'; Unit = 'Count'; Group = 'Locks' }
        'ssas-lock-waits-per-second' = @{ Path = '\MSOLAP$*:Locks\Lock waits/sec'; Unit = 'EventsPerSecond'; Group = 'Locks' }
        'ssas-memory-usage-kb' = @{ Path = '\MSOLAP$*:Memory\Memory Usage KB'; Unit = 'Kilobytes'; Group = 'Memory' }
        'ssas-quota-blocked' = @{ Path = '\MSOLAP$*:Memory\Quota Blocked'; Unit = 'Count'; Group = 'Memory' }
        'ssas-rows-read-per-second' = @{ Path = '\MSOLAP$*:Processing\Rows read/sec'; Unit = 'RowsPerSecond'; Group = 'Processing' }
        'ssas-current-processing-partitions' = @{ Path = '\MSOLAP$*:Processing Aggregations\Current partitions'; Unit = 'Count'; Group = 'Processing' }
        'ssas-current-measure-group-queries' = @{ Path = '\MSOLAP$*:Storage Engine Query\Current measure group queries'; Unit = 'Count'; Group = 'Storage Engine Query' }
        'ssas-queries-answered-per-second' = @{ Path = '\MSOLAP$*:Storage Engine Query\Queries answered/sec'; Unit = 'QueriesPerSecond'; Group = 'Storage Engine Query' }
        'ssas-query-pool-busy-threads' = @{ Path = '\MSOLAP$*:Threads\Query pool busy threads'; Unit = 'Count'; Group = 'Threads' }
        'ssas-query-pool-job-queue-length' = @{ Path = '\MSOLAP$*:Threads\Query pool job queue length'; Unit = 'Count'; Group = 'Threads' }
        'ssas-system-errors-per-second' = @{ Path = '\MSOLAP$*:Reliability\System errors/sec'; Unit = 'EventsPerSecond'; Group = 'Reliability' }
        'ssas-current-panic-mode' = @{ Path = '\MSOLAP$*:Reliability\Current panic mode'; Unit = 'Count'; Group = 'Reliability' }
    }
    $seenCounters = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($counter in @($Catalog.Counters)) {
        $counterId = [string]$counter.CounterId
        if (-not $allowedCounters.ContainsKey($counterId) -or
            [string]$counter.CounterPath -cne $allowedCounters[$counterId].Path -or
            [string]$counter.Unit -cne $allowedCounters[$counterId].Unit -or
            [string]$counter.CounterGroup -cne $allowedCounters[$counterId].Group -or
            -not $seenCounters.Add($counterId)) {
            throw [System.IO.InvalidDataException]::new('Performance counter catalog contains an unsupported or duplicate counter.')
        }
    }
    if ($seenCounters.Count -ne $allowedCounters.Count) {
        throw [System.IO.InvalidDataException]::new('Performance counter catalog must contain the complete reviewed counter allowlist.')
    }
}

function Assert-SsasHealthSqlAgentQueryCatalog {
    # Bind query IDs and Required flags to the fixed SELECT implementation in the collector.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [System.Collections.IDictionary] $Catalog
    )

    if ($Catalog.QueryLibraryVersion -ne '1.1.0') {
        throw [System.IO.InvalidDataException]::new('Unsupported SQL Agent query library contract.')
    }

    $expectedQueries = @{
        jobs = $true
        steps = $false
        schedules = $false
        'latest-history' = $false
        history = $false
    }
    $expectedOrder = @('jobs', 'steps', 'schedules', 'latest-history', 'history')
    $seenQueries = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $entries = @($Catalog.Queries)
    foreach ($entry in $entries) {
        $queryId = [string]$entry.QueryId
        if (-not $expectedQueries.ContainsKey($queryId) -or
            -not $seenQueries.Add($queryId) -or
            $entry.Required -isnot [bool] -or
            [bool]$entry.Required -ne [bool]$expectedQueries[$queryId]) {
            throw [System.IO.InvalidDataException]::new('SQL Agent catalog contains an unsupported, duplicate, or incorrectly configured query.')
        }
    }
    if ($seenQueries.Count -ne $expectedQueries.Count) {
        throw [System.IO.InvalidDataException]::new('SQL Agent catalog must contain the complete reviewed query allowlist.')
    }
    if ([string]::Join(',', @($entries | ForEach-Object { [string]$_.QueryId })) -cne [string]::Join(',', $expectedOrder)) {
        throw [System.IO.InvalidDataException]::new('SQL Agent catalog query order does not match the reviewed dependency order.')
    }
}

function Resolve-SsasHealthSqlAgentHistoryWindow {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $StartDate,
        [AllowNull()]
        [string] $EndDate,
        [ValidateRange(1, 10000)]
        [int] $MaximumRows = 5000
    )

    $hasStartDate = -not [string]::IsNullOrWhiteSpace($StartDate)
    $hasEndDate = -not [string]::IsNullOrWhiteSpace($EndDate)
    if ($hasStartDate -ne $hasEndDate) {
        throw [System.ArgumentException]::new('SQL Agent history start and end dates must be supplied together.')
    }

    if (-not $hasStartDate) {
        return [pscustomobject]@{
            DatePredicate = 'h.run_date BETWEEN CONVERT(int, CONVERT(char(8), DATEADD(day, -29, GETDATE()), 112)) AND CONVERT(int, CONVERT(char(8), GETDATE(), 112))'
            MaximumRows = $MaximumRows
            Metadata = [ordered]@{
                Mode = 'Rolling'
                RollingDays = 30
                StartDate = $null
                EndDate = $null
                TimeBasis = 'SqlServerLocalDate'
                MaximumRows = $MaximumRows
                Truncated = $false
            }
        }
    }

    try {
        $start = [DateTime]::ParseExact($StartDate, 'yyyy-MM-dd', [System.Globalization.CultureInfo]::InvariantCulture)
        $end = [DateTime]::ParseExact($EndDate, 'yyyy-MM-dd', [System.Globalization.CultureInfo]::InvariantCulture)
    }
    catch {
        throw [System.ArgumentException]::new('SQL Agent history dates must be valid yyyy-MM-dd SQL Server-local dates.')
    }
    if ($start.Date -gt $end.Date) {
        throw [System.ArgumentException]::new('SQL Agent history start date must not be later than its end date.')
    }

    $startDateSql = [int]$start.ToString('yyyyMMdd', [System.Globalization.CultureInfo]::InvariantCulture)
    $endDateSql = [int]$end.ToString('yyyyMMdd', [System.Globalization.CultureInfo]::InvariantCulture)
    [pscustomobject]@{
        DatePredicate = "h.run_date BETWEEN $startDateSql AND $endDateSql"
        MaximumRows = $MaximumRows
        Metadata = [ordered]@{
            Mode = 'Explicit'
            RollingDays = $null
            StartDate = $start.ToString('yyyy-MM-dd', [System.Globalization.CultureInfo]::InvariantCulture)
            EndDate = $end.ToString('yyyy-MM-dd', [System.Globalization.CultureInfo]::InvariantCulture)
            TimeBasis = 'SqlServerLocalDate'
            MaximumRows = $MaximumRows
            Truncated = $false
        }
    }
}
