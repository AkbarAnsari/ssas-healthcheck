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
        [ValidateSet('OnPremises', 'AzureVM')]
        [string] $Platform,
        [Parameter(Mandatory)]
        [string] $RunId,
        [Parameter(Mandatory)]
        [string] $OutputRoot,
        [System.Management.Automation.PSCredential] $SSASCredential,
        [System.Management.Automation.PSCredential] $WindowsCredential,
        [string] $SqlAgentServer,
        [System.Management.Automation.PSCredential] $SqlAgentCredential,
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
        [System.Threading.CancellationToken] $CancellationToken = [System.Threading.CancellationToken]::None
    )

    $collectorResults = [System.Collections.Generic.List[object]]::new()
    $startedAtUtc = [DateTime]::UtcNow.ToString('o')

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
        $result = Get-SsasHealthSSASDmvEvidence @parameters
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
        $result = Get-SsasHealthWindowsHostEvidence @parameters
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
            -Confirm:$false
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
                -Confirm:$false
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
            $result = Get-SsasHealthSSASXEventEvidence @parameters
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
            $result = Get-SsasHealthSqlServerXEventEvidence @parameters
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
                    -Confirm:$false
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
            $result = Get-SsasHealthSqlAgentEvidence @parameters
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

    [pscustomobject]@{
        Status = $runStatus
        StartedAtUtc = $startedAtUtc
        EndedAtUtc = $endedAtUtc
        Collectors = @($collectorResults.ToArray())
        StatusPath = $statusPath
    }
}
