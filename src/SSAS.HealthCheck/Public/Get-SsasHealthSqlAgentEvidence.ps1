function Get-SsasHealthSqlAgentEvidence {
    <#
    .SYNOPSIS
    Collects a read-only SQL Agent inventory from a SQL Server msdb database.

    .DESCRIPTION
    Runs three fixed SELECT queries for job metadata, schedules, and latest
    job outcomes. It does not collect step commands, history messages, owner
    identities, or credential material.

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
        [System.Management.Automation.PSCredential] $Credential
    )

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
    }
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
        schedules = @()
        'latest-history' = @()
    }
    # Job IDs join the three query results in memory and are replaced by opaque aliases before persistence.
    $jobAliases = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($entry in @($catalog.Queries)) {
        $queryId = [string]$entry.QueryId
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
            }
            $queryResults.Add([pscustomobject]@{
                    QueryId = $queryId
                    Required = [bool]$entry.Required
                    Status = 'Succeeded'
                    RecordCount = $rows.Count
                    ErrorCode = $null
                })
        }
        catch {
            $exceptionType = $_.Exception.GetType().FullName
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
    }

    $failedCount = @($queryResults | Where-Object Status -eq 'Failed').Count
    $status = if ($failedCount -eq $queryResults.Count) {
        'Failed'
    }
    elseif ($failedCount -gt 0) {
        'Partial'
    }
    else {
        'Succeeded'
    }
    $evidence = [ordered]@{
        SchemaVersion = '1.1.0'
        RunId = $RunId
        ServerId = $ServerId
        InstanceId = $InstanceId
        CollectionMode = 'Direct'
        CapturedAtUtc = [DateTime]::UtcNow.ToString('o')
        Status = $status
        Queries = @($queryResults.ToArray())
        Jobs = @($data.jobs)
        Schedules = @($data.schedules)
        LatestHistory = @($data['latest-history'])
    }
    Write-SsasHealthJson -InputObject $evidence -Path $evidencePath
    if (-not (Test-Json -LiteralPath $evidencePath -SchemaFile $evidenceSchemaPath -ErrorAction Stop)) {
        throw [System.IO.InvalidDataException]::new('SQL Agent evidence does not match its output schema.')
    }

    [pscustomobject]@{
        CollectorName = 'Get-SsasHealthSqlAgentEvidence'
        CollectorVersion = '0.1.0'
        SchemaVersion = '1.1.0'
        RunId = $RunId
        ServerId = $ServerId
        InstanceId = $InstanceId
        Status = $status
        Queries = @($queryResults.ToArray())
    }
}
