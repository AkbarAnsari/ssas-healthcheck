function Invoke-SsasHealthDirectCollectorSet {
    <#
    .SYNOPSIS
    Coordinates the approved collector sequence for one explicit server.
    .DESCRIPTION
    Runners validate targets, approval switches, and ShouldProcess first.
    Isolated collector failures produce sanitized outcomes, never implicit success;
    credentials are passed only in memory to their intended collector.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Server,
        [Parameter(Mandatory)]
        [string] $ComputerName,
        [Parameter(Mandatory)]
        [string] $ServerId,
        [Parameter(Mandatory)]
        [string] $InstanceId,
        [Parameter(Mandatory)]
        [ValidateSet('OnPremises', 'AzureVM', 'AzureAnalysisServices')]
        [string] $Platform,
        [Parameter(Mandatory)]
        [string] $RunId,
        [Parameter(Mandatory)]
        [string] $OutputRoot,
        [System.Management.Automation.PSCredential] $SSASCredential,
        [System.Management.Automation.PSCredential] $WindowsCredential,
        [string] $SqlAgentServer,
        [System.Management.Automation.PSCredential] $SqlAgentCredential,
        [string] $SqlAgentTimeZoneId,
        [ValidatePattern('^\d{4}-\d{2}-\d{2}$')]
        [string] $SqlAgentHistoryStartDate,
        [ValidatePattern('^\d{4}-\d{2}-\d{2}$')]
        [string] $SqlAgentHistoryEndDate,
        [ValidateRange(1, 10000)]
        [int] $SqlAgentHistoryMaximumRows = 5000,
        [switch] $ApproveDeepDivePerfMon,
        [int] $DeepDiveDurationSeconds = 30,
        [int] $DeepDiveSampleIntervalSeconds = 1,
        [int] $DeepDiveMaximumOutputBytes = 1048576,
        [switch] $ApproveXEventCapture,
        [int] $XEventDurationSeconds = 30,
        [string] $XEventSqlServerInstance,
        [System.Management.Automation.PSCredential] $XEventSqlServerCredential,
        [switch] $ApproveAzureEvidence,
        [string] $AzureResourceId,
        [System.Security.SecureString] $AzureAccessToken,
        [DateTimeOffset] $AzureMetricsStartUtc = [DateTimeOffset]::UtcNow.AddHours(-1),
        [DateTimeOffset] $AzureMetricsEndUtc = [DateTimeOffset]::UtcNow,
        [System.Threading.CancellationToken] $CancellationToken = [System.Threading.CancellationToken]::None,
        [object] $TrackingScope
    )

    $collectorResults = [System.Collections.Generic.List[object]]::new()
    $startedAtUtc = [DateTime]::UtcNow.ToString('o')
    # Collectors open their own nodes under this action; unfinished ones are closed by the owning workflow on failure.
    $collectAction = Enter-SsasHealthExecutionOperation -TrackingScope $TrackingScope -NodeType Action `
        -OperationCode 'Collect.Evidence' -Name 'Collect evidence'
    $scope = if ($collectAction) { @{ TrackingScope = $collectAction } } else { @{} }
    if ($Platform -ceq 'AzureAnalysisServices') {
        foreach ($entry in @(
            @{ Name = 'SSASDmv'; Code = 'Collect.SsasDmv'; Status = 'NotVerified'; Reason = 'LivePlatformValidationRequired' }
            @{ Name = 'SSASConfig'; Code = 'Collect.SsasConfig'; Status = 'NotApplicable'; Reason = 'PlatformDoesNotExposeCapability' }
            @{ Name = 'WindowsHost'; Code = 'Collect.WindowsHost'; Status = 'NotApplicable'; Reason = 'PlatformDoesNotExposeCapability' }
            @{ Name = 'PerfMon'; Code = 'Collect.WindowsPerf'; Status = 'NotApplicable'; Reason = 'PlatformDoesNotExposeCapability' }
            @{ Name = 'SQLAgent'; Code = 'Collect.SqlAgent'; Status = 'NotApplicable'; Reason = 'PlatformDoesNotExposeCapability' }
            @{ Name = 'AzureEvidence'; Code = 'Collect.AzureAas'; Status = 'NotVerified'; Reason = 'LivePlatformValidationRequired' }
        )) {
            Register-SsasHealthExecutionSkippedOperation -TrackingScope $collectAction -OperationCode $entry.Code `
                -Name $entry.Name -Status $(if ($entry.Status -eq 'NotApplicable') { 'NotApplicable' } else { 'Skipped' }) `
                -StatusReasonCode $entry.Reason
            $collectorResults.Add([pscustomobject]@{ Collector = $entry.Name; Status = $entry.Status; ErrorCode = $null })
        }
        $endedAtUtc = [DateTime]::UtcNow.ToString('o')
        Write-SsasHealthJson -InputObject ([ordered]@{
            SchemaVersion = '1.0.0'; RunId = $RunId; ServerId = $ServerId; InstanceId = $InstanceId
            CollectionMode = 'Direct'; StartedAtUtc = $startedAtUtc; EndedAtUtc = $endedAtUtc
            Status = 'Partial'; Collectors = @($collectorResults.ToArray())
        }) -Path (Join-Path $OutputRoot "runs/$RunId/$ServerId/collection-status.json")
        Complete-SsasHealthExecutionOperation -Operation $collectAction -Status Partial
        return [pscustomobject]@{
            Status = 'Partial'; RunId = $RunId; ServerId = $ServerId; InstanceId = $InstanceId
            StartedAtUtc = $startedAtUtc; EndedAtUtc = $endedAtUtc; Collectors = @($collectorResults.ToArray())
        }
    }

    try {
        $parameters = @{
            Server = $Server
            ServerId = $ServerId
            InstanceId = $InstanceId
            RunId = $RunId
            OutputRoot = $OutputRoot
            ErrorAction = 'Stop'
            Confirm = $false
        }
        if ($null -ne $SSASCredential) {
            $parameters.Credential = $SSASCredential
        }
        $result = Get-SsasHealthSSASDmvEvidence @parameters @scope
        $collectorResults.Add([pscustomobject]@{
                Collector = 'SSASDmv'
                Status = [string]$result.Status
                ErrorCode = $null
            })
    }
    catch {
        $collectorResults.Add([pscustomobject]@{
                Collector = 'SSASDmv'
                Status = 'Failed'
                ErrorCode = $_.Exception.GetType().FullName
            })
    }

    try {
        $parameters = @{
            Server = $Server
            ComputerName = $ComputerName
            ServerId = $ServerId
            InstanceId = $InstanceId
            RunId = $RunId
            OutputRoot = $OutputRoot
            ErrorAction = 'Stop'
            Confirm = $false
        }
        if ($null -ne $SSASCredential) {
            $parameters.Credential = $SSASCredential
        }
        if ($null -ne $WindowsCredential) {
            $parameters.WindowsCredential = $WindowsCredential
        }
        $result = Get-SsasHealthSSASConfigEvidence @parameters @scope
        $collectorResults.Add([pscustomobject]@{
                Collector = 'SSASConfig'
                Status = [string]$result.Status
                ErrorCode = $null
            })
    }
    catch {
        $collectorResults.Add([pscustomobject]@{
                Collector = 'SSASConfig'
                Status = 'Failed'
                ErrorCode = $_.Exception.GetType().FullName
            })
    }

    try {
        $parameters = @{
            ComputerName = $ComputerName
            ServerId = $ServerId
            InstanceId = $InstanceId
            RunId = $RunId
            OutputRoot = $OutputRoot
            ErrorAction = 'Stop'
            Confirm = $false
        }
        if ($null -ne $WindowsCredential) {
            $parameters.Credential = $WindowsCredential
        }
        $result = Get-SsasHealthWindowsHostEvidence @parameters @scope
        $collectorResults.Add([pscustomobject]@{
                Collector = 'WindowsHost'
                Status = [string]$result.Status
                ErrorCode = $null
            })
    }
    catch {
        $collectorResults.Add([pscustomobject]@{
                Collector = 'WindowsHost'
                Status = 'Failed'
                ErrorCode = $_.Exception.GetType().FullName
            })
    }

    try {
        $result = Get-SsasHealthWindowsPerfCounterEvidence `
            -ComputerName $ComputerName `
            -ServerId $ServerId `
            -InstanceId $InstanceId `
            -RunId $RunId `
            -OutputRoot $OutputRoot `
            -ErrorAction Stop `
            -Confirm:$false `
            @scope
        $collectorResults.Add([pscustomobject]@{
                Collector = 'PerfMon'
                Status = [string]$result.Status
                ErrorCode = $null
            })
    }
    catch {
        $collectorResults.Add([pscustomobject]@{
                Collector = 'PerfMon'
                Status = 'Failed'
                ErrorCode = $_.Exception.GetType().FullName
            })
    }

    if ($ApproveDeepDivePerfMon) {
        try {
            $result = Get-SsasHealthWindowsDeepDivePerfMonEvidence `
                -ComputerName $ComputerName `
                -ServerId $ServerId `
                -InstanceId $InstanceId `
                -RunId $RunId `
                -OutputRoot $OutputRoot `
                -ApproveDeepDive `
                -DurationSeconds $DeepDiveDurationSeconds `
                -SampleIntervalSeconds $DeepDiveSampleIntervalSeconds `
                -MaximumOutputBytes $DeepDiveMaximumOutputBytes `
                -CancellationToken $CancellationToken `
                -ErrorAction Stop `
                -Confirm:$false `
                @scope
            $collectorResults.Add([pscustomobject]@{
                    Collector = 'DeepDivePerfMon'
                    Status = [string]$result.Status
                    ErrorCode = $null
                })
        }
        catch [System.OperationCanceledException] {
            throw
        }
        catch {
            $collectorResults.Add([pscustomobject]@{
                    Collector = 'DeepDivePerfMon'
                    Status = 'Failed'
                    ErrorCode = $_.Exception.GetType().FullName
                })
        }
    }

    if ($ApproveXEventCapture) {
        if ([string]::IsNullOrWhiteSpace($XEventSqlServerInstance)) {
            throw [System.ArgumentException]::new('XEvent capture requires an explicit XEventSqlServerInstance target.')
        }
        try {
            $parameters = @{
                Server = $Server
                ServerId = $ServerId
                InstanceId = $InstanceId
                RunId = $RunId
                OutputRoot = $OutputRoot
                ApproveXEventCapture = $true
                DurationSeconds = $XEventDurationSeconds
                CancellationToken = $CancellationToken
                ErrorAction = 'Stop'
                Confirm = $false
            }
            if ($null -ne $SSASCredential) {
                $parameters.Credential = $SSASCredential
            }
            $result = Get-SsasHealthSSASXEventEvidence @parameters @scope
            $collectorResults.Add([pscustomobject]@{
                    Collector = 'SSASXEvents'
                    Status = [string]$result.Status
                    ErrorCode = $null
                })
        }
        catch [System.OperationCanceledException] {
            throw
        }
        catch {
            $collectorResults.Add([pscustomobject]@{
                    Collector = 'SSASXEvents'
                    Status = 'Failed'
                    ErrorCode = $_.Exception.GetType().FullName
                })
        }

        try {
            $parameters = @{
                SqlServerInstance = $XEventSqlServerInstance
                ServerId = $ServerId
                InstanceId = $InstanceId
                RunId = $RunId
                OutputRoot = $OutputRoot
                ApproveXEventCapture = $true
                DurationSeconds = $XEventDurationSeconds
                CancellationToken = $CancellationToken
                ErrorAction = 'Stop'
                Confirm = $false
            }
            if ($null -ne $XEventSqlServerCredential) {
                $parameters.Credential = $XEventSqlServerCredential
            }
            $result = Get-SsasHealthSqlServerXEventEvidence @parameters @scope
            $collectorResults.Add([pscustomobject]@{
                    Collector = 'SqlServerXEvents'
                    Status = [string]$result.Status
                    ErrorCode = $null
                })
        }
        catch [System.OperationCanceledException] {
            throw
        }
        catch {
            $collectorResults.Add([pscustomobject]@{
                    Collector = 'SqlServerXEvents'
                    Status = 'Failed'
                    ErrorCode = $_.Exception.GetType().FullName
                })
        }
    }

    if ($Platform -eq 'AzureVM') {
        if ($ApproveAzureEvidence) {
            try {
                $result = Get-SsasHealthAzureVMEvidence `
                    -ServerId $ServerId `
                    -InstanceId $InstanceId `
                    -RunId $RunId `
                    -ResourceId $AzureResourceId `
                    -OutputRoot $OutputRoot `
                    -AccessToken $AzureAccessToken `
                    -ApproveAzureRead `
                    -MetricsStartUtc $AzureMetricsStartUtc `
                    -MetricsEndUtc $AzureMetricsEndUtc `
                    -CancellationToken $CancellationToken `
                    -ErrorAction Stop `
                    -Confirm:$false `
                    @scope
                $collectorResults.Add([pscustomobject]@{
                        Collector = 'AzureEvidence'
                        Status = [string]$result.Status
                        ErrorCode = $null
                    })
            }
            catch [System.OperationCanceledException] {
                throw
            }
            catch {
                $collectorResults.Add([pscustomobject]@{
                        Collector = 'AzureEvidence'
                        Status = 'Failed'
                        ErrorCode = $_.Exception.GetType().FullName
                    })
            }
        }
        else {
            Register-SsasHealthExecutionSkippedOperation -TrackingScope $collectAction -OperationCode 'Collect.AzureEvidence' `
                -Name 'Azure VM and Monitor evidence' -StatusReasonCode NotApproved
            $collectorResults.Add([pscustomobject]@{
                    Collector = 'AzureEvidence'
                    Status = 'NotCollected'
                    ErrorCode = $null
                })
        }
    }

    if (-not [string]::IsNullOrWhiteSpace($SqlAgentServer)) {
        try {
            $parameters = @{
                SqlServerInstance = $SqlAgentServer
                ServerId = $ServerId
                InstanceId = $InstanceId
                RunId = $RunId
                OutputRoot = $OutputRoot
                ErrorAction = 'Stop'
                Confirm = $false
            }
            if ($null -ne $SqlAgentCredential) {
                $parameters.Credential = $SqlAgentCredential
            }
            if (-not [string]::IsNullOrWhiteSpace($SqlAgentTimeZoneId)) {
                $parameters.TimeZoneId = $SqlAgentTimeZoneId
            }
            if (-not [string]::IsNullOrWhiteSpace($SqlAgentHistoryStartDate)) {
                $parameters.HistoryStartDate = $SqlAgentHistoryStartDate
            }
            if (-not [string]::IsNullOrWhiteSpace($SqlAgentHistoryEndDate)) {
                $parameters.HistoryEndDate = $SqlAgentHistoryEndDate
            }
            $parameters.MaximumHistoryRows = $SqlAgentHistoryMaximumRows
            $result = Get-SsasHealthSqlAgentEvidence @parameters @scope
            $collectorResults.Add([pscustomobject]@{
                    Collector = 'SQLAgent'
                    Status = [string]$result.Status
                    ErrorCode = $null
                })
        }
        catch {
            $collectorResults.Add([pscustomobject]@{
                    Collector = 'SQLAgent'
                    Status = 'Failed'
                    ErrorCode = $_.Exception.GetType().FullName
                })
        }
    }

    $failedCount = @($collectorResults | Where-Object Status -eq 'Failed').Count
    $runStatus = if ($failedCount -eq $collectorResults.Count) {
        'Failed'
    }
    elseif (@($collectorResults | Where-Object Status -ne 'Succeeded').Count -gt 0) {
        'Partial'
    }
    else {
        'Succeeded'
    }
    $endedAtUtc = [DateTime]::UtcNow.ToString('o')
    $recordStep = Enter-SsasHealthExecutionOperation -TrackingScope $collectAction -OperationCode 'Collect.RecordStatus' -Name 'Record collection status'
    $statusPath = Join-Path $OutputRoot "runs/$RunId/$ServerId/collection-status.json"
    Write-SsasHealthJson -InputObject ([ordered]@{
            SchemaVersion = '1.0.0'
            RunId = $RunId
            ServerId = $ServerId
            InstanceId = $InstanceId
            CollectionMode = 'Direct'
            StartedAtUtc = $startedAtUtc
            EndedAtUtc = $endedAtUtc
            Status = $runStatus
            Collectors = @($collectorResults.ToArray())
        }) -Path $statusPath
    $statusSchemaPath = Join-Path $PSScriptRoot '../../../schemas/raw/direct-run-status.schema.json'
    if (-not (Test-Json -LiteralPath $statusPath -SchemaFile $statusSchemaPath -ErrorAction Stop)) {
        throw [System.IO.InvalidDataException]::new('Direct collection status does not match its schema.')
    }
    Complete-SsasHealthExecutionOperation -Operation $recordStep -Status Succeeded
    Complete-SsasHealthExecutionOperation -Operation $collectAction

    [pscustomobject]@{
        Status = $runStatus
        StartedAtUtc = $startedAtUtc
        EndedAtUtc = $endedAtUtc
        Collectors = @($collectorResults.ToArray())
        StatusPath = $statusPath
    }
}
