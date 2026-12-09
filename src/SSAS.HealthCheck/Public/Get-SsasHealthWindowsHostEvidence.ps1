function Get-SsasHealthWindowsHostEvidence {
    <#
    .SYNOPSIS
    Collects a read-only, redacted Windows host baseline through CIM.

    .DESCRIPTION
    Queries a fixed allowlist of Win32 CIM classes. Only explicitly selected
    properties are persisted; service account names, domains, IP addresses,
    and credentials are excluded. Remote CIM collection requires an explicit
    computer name and uses an in-memory PSCredential only when supplied.

    .OUTPUTS
    PSCustomObject with host/storage collector status and component outcomes.

    .NOTES
    Writes only selected CIM fields and sanitized errors. Required empty
    classes fail; querying the local host is live collection, not an offline test.

    .PARAMETER ComputerName
    Explicit local target ('.', localhost, or this computer's name) or approved
    remote Windows computer name.

    .PARAMETER ServerId
    Stable inventory identifier used for the evidence output path.

    .PARAMETER InstanceId
    Stable SSAS instance identifier associated with this host evidence.

    .PARAMETER RunId
    Run identifier used for the evidence output path.

    .PARAMETER OutputRoot
    Evidence package root. Files are written under runs/<RunId>/<ServerId>/host.

    .PARAMETER Credential
    Optional in-memory credential for explicitly approved remote CIM access.

    .PARAMETER OperationalOutputRoot
    Optional access-controlled directory outside the evidence package that receives execution tracking.

    .PARAMETER TrackingScope
    Execution scope supplied by a parent operation; omit when invoking the command directly.

    .EXAMPLE
    Get-SsasHealthWindowsHostEvidence -ComputerName . -ServerId SYN-01 -InstanceId SYN-01\TABULAR -RunId pilot-001 -OutputRoot .\EvidencePack -WhatIf
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Low')]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string] $ComputerName,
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
        [string] $OperationalOutputRoot,
        [object] $TrackingScope
    )

    $tracked = Invoke-SsasHealthTrackedCommand -Command $MyInvocation.MyCommand -BoundParameters $PSBoundParameters -Specification @{
        OperationCode = 'Collect.WindowsHost'
        Name = 'Windows host collection'
        Placement = 'ServerCollection'
        ServerIdParameter = 'ServerId'
        InstanceIdParameter = 'InstanceId'
        RunIdParameter = 'RunId'
        EvidenceRootParameter = 'OutputRoot'
        TargetParameters = @{ HostName = 'ComputerName' }
    }
    if ($tracked.Handled) { return $tracked.Output }
    $operation = Get-SsasHealthExecutionSelf -Scope $TrackingScope -Command $MyInvocation.MyCommand

    $InstanceId = ConvertTo-SsasHealthOpaqueInstanceId -InstanceId $InstanceId
    $shortComputerName = ($ComputerName -split '\.', 2)[0]
    $isLocal = $ComputerName -in @('.', 'localhost', '127.0.0.1', $env:COMPUTERNAME) -or
        $shortComputerName -ieq $env:COMPUTERNAME
    if ($isLocal -and $PSBoundParameters.ContainsKey('Credential')) {
        throw [System.ArgumentException]::new('Do not pass Credential for local CIM collection.')
    }

    $outputRootFull = Get-SsasHealthFullPath -Path $OutputRoot
    $evidencePath = Join-Path $outputRootFull "runs/$RunId/$ServerId/host"
    if (-not $PSCmdlet.ShouldProcess($ComputerName, "Collect read-only Windows host evidence for $ServerId")) {
        return [pscustomobject]@{
            CollectorName = 'Get-SsasHealthWindowsHostEvidence'
            RunId = $RunId
            ServerId = $ServerId
            InstanceId = $InstanceId
            Status = 'NotCollected'
            CollectionMode = 'Direct'
            Components = @()
            OutputPath = $evidencePath
        }
    }

    $components = @(
        [pscustomobject]@{
            Name = 'operating-system'
            ClassName = 'Win32_OperatingSystem'
            Required = $true
            Properties = @('Caption', 'Version', 'BuildNumber', 'OSArchitecture', 'LastBootUpTime', 'TotalVisibleMemorySize')
        },
        [pscustomobject]@{
            Name = 'computer-system'
            ClassName = 'Win32_ComputerSystem'
            Required = $true
            Properties = @('NumberOfProcessors', 'NumberOfLogicalProcessors', 'TotalPhysicalMemory', 'HypervisorPresent', 'PCSystemType')
        },
        [pscustomobject]@{
            Name = 'processors'
            ClassName = 'Win32_Processor'
            Required = $true
            Properties = @('NumberOfCores', 'NumberOfEnabledCore', 'NumberOfLogicalProcessors', 'MaxClockSpeed')
        },
        [pscustomobject]@{
            Name = 'volumes'
            ClassName = 'Win32_LogicalDisk'
            Required = $true
            Filter = 'DriveType = 3'
            Properties = @('FileSystem', 'DriveType', 'Size', 'FreeSpace')
        },
        [pscustomobject]@{
            Name = 'page-files'
            ClassName = 'Win32_PageFileUsage'
            Properties = @('AllocatedBaseSize', 'CurrentUsage', 'PeakUsage')
        },
        [pscustomobject]@{
            Name = 'relevant-services'
            ClassName = 'Win32_Service'
            Filter = 'Name = ''W32Time'' OR Name = ''MSSQLServerOLAPService'' OR Name LIKE ''MSOLAP$%'''
            Properties = @('State', 'StartMode', 'DelayedAutoStart')
        },
        [pscustomobject]@{
            Name = 'network-adapters'
            ClassName = 'Win32_NetworkAdapter'
            Filter = 'PhysicalAdapter = TRUE'
            Properties = @('NetEnabled', 'NetConnectionStatus', 'Speed', 'PhysicalAdapter')
        },
        [pscustomobject]@{
            Name = 'time-zone'
            ClassName = 'Win32_TimeZone'
            Properties = @('Bias')
        },
        [pscustomobject]@{
            Name = 'numa-topology'
            Method = 'Numa'
            Required = $false
            NotApplicableReasonCode = 'NumaTopologyUnavailable'
            NotApplicableReason = 'NUMA topology is unavailable from the Windows API.'
        },
        [pscustomobject]@{
            Name = 'power-plan'
            ClassName = 'Win32_PowerPlan'
            Namespace = 'root\cimv2\power'
            Filter = 'IsActive = TRUE'
            Properties = @('IsActive', 'ElementName')
            Required = $false
            NotApplicableReasonCode = 'NoActivePowerPlan'
            NotApplicableReason = 'No active power plan was returned.'
        },
        [pscustomobject]@{
            Name = 'time-source'
            Method = 'TimeSource'
            Required = $false
            NotApplicableReasonCode = 'NoTimeSourceReported'
            NotApplicableReason = 'Windows Time did not report a source.'
        }
    )

    $null = New-Item -ItemType Directory -Path $evidencePath -Force -ErrorAction Stop
    $componentResults = [System.Collections.Generic.List[object]]::new()
    $componentData = @{}
    $completedComponents = 0
    foreach ($component in $components) {
        Write-SsasHealthExecutionProgress -Operation $operation -Completed $completedComponents -Total $components.Count -Unit Components
        $componentStep = Enter-SsasHealthExecutionOperation -TrackingScope $operation -OperationCode 'Collect.WindowsHost.Component' `
            -Name "Collect component $($component.Name)" -Mandatory ([bool]$component.Required)
        $componentError = $null
        $cimParameters = @{
            ClassName = $component.ClassName
            ErrorAction = 'Stop'
        }
        if ($component.Filter) {
            $cimParameters.Filter = $component.Filter
        }
        if ($component.Namespace) {
            $cimParameters.Namespace = $component.Namespace
        }
        if (-not $isLocal) {
            $cimParameters.ComputerName = $ComputerName
        }
        if ($PSBoundParameters.ContainsKey('Credential')) {
            $cimParameters.Credential = $Credential
        }

        try {
            if ($component.Method -eq 'Numa') {
                $selected = @(Invoke-SsasHealthNumaTopologyQuery -ComputerName $ComputerName -IsLocal $isLocal -Credential $Credential)
            }
            elseif ($component.Method -eq 'TimeSource') {
                $timeSource = Get-SsasHealthWindowsTimeSource -ComputerName $ComputerName -IsLocal $isLocal
                $sourceCategory = ConvertTo-SsasHealthTimeSourceCategory -Source $timeSource
                $selected = if ($sourceCategory -eq 'Unknown') {
                    @()
                }
                else {
                    @([pscustomobject]@{ SourceCategory = $sourceCategory })
                }
            }
            else {
                $instances = @(Get-CimInstance @cimParameters)
                $selected = @($instances | Select-Object -Property $component.Properties)
                if ($component.Name -eq 'power-plan') {
                    $selected = @($selected | ForEach-Object {
                        [pscustomobject]@{
                            IsActive = if ($null -eq $_.IsActive) { $null } else { [bool]$_.IsActive }
                            PlanCategory = ConvertTo-SsasHealthPowerPlanCategory -PlanName ([string]$_.ElementName)
                        }
                    })
                }
            }
            $componentData[$component.Name] = @($selected)
            $componentStatus = if ($selected.Count -gt 0) {
                'Succeeded'
            }
            elseif ($component.Required) {
                'Failed'
            }
            else {
                'NotApplicable'
            }
            $componentResults.Add([pscustomobject]@{
                    Component = $component.Name
                    Required = [bool]$component.Required
                    Status = $componentStatus
                    RecordCount = $selected.Count
                    ErrorCode = if ($componentStatus -eq 'Failed') { 'EmptyRequiredCimResult' } else { $null }
                    ErrorMessage = if ($componentStatus -eq 'Failed') { 'Required CIM class returned no records.' } else { $null }
                    StatusReasonCode = if ($componentStatus -eq 'NotApplicable') { $component.NotApplicableReasonCode ?? 'NoRecordsReturned' } else { $null }
                    StatusReason = if ($componentStatus -eq 'NotApplicable') { $component.NotApplicableReason ?? 'Optional component returned no records.' } else { $null }
                })
            if ($componentStatus -eq 'Failed') {
                $PSCmdlet.WriteError([System.Management.Automation.ErrorRecord]::new(
                        [System.InvalidOperationException]::new("Windows host component $($component.Name) returned no records."),
                        "SsasHealth.Windows.CimResultEmpty.$($component.Name)",
                        [System.Management.Automation.ErrorCategory]::ObjectNotFound,
                        $component.Name
                    ))
            }
        }
        catch {
            $isOptionalClassUnavailable = -not $component.Required -and
                (Test-SsasHealthCimClassUnavailable -Exception $_.Exception)
            if ($isOptionalClassUnavailable) {
                $componentData[$component.Name] = @()
                $componentResults.Add([pscustomobject]@{
                        Component = $component.Name
                        Required = $false
                        Status = 'NotApplicable'
                        RecordCount = 0
                        ErrorCode = $null
                        ErrorMessage = $null
                        StatusReasonCode = 'OptionalClassUnavailable'
                        StatusReason = 'Optional CIM class is unavailable on the target.'
                    })
                $componentError = $null
            }
            else {
                $exceptionType = $_.Exception.GetType().FullName
                $componentError = $_
                $componentData[$component.Name] = @()
                $componentResults.Add([pscustomobject]@{
                        Component = $component.Name
                        Required = [bool]$component.Required
                        Status = 'Failed'
                        RecordCount = 0
                        ErrorCode = $exceptionType
                        ErrorMessage = 'Windows host collection failed; exception details were not serialized.'
                        StatusReasonCode = $null
                        StatusReason = $null
                    })
                $PSCmdlet.WriteError([System.Management.Automation.ErrorRecord]::new(
                        [System.InvalidOperationException]::new("Windows host component $($component.Name) failed ($exceptionType)."),
                        "SsasHealth.Windows.CollectionFailed.$($component.Name)",
                        [System.Management.Automation.ErrorCategory]::ReadError,
                        $component.Name
                    ))
            }
        }
        $componentOutcome = $componentResults[$componentResults.Count - 1].Status
        if ($componentOutcome -eq 'Failed' -and $componentError) {
            Complete-SsasHealthExecutionOperation -Operation $componentStep -ErrorRecord $componentError
        }
        elseif ($componentOutcome -eq 'NotApplicable') {
            Complete-SsasHealthExecutionOperation -Operation $componentStep -Status NotApplicable `
                -StatusReasonCode ([string]$componentResults[$componentResults.Count - 1].StatusReasonCode)
        }
        else {
            Complete-SsasHealthExecutionOperation -Operation $componentStep -Status $componentOutcome
        }
        $completedComponents++
    }
    Write-SsasHealthExecutionProgress -Operation $operation -Completed $completedComponents -Total $components.Count -Unit Components -Force

    $successfulCount = @($componentResults | Where-Object Status -eq 'Succeeded').Count
    $failedCount = @($componentResults | Where-Object Status -eq 'Failed').Count
    $requiredCount = @($componentResults | Where-Object Required).Count
    $requiredFailureCount = @($componentResults | Where-Object { $_.Required -and $_.Status -eq 'Failed' }).Count
    $status = if ($failedCount -eq 0) {
        'Succeeded'
    }
    elseif ($requiredFailureCount -eq $requiredCount -or $successfulCount -eq 0) {
        'Failed'
    }
    else {
        'Partial'
    }
    $collectedAtUtc = [DateTime]::UtcNow.ToString('o')

    $hostConfig = [ordered]@{
        SchemaVersion = '1.2.0'
        RunId = $RunId
        ServerId = $ServerId
        InstanceId = $InstanceId
        CollectedAtUtc = $collectedAtUtc
        OperatingSystem = @($componentData['operating-system'])
        ComputerSystem = @($componentData['computer-system'])
        Processors = @($componentData.processors)
        NumaNodes = @($componentData['numa-topology'])
        PowerPlan = @($componentData['power-plan'])
        TimeSource = @($componentData['time-source'])
        PageFiles = @($componentData['page-files'])
        RelevantServices = @($componentData['relevant-services'])
        NetworkAdapters = @($componentData['network-adapters'])
        TimeZone = @($componentData['time-zone'])
        Components = @($componentResults.ToArray())
        RedactionState = 'Applied'
        Status = $status
    }
    $storageConfig = [ordered]@{
        SchemaVersion = '1.1.0'
        RunId = $RunId
        ServerId = $ServerId
        InstanceId = $InstanceId
        CollectedAtUtc = $collectedAtUtc
        Volumes = @($componentData.volumes)
        PageFiles = @($componentData['page-files'])
        Status = if (@($componentResults | Where-Object Component -in @('volumes', 'page-files') | Where-Object Status -eq 'Failed').Count -gt 0) {
            'Partial'
        } else {
            'Succeeded'
        }
    }
    Write-SsasHealthJson -InputObject $hostConfig -Path (Join-Path $evidencePath 'host-config.json')
    Write-SsasHealthJson -InputObject $storageConfig -Path (Join-Path $evidencePath 'storage-config.json')

    $result = [pscustomobject]@{
        CollectorName = 'Get-SsasHealthWindowsHostEvidence'
        CollectorVersion = '0.2.0'
        SchemaVersion = '1.2.0'
        RunId = $RunId
        ServerId = $ServerId
        InstanceId = $InstanceId
        CollectionMode = 'Direct'
        Status = $status
        CollectedAtUtc = $collectedAtUtc
        Components = @($componentResults.ToArray())
    }
    Write-SsasHealthJson -InputObject $result -Path (Join-Path $evidencePath 'collector-status.json')
    $result
}
