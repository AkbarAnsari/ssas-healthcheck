function Get-SsasHealthSqlAgentEvidence {
    <#
    .SYNOPSIS
    Collects a read-only SQL Agent inventory from a SQL Server msdb database.

    .DESCRIPTION
    Runs fixed SELECT queries for job metadata, step subsystem, schedules, and
    job outcomes/history. Step commands, history messages, owner identities,
    and credential material are never collected.

    .OUTPUTS
    PSCustomObject with aggregate status and per-query outcomes.

    .NOTES
    Uses an explicitly approved Database Engine target and in-memory credential.
    Job aliases replace source IDs/names; isolated query failures are surfaced.

    .PARAMETER SqlServerInstance
    Explicit SQL Server Database Engine instance hosting SQL Agent.

    .PARAMETER ServerId
    Safe inventory identifier used for the evidence output path.

    .PARAMETER InstanceId
    Stable SSAS instance identifier associated with this evidence.

    .PARAMETER RunId
    Run identifier used for the evidence output path.

    .PARAMETER OutputRoot
    Evidence package root. Evidence is written under runs/<RunId>/<ServerId>/jobs.

    .PARAMETER Credential
    Optional in-memory PSCredential passed to Invoke-Sqlcmd.

    .PARAMETER OperationalOutputRoot
    Optional access-controlled directory outside the evidence package that receives execution tracking.

    .PARAMETER HistoryStartDate
    Optional inclusive SQL Server-local date in yyyy-MM-dd format. Supply with HistoryEndDate.

    .PARAMETER HistoryEndDate
    Optional inclusive SQL Server-local date in yyyy-MM-dd format. Supply with HistoryStartDate.

    .PARAMETER MaximumHistoryRows
    Maximum history rows persisted. One extra row is queried to detect truncation.

    .PARAMETER TimeZoneId
    Optional time-zone ID for the SQL Agent server, used to normalize history timestamps to UTC.

    .PARAMETER TrackingScope
    Execution scope supplied by a parent operation; omit when invoking the command directly.

    .EXAMPLE
    Get-SsasHealthSqlAgentEvidence -SqlServerInstance 'approved-sql-host\ENGINE' -ServerId 'INVENTORY-ID' -InstanceId 'INVENTORY-ID\TABULAR' -RunId 'assessment-2026-01' -OutputRoot .\EvidencePack -WhatIf
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Low')]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string] $SqlServerInstance,
        [Parameter(Mandatory)]
        [ValidatePattern('^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$')]
        [string] $ServerId,
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string] $InstanceId,
        [Parameter(Mandatory)]
        [ValidatePattern('^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$')]
        [string] $RunId,
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string] $OutputRoot,
        [System.Management.Automation.PSCredential] $Credential,
        [ValidatePattern('^\d{4}-\d{2}-\d{2}$')]
        [string] $HistoryStartDate,
        [ValidatePattern('^\d{4}-\d{2}-\d{2}$')]
        [string] $HistoryEndDate,
        [ValidateRange(1, 10000)]
        [int] $MaximumHistoryRows = 5000,
        [AllowNull()]
        [string] $TimeZoneId,
        [string] $OperationalOutputRoot,
        [object] $TrackingScope
    )

    $tracked = Invoke-SsasHealthTrackedCommand -Command $MyInvocation.MyCommand -BoundParameters $PSBoundParameters -Specification @{
        OperationCode = 'Collect.SqlAgent'
        Name = 'SQL Agent collection'
        Placement = 'ServerCollection'
        Mandatory = $false
        ServerIdParameter = 'ServerId'
        InstanceIdParameter = 'InstanceId'
        RunIdParameter = 'RunId'
        EvidenceRootParameter = 'OutputRoot'
        TargetParameters = @{ SqlInstance = 'SqlServerInstance' }
    }
    if ($tracked.Handled) { return $tracked.Output }
    $operation = Get-SsasHealthExecutionSelf -Scope $TrackingScope -Command $MyInvocation.MyCommand

    $historyWindowContext = Resolve-SsasHealthSqlAgentHistoryWindow -StartDate $HistoryStartDate -EndDate $HistoryEndDate `
        -MaximumRows $MaximumHistoryRows
    $historyWindow = $historyWindowContext.Metadata
    $MaximumHistoryRows = $historyWindowContext.MaximumRows
    $null = Resolve-SsasHealthTimeZoneInfo -TimeZoneId $TimeZoneId
    $historyWindow.TimeZoneId = if ([string]::IsNullOrWhiteSpace($TimeZoneId)) { $null } else { $TimeZoneId.Trim() }

    $InstanceId = ConvertTo-SsasHealthOpaqueInstanceId -InstanceId $InstanceId
    $catalogPath = Join-Path $PSScriptRoot '../../../queries/sql-agent/query-catalog.json'
    $catalogSchemaPath = Join-Path $PSScriptRoot '../../../schemas/raw/sql-agent-query-catalog.schema.json'
    $evidenceSchemaPath = Join-Path $PSScriptRoot '../../../schemas/raw/sql-agent-evidence.schema.json'
    if (-not (Test-Path -LiteralPath $catalogPath -PathType Leaf)) {
        throw [System.IO.FileNotFoundException]::new("Reviewed SQL Agent query catalog is missing: $catalogPath")
    }
    $catalog = Read-SsasHealthJson -Path $catalogPath
    if (-not (Test-Json -LiteralPath $catalogPath -SchemaFile $catalogSchemaPath -ErrorAction Stop)) {
        throw [System.IO.InvalidDataException]::new('SQL Agent query catalog does not match its schema.')
    }
    Assert-SsasHealthSqlAgentQueryCatalog -Catalog $catalog

    $queryText = @{
        jobs = @'
SELECT
    CONVERT(nvarchar(36), j.job_id) AS JobId,
    CONVERT(bit, j.enabled) AS Enabled,
    CONVERT(varchar(19), j.date_created, 126) AS CreatedAtLocal,
    CONVERT(varchar(19), j.date_modified, 126) AS ModifiedAtLocal
FROM msdb.dbo.sysjobs AS j
ORDER BY j.job_id;
'@
        schedules = @'
SELECT
    CONVERT(nvarchar(36), j.job_id) AS JobId,
    CONVERT(bit, s.enabled) AS Enabled,
    s.freq_type AS FrequencyType,
    s.freq_interval AS FrequencyInterval,
    s.freq_subday_type AS SubdayFrequencyType,
    s.freq_subday_interval AS SubdayFrequencyInterval,
    s.freq_recurrence_factor AS RecurrenceFactor,
    s.active_start_date AS ActiveStartDate,
    s.active_start_time AS ActiveStartTime,
    js.next_run_date AS NextRunDate,
    js.next_run_time AS NextRunTime
FROM msdb.dbo.sysjobschedules AS js
INNER JOIN msdb.dbo.sysjobs AS j ON j.job_id = js.job_id
INNER JOIN msdb.dbo.sysschedules AS s ON s.schedule_id = js.schedule_id
ORDER BY j.job_id, s.schedule_id;
'@
        'latest-history' = @'
SELECT
    CONVERT(nvarchar(36), j.job_id) AS JobId,
    latest.run_status AS LastRunStatus,
    latest.run_date AS LastRunDate,
    latest.run_time AS LastRunTime,
    latest.run_duration AS LastRunDuration,
    latest.retries_attempted AS RetriesAttempted
FROM msdb.dbo.sysjobs AS j
OUTER APPLY (
    SELECT TOP (1)
        h.run_status,
        h.run_date,
        h.run_time,
        h.run_duration,
        h.retries_attempted
    FROM msdb.dbo.sysjobhistory AS h
    WHERE h.job_id = j.job_id
        AND h.step_id = 0
    ORDER BY h.instance_id DESC
) AS latest
ORDER BY j.job_id;
'@
        steps = @'
SELECT
    CONVERT(nvarchar(36), s.job_id) AS JobId,
    s.step_id AS StepId,
    s.subsystem AS Subsystem
FROM msdb.dbo.sysjobsteps AS s
ORDER BY s.job_id, s.step_id;
'@
    }
    $historyQueryRowLimit = $MaximumHistoryRows + 1
    $queryText.history = @"
SELECT TOP ($historyQueryRowLimit)
    CONVERT(nvarchar(36), h.job_id) AS JobId,
    h.step_id AS StepId,
    h.run_status AS RunStatus,
    h.run_date AS RunDate,
    h.run_time AS RunTime,
    h.run_duration AS RunDuration,
    h.retries_attempted AS RetriesAttempted,
    h.instance_id AS InstanceId
FROM msdb.dbo.sysjobhistory AS h
WHERE $($historyWindowContext.DatePredicate)
ORDER BY h.run_date DESC, h.run_time DESC, h.instance_id DESC;
"@
    $outputRootFull = Get-SsasHealthFullPath -Path $OutputRoot
    $evidencePath = Join-Path $outputRootFull "runs/$RunId/$ServerId/jobs/sql-agent.json"
    if (-not $PSCmdlet.ShouldProcess($SqlServerInstance, "Collect read-only SQL Agent evidence for $ServerId")) {
        return [pscustomobject]@{
            Status = 'NotCollected'
            RunId = $RunId
            ServerId = $ServerId
            InstanceId = $InstanceId
            OutputPath = $evidencePath
            Queries = @()
        }
    }

    if (-not (Get-Command -Name Invoke-Sqlcmd -ErrorAction SilentlyContinue)) {
        throw [System.InvalidOperationException]::new('Invoke-Sqlcmd is unavailable. Install an approved Microsoft SqlServer module version before collection.')
    }

    $queryResults = [System.Collections.Generic.List[object]]::new()
    $data = @{
        jobs = @()
        steps = @()
        schedules = @()
        'latest-history' = @()
        history = @()
    }
    $historyTruncated = $false
    $historyOutcomeMap = @{
        0 = 'Failed'
        1 = 'Succeeded'
        2 = 'Retry'
        3 = 'Cancelled'
        4 = 'InProgress'
    }
    # Job IDs join the three query results in memory and are replaced by opaque aliases before persistence.
    $jobAliases = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($entry in @($catalog.Queries)) {
        $queryId = [string]$entry.QueryId
        Write-SsasHealthExecutionProgress -Operation $operation -Completed $queryResults.Count -Total @($catalog.Queries).Count -Unit Queries
        $queryStep = Enter-SsasHealthExecutionOperation -TrackingScope $operation -OperationCode 'Collect.SqlAgent.Query' `
            -Name "Collect query $(Get-SsasHealthExecutionSafeLabel -Text $queryId -Fallback 'catalog query')" -Mandatory ([bool]$entry.Required)
        $queryError = $null
        $invokeParameters = @{
            ServerInstance = $SqlServerInstance
            Database = 'msdb'
            Query = $queryText[$queryId]
            QueryTimeout = 30
            ErrorAction = 'Stop'
        }
        if ($PSBoundParameters.ContainsKey('Credential')) {
            $invokeParameters.Credential = $Credential
        }

        try {
            $rows = @(Invoke-Sqlcmd @invokeParameters)
            switch ($queryId) {
                'jobs' {
                    $data.jobs = @($rows | ForEach-Object {
                            $jobId = [string]$_.JobId
                            if (-not $jobAliases.ContainsKey($jobId)) {
                                $jobAliases[$jobId] = 'job-{0:d4}' -f ($jobAliases.Count + 1)
                            }
                            [pscustomobject][ordered]@{
                                JobAlias = $jobAliases[$jobId]
                                Enabled = [bool]$_.Enabled
                                CreatedAtLocal = [string]$_.CreatedAtLocal
                                ModifiedAtLocal = [string]$_.ModifiedAtLocal
                            }
                        })
                }
                'schedules' {
                    $data.schedules = @($rows | ForEach-Object {
                            $jobId = [string]$_.JobId
                            if (-not $jobAliases.ContainsKey($jobId)) {
                                throw [System.IO.InvalidDataException]::new('SQL Agent schedule references an unrecognized job.')
                            }
                            [pscustomobject][ordered]@{
                                JobAlias = $jobAliases[$jobId]
                                Enabled = [bool]$_.Enabled
                                FrequencyType = [int]$_.FrequencyType
                                FrequencyInterval = [int]$_.FrequencyInterval
                                SubdayFrequencyType = [int]$_.SubdayFrequencyType
                                SubdayFrequencyInterval = [int]$_.SubdayFrequencyInterval
                                RecurrenceFactor = [int]$_.RecurrenceFactor
                                ActiveStartDate = [int]$_.ActiveStartDate
                                ActiveStartTime = [int]$_.ActiveStartTime
                                NextRunDate = [int]$_.NextRunDate
                                NextRunTime = [int]$_.NextRunTime
                            }
                        })
                }
                'steps' {
                    $data.steps = @($rows | ForEach-Object {
                            $jobId = [string]$_.JobId
                            if (-not $jobAliases.ContainsKey($jobId)) {
                                throw [System.IO.InvalidDataException]::new('SQL Agent step references an unrecognized job.')
                            }
                            $stepId = [int]$_.StepId
                            if ($stepId -lt 1) {
                                throw [System.IO.InvalidDataException]::new('SQL Agent step identifier is invalid.')
                            }
                            $stepProfile = switch -CaseSensitive ([string]$_.Subsystem) {
                                'TSQL' { @{ StepType = 'Database'; Subsystem = 'TSQL' } }
                                'PowerShell' { @{ StepType = 'PowerShell'; Subsystem = 'PowerShell' } }
                                'CmdExec' { @{ StepType = 'CommandShell'; Subsystem = 'CmdExec' } }
                                'SSIS' { @{ StepType = 'IntegrationServices'; Subsystem = 'SSIS' } }
                                'ActiveScripting' { @{ StepType = 'Script'; Subsystem = 'ActiveScripting' } }
                                { $_ -in @('Snapshot', 'LogReader', 'Distribution', 'Merge', 'QueueReader') } {
                                    @{ StepType = 'Replication'; Subsystem = [string]$_ }
                                }
                                { $_ -in @('AnalysisQuery', 'AnalysisCommand') } {
                                    @{ StepType = 'AnalysisServices'; Subsystem = [string]$_ }
                                }
                                default { @{ StepType = 'Other'; Subsystem = 'Other' } }
                            }
                            [pscustomobject][ordered]@{
                                JobAlias = $jobAliases[$jobId]
                                StepId = $stepId
                                StepType = $stepProfile.StepType
                                Subsystem = $stepProfile.Subsystem
                            }
                        })
                }
                'latest-history' {
                    $data['latest-history'] = @($rows | ForEach-Object {
                            $jobId = [string]$_.JobId
                            if (-not $jobAliases.ContainsKey($jobId)) {
                                throw [System.IO.InvalidDataException]::new('SQL Agent history references an unrecognized job.')
                            }
                            [pscustomobject][ordered]@{
                                JobAlias = $jobAliases[$jobId]
                                LastRunStatus = if ($null -eq $_.LastRunStatus -or $_.LastRunStatus -is [System.DBNull]) { $null } else { [int]$_.LastRunStatus }
                                LastRunDate = if ($null -eq $_.LastRunDate -or $_.LastRunDate -is [System.DBNull]) { $null } else { [int]$_.LastRunDate }
                                LastRunTime = if ($null -eq $_.LastRunTime -or $_.LastRunTime -is [System.DBNull]) { $null } else { [int]$_.LastRunTime }
                                LastRunDuration = if ($null -eq $_.LastRunDuration -or $_.LastRunDuration -is [System.DBNull]) { $null } else { [int]$_.LastRunDuration }
                                RetriesAttempted = if ($null -eq $_.RetriesAttempted -or $_.RetriesAttempted -is [System.DBNull]) { $null } else { [int]$_.RetriesAttempted }
                            }
                        })
                }
                'history' {
                    $queryHistoryTruncated = $rows.Count -gt $MaximumHistoryRows
                    $boundedRows = @($rows | Select-Object -First $MaximumHistoryRows)
                    [Array]::Reverse($boundedRows)
                    $data.history = @($boundedRows | ForEach-Object {
                            $jobId = [string]$_.JobId
                            if (-not $jobAliases.ContainsKey($jobId)) {
                                throw [System.IO.InvalidDataException]::new('SQL Agent history references an unrecognized job.')
                            }
                            if ($null -eq $_.StepId -or $_.StepId -is [System.DBNull] -or
                                $null -eq $_.RunStatus -or $_.RunStatus -is [System.DBNull] -or
                                $null -eq $_.RunDate -or $_.RunDate -is [System.DBNull] -or
                                $null -eq $_.RunTime -or $_.RunTime -is [System.DBNull] -or
                                $null -eq $_.RunDuration -or $_.RunDuration -is [System.DBNull]) {
                                throw [System.IO.InvalidDataException]::new('SQL Agent history contains missing required values.')
                            }
                            $stepId = [int]$_.StepId
                            if ($stepId -lt 0) {
                                throw [System.IO.InvalidDataException]::new('SQL Agent history step identifier is invalid.')
                            }
                            $statusCode = [int]$_.RunStatus
                            if (-not $historyOutcomeMap.ContainsKey($statusCode)) {
                                throw [System.IO.InvalidDataException]::new('SQL Agent history outcome is unsupported.')
                            }
                            $runDateText = ([int]$_.RunDate).ToString('D8', [System.Globalization.CultureInfo]::InvariantCulture)
                            $runDate = [DateTime]::ParseExact($runDateText, 'yyyyMMdd', [System.Globalization.CultureInfo]::InvariantCulture)
                            $runTimeCode = [int]$_.RunTime
                            if ($runTimeCode -lt 0 -or $runTimeCode -gt 235959) {
                                throw [System.IO.InvalidDataException]::new('SQL Agent history time is invalid.')
                            }
                            $runTimeText = $runTimeCode.ToString('D6', [System.Globalization.CultureInfo]::InvariantCulture)
                            $runTime = [DateTime]::ParseExact($runTimeText, 'HHmmss', [System.Globalization.CultureInfo]::InvariantCulture)
                            $durationCode = [int]$_.RunDuration
                            if ($durationCode -lt 0) {
                                throw [System.IO.InvalidDataException]::new('SQL Agent history duration is invalid.')
                            }
                            $durationHours = [Math]::Floor($durationCode / 10000)
                            $durationMinutes = [Math]::Floor(($durationCode % 10000) / 100)
                            $durationSeconds = $durationCode % 100
                            if ($durationMinutes -gt 59 -or $durationSeconds -gt 59) {
                                throw [System.IO.InvalidDataException]::new('SQL Agent history duration is invalid.')
                            }
                            $retries = if ($null -eq $_.RetriesAttempted -or $_.RetriesAttempted -is [System.DBNull]) {
                                $null
                            }
                            else {
                                [int]$_.RetriesAttempted
                            }
                            if ($null -ne $retries -and $retries -lt 0) {
                                throw [System.IO.InvalidDataException]::new('SQL Agent history retry count is invalid.')
                            }
                            [pscustomobject][ordered]@{
                                JobAlias = $jobAliases[$jobId]
                                StepId = $stepId
                                RunDateLocal = $runDate.ToString('yyyy-MM-dd', [System.Globalization.CultureInfo]::InvariantCulture)
                                RunTimeLocal = $runTime.ToString('HH:mm:ss', [System.Globalization.CultureInfo]::InvariantCulture)
                                Outcome = $historyOutcomeMap[$statusCode]
                                DurationSeconds = [long](($durationHours * 3600) + ($durationMinutes * 60) + $durationSeconds)
                                RetriesAttempted = $retries
                            }
                        })
                    $historyTruncated = $queryHistoryTruncated
                    $historyWindow.Truncated = $historyTruncated
                }
            }
            $recordCount = if ($queryId -eq 'history') { $data.history.Count } else { $rows.Count }
            $queryResults.Add([pscustomobject]@{
                    QueryId = $queryId
                    Required = [bool]$entry.Required
                    Status = 'Succeeded'
                    RecordCount = $recordCount
                    ErrorCode = $null
                })
        }
        catch {
            $exceptionType = $_.Exception.GetType().FullName
            $queryError = $_
            $queryResults.Add([pscustomobject]@{
                    QueryId = $queryId
                    Required = [bool]$entry.Required
                    Status = 'Failed'
                    RecordCount = 0
                    ErrorCode = $exceptionType
                })
            $PSCmdlet.WriteError([System.Management.Automation.ErrorRecord]::new(
                    [System.InvalidOperationException]::new("SQL Agent query '$queryId' failed ($exceptionType)."),
                    "SsasHealth.SqlAgent.QueryFailed.$queryId",
                    [System.Management.Automation.ErrorCategory]::ReadError,
                    $queryId
                ))
        }
        if ($queryError) {
            Complete-SsasHealthExecutionOperation -Operation $queryStep -ErrorRecord $queryError
        }
        else {
            Complete-SsasHealthExecutionOperation -Operation $queryStep -Status Succeeded
        }
    }
    Write-SsasHealthExecutionProgress -Operation $operation -Completed $queryResults.Count -Total @($catalog.Queries).Count -Unit Queries -Force

    $failedCount = @($queryResults | Where-Object Status -eq 'Failed').Count
    $status = if ($failedCount -eq $queryResults.Count) {
        'Failed'
    }
    elseif ($failedCount -gt 0 -or $historyTruncated) {
        'Partial'
    }
    else {
        'Succeeded'
    }
    $evidence = [ordered]@{
        SchemaVersion = '1.3.0'
        RunId = $RunId
        ServerId = $ServerId
        InstanceId = $InstanceId
        CollectionMode = 'Direct'
        CapturedAtUtc = [DateTime]::UtcNow.ToString('o')
        Status = $status
        Queries = @($queryResults.ToArray())
        Jobs = @($data.jobs)
        JobSteps = @($data.steps)
        Schedules = @($data.schedules)
        LatestHistory = @($data['latest-history'])
        History = @($data.history)
        HistoryWindow = $historyWindow
    }
    Write-SsasHealthJson -InputObject $evidence -Path $evidencePath
    if (-not (Test-Json -LiteralPath $evidencePath -SchemaFile $evidenceSchemaPath -ErrorAction Stop)) {
        throw [System.IO.InvalidDataException]::new('SQL Agent evidence does not match its output schema.')
    }

    [pscustomobject]@{
        CollectorName = 'Get-SsasHealthSqlAgentEvidence'
        CollectorVersion = '0.3.0'
        SchemaVersion = '1.3.0'
        RunId = $RunId
        ServerId = $ServerId
        InstanceId = $InstanceId
        Status = $status
        Queries = @($queryResults.ToArray())
    }
}
