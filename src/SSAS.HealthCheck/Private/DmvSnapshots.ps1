function Assert-SsasHealthDmvSnapshotStaging {
    param([string] $Root, [string] $RunId, [string] $ServerId, [string] $InstanceId)

    for ($directory = [System.IO.DirectoryInfo]::new($Root); $null -ne $directory; $directory = $directory.Parent) {
        $item = Get-Item -LiteralPath $directory.FullName -Force -ErrorAction Stop
        if ($item -isnot [System.IO.DirectoryInfo] -or $item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
            throw [System.IO.InvalidDataException]::new('DMV snapshot staging must not traverse a reparse point.')
        }
    }
    Assert-SsasHealthDmvSnapshotUnsealed -Root $Root
    $packagePath = Join-Path $Root 'package.json'
    $packageItem = Get-Item -LiteralPath $packagePath -Force -ErrorAction Stop
    if ($packageItem -isnot [System.IO.FileInfo] -or $packageItem.Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
        throw [System.IO.InvalidDataException]::new('DMV snapshots require a regular Direct staging package metadata file.')
    }
    $stagingSchema = Join-Path $PSScriptRoot '..\..\..\schemas\raw\estate-staging-package.schema.json'
    $packageJson = Get-Content -LiteralPath $packagePath -Raw -ErrorAction Stop
    if (-not (Test-Json -Json $packageJson -SchemaFile $stagingSchema -ErrorAction SilentlyContinue)) {
        throw [System.IO.InvalidDataException]::new('DMV snapshots require valid unsealed Direct staging metadata.')
    }
    $package = ConvertFrom-Json -InputObject $packageJson -AsHashtable -ErrorAction Stop
    if ([string]$package.RunId -cne $RunId) {
        throw [System.IO.InvalidDataException]::new('DMV snapshot RunId must match the Direct staging package.')
    }
    $inventory = @(Read-SsasHealthInventory -Path (Join-Path $Root 'inventory.csv'))
    $inventoryRows = @($inventory | Where-Object { [string]$_.ServerId -ceq $ServerId })
    if ($inventoryRows.Count -ne 1 -or [string]$inventoryRows[0].InstanceId -cne $InstanceId) {
        throw [System.IO.InvalidDataException]::new('DMV snapshot server and opaque instance must match one inventory row.')
    }
}

function Assert-SsasHealthDmvSnapshotUnsealed {
    param([string] $Root)

    try {
        $null = Get-Item -LiteralPath (Join-Path $Root 'manifest.json') -Force -ErrorAction Stop
    }
    catch [System.Management.Automation.ItemNotFoundException] {
        return
    }
    throw [System.IO.InvalidDataException]::new('DMV snapshots must be written before the Direct package is sealed.')
}

function Get-SsasHealthDmvSnapshotDirectory {
    param([string] $Root, [string] $RunId, [string] $ServerId, [switch] $Create)

    $path = $Root
    foreach ($segment in @('runs', $RunId, $ServerId, 'deepdive')) {
        $path = Join-Path $path $segment
        try {
            $item = Get-Item -LiteralPath $path -Force -ErrorAction Stop
        }
        catch [System.Management.Automation.ItemNotFoundException] {
            if (-not $Create) { continue }
            $null = [System.IO.Directory]::CreateDirectory($path)
            $item = Get-Item -LiteralPath $path -Force -ErrorAction Stop
        }
        if ($item -isnot [System.IO.DirectoryInfo] -or $item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
            throw [System.IO.InvalidDataException]::new('DMV snapshot output path contains a non-directory or reparse point.')
        }
    }
    $path
}

function Get-SsasHealthDmvSnapshotProjection {
    # MS-SSAS 3.1.4.2.2.1.3.41-46. Ordered prefix = reduced projection on explicit column rejection.
    # Job/lock/grant SPID is not SESSION_SPID; MemoryID is request-local and deliberately omitted.
    [ordered]@{
        DISCOVER_SESSIONS = [ordered]@{
            SESSION_SPID = @('SessionSpidAlias', 'session-spid')
            SESSION_CPU_TIME_MS = @('CpuTimeMs', 'number')
            SESSION_ID = @('SessionAlias', 'session')
            SESSION_STATUS = @('StateCode', 'number')
            SESSION_ELAPSED_TIME_MS = @('ElapsedTimeMs', 'number')
            SESSION_USED_MEMORY = @('UsedMemory', 'number')
        }
        DISCOVER_COMMANDS = [ordered]@{
            SESSION_SPID = @('SessionSpidAlias', 'session-spid')
            COMMAND_ELAPSED_TIME_MS = @('ElapsedTimeMs', 'number')
            COMMAND_CPU_TIME_MS = @('CpuTimeMs', 'number')
            SESSION_COMMAND_COUNT = @('CommandCount', 'number')
        }
        DISCOVER_JOBS = [ordered]@{
            SPID = @('SpidAlias', 'spid')
            JOB_TOTAL_TIME_MS = @('TotalTimeMs', 'number')
            JOB_ID = @('JobAlias', 'job')
            JOB_EXECUTION_TIME_MS = @('ExecutionTimeMs', 'number')
        }
        DISCOVER_LOCKS = [ordered]@{
            LOCK_STATUS = @('StateCode', 'number')
            LOCK_TYPE = @('LockType', 'number')
            SPID = @('SpidAlias', 'spid')
            LOCK_ID = @('LockAlias', 'lock')
            LOCK_TRANSACTION_ID = @('TransactionAlias', 'transaction')
        }
        DISCOVER_TRANSACTIONS = [ordered]@{
            TRANSACTION_ID = @('TransactionAlias', 'transaction')
            TRANSACTION_ELAPSED_TIME_MS = @('ElapsedTimeMs', 'number')
            TRANSACTION_SESSION_ID = @('SessionAlias', 'session')
            TRANSACTION_CPU_TIME_MS = @('CpuTimeMs', 'number')
        }
        DISCOVER_MEMORYGRANT = [ordered]@{
            MemoryGranted = @('MemoryGranted', 'number')
            MemoryUsed = @('MemoryUsed', 'number')
            SPID = @('SpidAlias', 'spid')
            Blocked = @('Blocked', 'boolean')
        }
    }
}

function Invoke-SsasHealthDmvSnapshotQuery {
    param(
        [hashtable] $Connection,
        [string] $Query,
        [System.Diagnostics.Stopwatch] $Clock,
        [int] $DurationSeconds,
        [System.Threading.CancellationToken] $CancellationToken
    )

    $CancellationToken.ThrowIfCancellationRequested()
    $remaining = $DurationSeconds - $Clock.Elapsed.TotalSeconds
    if ($remaining -le 0) { return @{ Reason = 'WindowElapsed' } }
    $timeout = [int][Math]::Min(5, [Math]::Ceiling($remaining))
    try {
        $response = Invoke-ASCmd @Connection -Query $Query -QueryTimeout $timeout -ConnectionTimeout $timeout `
            -ErrorAction Stop -WarningAction Ignore -InformationAction Ignore -ProgressAction SilentlyContinue `
            -Verbose:$false -Debug:$false
    }
    catch {
        $CancellationToken.ThrowIfCancellationRequested()
        if ($Clock.Elapsed.TotalSeconds -ge $DurationSeconds) { return @{ Reason = 'WindowElapsed' } }
        $reason = switch -Regex ($_.Exception.Message) {
            '(?i)request type was not recognized by the server' { 'RowsetRejected'; break }
            '(?i)(?:column\b.{0,200}(?:not found|does not exist|cannot be found|not recognized)|\b(?:invalid|unknown|unrecognized) column\b)' {
                'ColumnRejected'; break
            }
            default { 'QueryFailed' }
        }
        return @{ Reason = $reason }
    }
    $CancellationToken.ThrowIfCancellationRequested()
    if ($Clock.Elapsed.TotalSeconds -ge $DurationSeconds) { return @{ Reason = 'WindowElapsed' } }

    $maximumResponseBytes = 4MB
    if ($response -isnot [string] -or [string]::IsNullOrWhiteSpace($response)) {
        return @{ Reason = 'InvalidResponse' }
    }
    if ($response.Length -gt $maximumResponseBytes -or
        [System.Text.Encoding]::UTF8.GetByteCount($response) -gt $maximumResponseBytes) {
        return @{ Reason = 'ResponseByteLimit' }
    }
    $settings = [System.Xml.XmlReaderSettings]::new()
    $settings.DtdProcessing = [System.Xml.DtdProcessing]::Prohibit
    $settings.XmlResolver = $null
    $settings.MaxCharactersInDocument = $maximumResponseBytes
    $textReader = [System.IO.StringReader]::new($response)
    $reader = [System.Xml.XmlReader]::Create($textReader, $settings)
    try {
        $document = [System.Xml.XmlDocument]::new()
        $document.XmlResolver = $null
        $document.Load($reader)
        $namespaces = [System.Xml.XmlNamespaceManager]::new($document.NameTable)
        $namespaces.AddNamespace('r', 'urn:schemas-microsoft-com:xml-analysis:rowset')
        $roots = $document.SelectNodes('//r:root', $namespaces)
        if ($roots.Count -ne 1 -or $document.SelectSingleNode("//*[local-name()='Error' or local-name()='Exception' or local-name()='Fault']")) {
            return @{ Reason = 'InvalidResponse' }
        }
        $CancellationToken.ThrowIfCancellationRequested()
        $rows = $roots[0].SelectNodes('r:row', $namespaces)
        $elapsed = $Clock.Elapsed
        if ($elapsed.TotalSeconds -ge $DurationSeconds) { return @{ Reason = 'WindowElapsed' } }
        return @{ Rows = $rows; ObservedElapsed = $elapsed }
    }
    catch [System.Xml.XmlException] {
        return @{ Reason = 'InvalidResponse' }
    }
    finally {
        $reader.Dispose()
        $textReader.Dispose()
    }
}

function ConvertTo-SsasHealthDmvSnapshotValue {
    param([string] $Value, [string] $Kind, [byte[]] $Key)

    if ($Value.Length -gt 38) { return $null }
    if ($Kind -eq 'boolean') {
        switch -CaseSensitive ($Value) {
            { $_ -cin @('true', '1') } { return $true }
            { $_ -cin @('false', '0') } { return $false }
        }
        return $null
    }
    if ($Kind -in @('transaction', 'session', 'lock')) {
        $identifier = [guid]::Empty
        if (-not ([guid]::TryParseExact($Value, 'D', [ref]$identifier) -or
            [guid]::TryParseExact($Value, 'B', [ref]$identifier))) { return $null }
        $token = $identifier.ToString('N')
    }
    else {
        $number = [long]0
        if (-not [long]::TryParse($Value, [System.Globalization.NumberStyles]::None,
                [System.Globalization.CultureInfo]::InvariantCulture, [ref]$number)) { return $null }
        if ($Kind -eq 'number') { return $number }
        $token = $number.ToString([System.Globalization.CultureInfo]::InvariantCulture)
    }
    $digest = [System.Security.Cryptography.HMACSHA256]::HashData(
        $Key, [System.Text.Encoding]::UTF8.GetBytes("${Kind}:$token")
    )
    "$Kind-$([Convert]::ToHexString($digest, 0, 16).ToLowerInvariant())"
}

function Get-SsasHealthDmvSnapshotRowset {
    param(
        [string] $Rowset,
        [System.Collections.IDictionary] $Projection,
        [hashtable] $Capabilities,
        [hashtable] $QueryContext,
        [DateTime] $StartedAtUtc,
        [int] $MaximumRowsPerRowset,
        [byte[]] $Key
    )

    $result = [ordered]@{ Status = 'NotCollected'; ReasonCodes = @(); ObservedAtUtc = $null; Rows = @() }
    if ($Capabilities[$Rowset] -in @('RowsetNotAdvertised', 'RowsetRejected', 'ColumnRejected')) {
        $result.Status = 'NotSupported'
        $result.ReasonCodes = @($Capabilities[$Rowset])
        return $result
    }
    $full = @($Projection.Keys)
    $columns = if ($Capabilities[$Rowset] -eq 'Reduced') { $full[0..1] } else { $full }
    $limit = $MaximumRowsPerRowset + 1
    $response = Invoke-SsasHealthDmvSnapshotQuery @QueryContext `
        -Query ('SELECT TOP {0} {1} FROM $SYSTEM.{2}' -f $limit, ($columns -join ', '), $Rowset)
    if ($response.Reason -eq 'ColumnRejected' -and $columns.Count -gt 2) {
        $columns = $full[0..1]
        $response = Invoke-SsasHealthDmvSnapshotQuery @QueryContext `
            -Query ('SELECT TOP {0} {1} FROM $SYSTEM.{2}' -f $limit, ($columns -join ', '), $Rowset)
    }
    if ($response.Reason) {
        $result.ReasonCodes = @($response.Reason)
        if ($response.Reason -in @('RowsetRejected', 'ColumnRejected')) {
            $Capabilities[$Rowset] = $response.Reason
            $result.Status = 'NotSupported'
        }
        elseif ($response.Reason -ne 'WindowElapsed') {
            $result.Status = 'Failed'
        }
        return $result
    }

    $result.ObservedAtUtc = ($StartedAtUtc + $response.ObservedElapsed).ToString('o')
    $reasons = [System.Collections.Generic.List[string]]::new()
    if ($columns.Count -lt $full.Count) {
        $Capabilities[$Rowset] = 'Reduced'
        $reasons.Add('ReducedProjection')
    }
    if ($response.Rows.Count -gt $MaximumRowsPerRowset) { $reasons.Add('RowLimit') }
    $rows = [System.Collections.Generic.List[object]]::new()
    $incomplete = $false
    $rowLimit = [Math]::Min($response.Rows.Count, $MaximumRowsPerRowset)
    for ($index = 0; $index -lt $rowLimit; $index++) {
        $QueryContext.CancellationToken.ThrowIfCancellationRequested()
        $row = $response.Rows[$index]
        $safe = [ordered]@{}
        foreach ($column in $columns) {
            $fields = $row.SelectNodes("*[local-name()='$column' and namespace-uri()='urn:schemas-microsoft-com:xml-analysis:rowset']")
            if ($fields.Count -eq 1 -and $fields[0].ChildNodes.Count -eq 1 -and
                $fields[0].FirstChild.NodeType -eq [System.Xml.XmlNodeType]::Text) {
                $name, $kind = $Projection[$column]
                $safeValue = ConvertTo-SsasHealthDmvSnapshotValue -Value $fields[0].InnerText -Kind $kind -Key $Key
                if ($null -ne $safeValue) { $safe[$name] = $safeValue; continue }
            }
            $incomplete = $true
        }
        if ($safe.Count -gt 0) { $rows.Add($safe) }
    }
    if ($incomplete) { $reasons.Add('MissingOrInvalidFields') }
    $result.Rows = $rows.ToArray()
    $result.ReasonCodes = $reasons.ToArray()
    $result.Status = if ($incomplete -and $rows.Count -eq 0) { 'Failed' }
    elseif ($reasons.Count -gt 0) { 'Partial' }
    else { 'Succeeded' }
    $result
}

function Test-SsasHealthDmvSnapshotParentId {
    param([string] $ParentCaptureId, [string] $RunId, [string] $ServerId)

    $prefix = "$RunId-$ServerId-"
    $stamp = [DateTimeOffset]::MinValue
    $ParentCaptureId.StartsWith($prefix, [System.StringComparison]::Ordinal) -and
        [DateTimeOffset]::TryParseExact($ParentCaptureId.Substring($prefix.Length), 'yyyyMMddTHHmmss.fffffffZ',
            [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AssumeUniversal,
            [ref]$stamp)
}

function Get-SsasHealthDmvSnapshotStatus {
    param([System.Collections.IEnumerable] $Samples, [string[]] $RowsetNames, [int] $PlannedSampleCount)

    $usable = $false
    $complete = $true
    foreach ($sample in $Samples) {
        foreach ($name in $RowsetNames) {
            $status = $sample.Rowsets.$name.Status
            if ($status -in @('Succeeded', 'Partial')) { $usable = $true }
            if ($status -ne 'Succeeded') { $complete = $false }
        }
    }
    if (-not $usable) { return 'Failed' }
    if ($complete -and $Samples.Count -eq $PlannedSampleCount) { return 'Succeeded' }
    'Partial'
}

function Assert-SsasHealthDmvSnapshotEvidence {
    <#
    .SYNOPSIS
    Verifies identity, timing, counts and outcome consistency after JSON schema validation.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [object] $Evidence,
        [Parameter(Mandatory)] [string] $RelativePath,
        [string] $RunId,
        [string] $ServerId,
        [string] $InstanceId
    )

    if ($RelativePath -cne "runs/$($Evidence.RunId)/$($Evidence.ServerId)/deepdive/dmv-snapshots-$($Evidence.CaptureId).json" -or
        ($PSBoundParameters.ContainsKey('RunId') -and $Evidence.RunId -cne $RunId) -or
        ($PSBoundParameters.ContainsKey('ServerId') -and $Evidence.ServerId -cne $ServerId) -or
        ($PSBoundParameters.ContainsKey('InstanceId') -and $Evidence.InstanceId -cne $InstanceId) -or
        ($null -ne $Evidence.ParentCaptureId -and -not (Test-SsasHealthDmvSnapshotParentId `
                -ParentCaptureId $Evidence.ParentCaptureId -RunId $Evidence.RunId -ServerId $Evidence.ServerId))) {
        throw [System.IO.InvalidDataException]::new('DMV snapshot identity does not match its path, staging aliases or parent capture.')
    }
    $samples = @($Evidence.Samples)
    $duration = $Evidence.RequestedDurationSeconds * 1000
    $interval = $Evidence.SampleIntervalSeconds * 1000
    $planned = [Math]::Min($Evidence.MaximumSamples, [Math]::Ceiling($duration / $interval))
    $projection = Get-SsasHealthDmvSnapshotProjection
    $rowsets = @($projection.Keys)
    $start = [DateTimeOffset]$Evidence.StartedAtUtc
    $end = [DateTimeOffset]$Evidence.EndedAtUtc
    if ($Evidence.SampleCount -ne $samples.Count -or $Evidence.PlannedSampleCount -ne $planned -or
        $samples.Count -gt $planned -or $end -lt $start -or
        [Math]::Abs(($end - $start).TotalMilliseconds - $Evidence.DurationMilliseconds) -ge 1 -or
        ($Evidence.StopReason -eq 'WindowElapsed' -and $Evidence.DurationMilliseconds -lt $duration) -or
        ($Evidence.StopReason -eq 'SampleLimit' -and $samples.Count -ne $planned) -or
        ($samples.Count -eq 0 -and $Evidence.StopReason -ne 'WindowElapsed') -or
        $Evidence.Status -cne (Get-SsasHealthDmvSnapshotStatus -Samples $samples -RowsetNames $rowsets -PlannedSampleCount $planned)) {
        throw [System.IO.InvalidDataException]::new('DMV snapshot counts, timestamps or capture status are inconsistent.')
    }
    $previous = -$interval
    for ($index = 0; $index -lt $samples.Count; $index++) {
        $sample = $samples[$index]
        $stamp = [DateTimeOffset]$sample.TimestampUtc
        if ($sample.SampleIndex -ne $index -or $sample.ElapsedMilliseconds -lt $previous + $interval -or
            $sample.ElapsedMilliseconds -ge $duration -or $stamp -lt $start -or $stamp -gt $end -or
            [Math]::Abs(($stamp - $start).TotalMilliseconds - $sample.ElapsedMilliseconds) -ge 1) {
            throw [System.IO.InvalidDataException]::new('DMV snapshot sample timestamps or interval are inconsistent.')
        }
        $previous = $sample.ElapsedMilliseconds
        $unsupported = 0
        foreach ($rowset in $rowsets) {
            $result = $sample.Rowsets.$rowset
            $rowCount = @($result.Rows).Count
            $reasons = @($result.ReasonCodes)
            $reasonCount = $reasons.Count
            $observed = $null
            if ($null -ne $result.ObservedAtUtc) { $observed = [DateTimeOffset]$result.ObservedAtUtc }
            $rowIssues = @('RowLimit', 'ReducedProjection', 'MissingOrInvalidFields')
            $hasInvalidFields = 'MissingOrInvalidFields' -in $reasons
            $validOutcome = switch ($result.Status) {
                'Succeeded' { $null -ne $observed -and $reasonCount -eq 0 }
                'Partial' {
                    $null -ne $observed -and $reasonCount -gt 0 -and (-not $hasInvalidFields -or $rowCount -gt 0) -and
                        @($reasons | Where-Object { $_ -notin $rowIssues }).Count -eq 0
                }
                'Failed' {
                    $rowCount -eq 0 -and (
                        ($null -eq $observed -and $reasonCount -eq 1 -and $reasons[0] -in @('QueryFailed', 'InvalidResponse', 'ResponseByteLimit')) -or
                        ($null -ne $observed -and $hasInvalidFields -and @($reasons | Where-Object { $_ -notin $rowIssues }).Count -eq 0)
                    )
                }
                'NotCollected' { $rowCount -eq 0 -and $null -eq $observed -and $reasonCount -eq 1 -and $reasons[0] -eq 'WindowElapsed' }
                'NotSupported' {
                    $unsupported++
                    $rowCount -eq 0 -and $null -eq $observed -and $reasonCount -eq 1 -and
                        ($reasons[0] -in @('RowsetRejected', 'ColumnRejected') -or
                            ($reasons[0] -eq 'RowsetNotAdvertised' -and $Evidence.DiscoveryStatus -eq 'Available'))
                }
                default { $false }
            }
            if (-not $validOutcome -or $rowCount -gt $Evidence.MaximumRowsPerRowset -or
                ($null -ne $observed -and ($observed -lt $stamp -or $observed -gt $end -or ($observed - $start).TotalMilliseconds -ge $duration)) -or
                ('RowLimit' -in $reasons -and $rowCount -lt $Evidence.MaximumRowsPerRowset -and -not $hasInvalidFields)) {
                throw [System.IO.InvalidDataException]::new('DMV snapshot rowset counts, timestamps or status are inconsistent.')
            }
            $columns = @($projection[$rowset].Keys)
            if ('ReducedProjection' -in $reasons) { $columns = $columns[0..1] }
            $fields = @(foreach ($column in $columns) { $projection[$rowset][$column][0] })
            foreach ($row in $result.Rows) {
                $actual = if ($row -is [System.Collections.IDictionary]) { @($row.Keys) } else { @($row.PSObject.Properties.Name) }
                if (@($actual | Where-Object { $_ -cnotin $fields }).Count -gt 0 -or
                    (-not $hasInvalidFields -and $actual.Count -ne $fields.Count)) {
                    throw [System.IO.InvalidDataException]::new('DMV snapshot row fields do not match the reported projection.')
                }
            }
        }
        $shouldStop = $Evidence.StopReason -eq 'NoSupportedRowsets' -and $index -eq ($samples.Count - 1)
        if ($shouldStop -ne ($unsupported -eq $rowsets.Count)) {
            throw [System.IO.InvalidDataException]::new('DMV snapshot stop reason does not match rowset availability.')
        }
    }
}
