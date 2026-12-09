function Resolve-SsasHealthTimeZoneInfo {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $TimeZoneId
    )

    if ([string]::IsNullOrWhiteSpace($TimeZoneId)) {
        return $null
    }

    try {
        [System.TimeZoneInfo]::FindSystemTimeZoneById($TimeZoneId.Trim())
    }
    catch [System.TimeZoneNotFoundException] {
        throw [System.IO.InvalidDataException]::new('Configured SQL Agent time-zone ID is not recognized.', $_.Exception)
    }
    catch [System.InvalidTimeZoneException] {
        throw [System.IO.InvalidDataException]::new('Configured SQL Agent time-zone data is invalid.', $_.Exception)
    }
}

function Get-SsasHealthProcessingHistoryField {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $InputObject,
        [Parameter(Mandatory)]
        [string] $Name
    )

    if ($null -eq $InputObject) {
        return $null
    }
    if ($InputObject -is [System.Collections.IDictionary]) {
        if ($InputObject.Contains($Name)) {
            return $InputObject[$Name]
        }
        return $null
    }

    $property = $InputObject.PSObject.Properties[$Name]
    if ($property) {
        return $property.Value
    }
    $null
}

function ConvertTo-SsasHealthProcessingHistory {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string] $RunId,
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [object[]] $Evidence
    )

    $sources = [System.Collections.Generic.List[object]]::new()
    $historyRecords = [System.Collections.Generic.List[object]]::new()
    $processingIds = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    $invariantCulture = [System.Globalization.CultureInfo]::InvariantCulture
    $timestampFormat = 'yyyy-MM-dd HH:mm:ss'

    foreach ($record in $Evidence) {
        $relativePath = [string](Get-SsasHealthProcessingHistoryField -InputObject $record -Name 'RelativePath')
        if ($relativePath -notmatch '^runs/[^/]+/(?<server>[^/]+)/jobs/sql-agent\.json$') {
            continue
        }

        $serverId = [string](Get-SsasHealthProcessingHistoryField -InputObject $record -Name 'ServerId')
        $instanceId = [string](Get-SsasHealthProcessingHistoryField -InputObject $record -Name 'InstanceId')
        $evidenceId = [string](Get-SsasHealthProcessingHistoryField -InputObject $record -Name 'EvidenceId')
        $recordRunId = [string](Get-SsasHealthProcessingHistoryField -InputObject $record -Name 'RunId')
        if ([string]::IsNullOrWhiteSpace($serverId) -or $serverId -cne $Matches.server -or
            [string]::IsNullOrWhiteSpace($instanceId) -or [string]::IsNullOrWhiteSpace($evidenceId) -or
            $recordRunId -cne $RunId) {
            throw [System.IO.InvalidDataException]::new('SQL Agent evidence has an invalid processing-history association.')
        }

        $payload = Get-SsasHealthProcessingHistoryField -InputObject $record -Name 'Payload'
        $historyWindow = Get-SsasHealthProcessingHistoryField -InputObject $payload -Name 'HistoryWindow'
        $timeZoneId = Get-SsasHealthProcessingHistoryField -InputObject $historyWindow -Name 'TimeZoneId'
        if (-not [string]::IsNullOrWhiteSpace([string]$timeZoneId)) {
            $timeZoneId = ([string]$timeZoneId).Trim()
        }
        else {
            $timeZoneId = $null
        }
        $timeZone = Resolve-SsasHealthTimeZoneInfo -TimeZoneId $timeZoneId

        $queries = @(Get-SsasHealthProcessingHistoryField -InputObject $payload -Name 'Queries')
        $historyQuery = $queries | Where-Object { $_.QueryId -eq 'history' } | Select-Object -First 1
        $stepsQuery = $queries | Where-Object { $_.QueryId -eq 'steps' } | Select-Object -First 1
        $historyQueryStatus = if ($historyQuery) { [string]$historyQuery.Status } else { $null }
        $stepsQueryStatus = if ($stepsQuery) { [string]$stepsQuery.Status } else { $null }
        $historyWindowTruncated = Get-SsasHealthProcessingHistoryField -InputObject $historyWindow -Name 'Truncated'
        $recordStatus = [string](Get-SsasHealthProcessingHistoryField -InputObject $record -Name 'Status')

        $sources.Add([ordered]@{
                EvidenceId = $evidenceId
                ServerId = $serverId
                InstanceId = $instanceId
                Status = $recordStatus
                HistoryQueryStatus = $historyQueryStatus
                StepsQueryStatus = $stepsQueryStatus
                Truncated = if ($null -eq $historyWindowTruncated) { $null } else { [bool]$historyWindowTruncated }
                TimeZoneId = $timeZoneId
            })

        if ($recordStatus -notin @('Succeeded', 'Partial') -or
            $historyQueryStatus -ne 'Succeeded' -or $stepsQueryStatus -ne 'Succeeded') {
            continue
        }

        $analysisJobs = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
        foreach ($jobStep in @(Get-SsasHealthProcessingHistoryField -InputObject $payload -Name 'JobSteps')) {
            if ($jobStep.StepType -eq 'AnalysisServices' -and
                $jobStep.Subsystem -in @('AnalysisQuery', 'AnalysisCommand')) {
                $null = $analysisJobs.Add([string]$jobStep.JobAlias)
            }
        }

        $history = @(Get-SsasHealthProcessingHistoryField -InputObject $payload -Name 'History')
        for ($rowIndex = 0; $rowIndex -lt $history.Count; $rowIndex++) {
            $item = $history[$rowIndex]
            if ([int]$item.StepId -ne 0 -or -not $analysisJobs.Contains([string]$item.JobAlias)) {
                continue
            }

            $localDateTimeText = '{0} {1}' -f [string]$item.RunDateLocal, [string]$item.RunTimeLocal
            try {
                $localDateTime = [DateTime]::ParseExact(
                    $localDateTimeText,
                    $timestampFormat,
                    $invariantCulture,
                    [System.Globalization.DateTimeStyles]::None
                )
            }
            catch [System.FormatException] {
                throw [System.IO.InvalidDataException]::new('SQL Agent history contains an invalid local timestamp.', $_.Exception)
            }

            $startedAtUtc = $null
            $endedAtUtc = $null
            if ($null -eq $timeZone) {
                $timestampStatus = 'UnknownTimeZone'
            }
            elseif ($timeZone.IsInvalidTime($localDateTime)) {
                $timestampStatus = 'InvalidLocalTime'
            }
            elseif ($timeZone.IsAmbiguousTime($localDateTime)) {
                $timestampStatus = 'AmbiguousLocalTime'
            }
            else {
                try {
                    $start = [System.TimeZoneInfo]::ConvertTimeToUtc($localDateTime, $timeZone)
                }
                catch [System.ArgumentException] {
                    throw [System.IO.InvalidDataException]::new('SQL Agent history timestamp cannot be converted using its declared time zone.', $_.Exception)
                }
                $startedAtUtc = $start.ToString('o', $invariantCulture)
                if ([string]$item.Outcome -ne 'InProgress') {
                    $endedAtUtc = $start.AddSeconds([long]$item.DurationSeconds).ToString('o', $invariantCulture)
                }
                $timestampStatus = 'Converted'
            }

            $identity = '{0}|{1}|{2}|{3}|{4}' -f $evidenceId, [string]$item.JobAlias, $rowIndex, $item.RunDateLocal, $item.RunTimeLocal
            $identityHash = [System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::UTF8.GetBytes($identity))
            $processingId = 'processing-' + [Convert]::ToHexString($identityHash).ToLowerInvariant().Substring(0, 20)
            if (-not $processingIds.Add($processingId)) {
                throw [System.IO.InvalidDataException]::new('SQL Agent history contains a duplicate processing identity.')
            }

            $historyRecords.Add([ordered]@{
                    ProcessingId = $processingId
                    RunId = $recordRunId
                    ServerId = $serverId
                    InstanceId = $instanceId
                    JobAlias = [string]$item.JobAlias
                    ModelAlias = $null
                    StartedAtLocal = $localDateTime.ToString('yyyy-MM-ddTHH:mm:ss', $invariantCulture)
                    StartedAtUtc = $startedAtUtc
                    EndedAtUtc = $endedAtUtc
                    DurationSeconds = [long]$item.DurationSeconds
                    Outcome = [string]$item.Outcome
                    RetriesAttempted = $item.RetriesAttempted
                    TimestampStatus = $timestampStatus
                    SourceTimeZoneId = $timeZoneId
                    EvidenceIds = @($evidenceId)
                })
        }
    }

    [ordered]@{
        SchemaVersion = '1.0.0'
        RunId = $RunId
        Sources = @($sources.ToArray() | Sort-Object ServerId, EvidenceId)
        ProcessingHistory = @($historyRecords.ToArray() | Sort-Object ServerId, JobAlias, StartedAtLocal, ProcessingId)
    }
}
