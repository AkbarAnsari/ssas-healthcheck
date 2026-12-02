function Get-SsasHealthWindowsHostEvidence {
    <#
    .SYNOPSIS
    Collects a read-only, redacted Windows host baseline through CIM.

    .DESCRIPTION
    Queries a fixed allowlist of Win32 CIM classes. Only explicitly selected
    properties are persisted; service account names, domains, IP addresses,
    and credentials are excluded. Remote CIM collection requires an explicit
    computer name and uses an in-memory PSCredential only when supplied.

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
        [System.Management.Automation.PSCredential] $Credential
    )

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
            Properties = @('CSName', 'Caption', 'Version', 'BuildNumber', 'OSArchitecture', 'LastBootUpTime', 'TotalVisibleMemorySize')
        },
        [pscustomobject]@{
            Name = 'computer-system'
            ClassName = 'Win32_ComputerSystem'
            Required = $true
            Properties = @('Name', 'Manufacturer', 'Model', 'SystemType', 'NumberOfProcessors', 'NumberOfLogicalProcessors', 'TotalPhysicalMemory', 'HypervisorPresent', 'PCSystemType')
        },
        [pscustomobject]@{
            Name = 'processors'
            ClassName = 'Win32_Processor'
            Required = $true
            Properties = @('Name', 'Manufacturer', 'Family', 'NumberOfCores', 'NumberOfLogicalProcessors', 'MaxClockSpeed', 'SocketDesignation')
        },
        [pscustomobject]@{
            Name = 'volumes'
            ClassName = 'Win32_LogicalDisk'
            Required = $true
            Filter = 'DriveType = 3'
            Properties = @('DeviceID', 'FileSystem', 'DriveType', 'Size', 'FreeSpace')
        },
        [pscustomobject]@{
            Name = 'page-files'
            ClassName = 'Win32_PageFileUsage'
            Properties = @('Name', 'AllocatedBaseSize', 'CurrentUsage', 'PeakUsage')
        },
        [pscustomobject]@{
            Name = 'relevant-services'
            ClassName = 'Win32_Service'
            Filter = 'Name = ''W32Time'' OR Name = ''MSSQLServerOLAPService'' OR Name LIKE ''MSOLAP$%'''
            Properties = @('Name', 'DisplayName', 'State', 'StartMode', 'DelayedAutoStart')
        },
        [pscustomobject]@{
            Name = 'network-adapters'
            ClassName = 'Win32_NetworkAdapter'
            Filter = 'PhysicalAdapter = TRUE'
            Properties = @('Name', 'Manufacturer', 'NetConnectionID', 'NetEnabled', 'NetConnectionStatus', 'Speed', 'PhysicalAdapter')
        },
        [pscustomobject]@{
            Name = 'time-zone'
            ClassName = 'Win32_TimeZone'
            Properties = @('Caption', 'Bias', 'StandardName', 'DaylightName')
        }
    )

    $null = New-Item -ItemType Directory -Path $evidencePath -Force -ErrorAction Stop
    $componentResults = [System.Collections.Generic.List[object]]::new()
    $componentData = @{}
    foreach ($component in $components) {
        $cimParameters = @{
            ClassName = $component.ClassName
            ErrorAction = 'Stop'
        }
        if ($component.Filter) {
            $cimParameters.Filter = $component.Filter
        }
        if (-not $isLocal) {
            $cimParameters.ComputerName = $ComputerName
        }
        if ($PSBoundParameters.ContainsKey('Credential')) {
            $cimParameters.Credential = $Credential
        }

        try {
            $instances = @(Get-CimInstance @cimParameters)
            $selected = @($instances | Select-Object -Property $component.Properties)
            $componentPath = Join-Path $evidencePath "$($component.Name).json"
            Write-SsasHealthJson -InputObject @($selected) -Path $componentPath
            $hash = Get-SsasHealthSha256 -Path $componentPath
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
                    ClassName = $component.ClassName
                    Required = [bool]$component.Required
                    Status = $componentStatus
                    RecordCount = $selected.Count
                    Sha256 = $hash
                    OutputPath = $componentPath
                    ErrorCode = if ($componentStatus -eq 'Failed') { 'EmptyRequiredCimResult' } else { $null }
                    ErrorMessage = if ($componentStatus -eq 'Failed') { 'Required CIM class returned no records.' } else { $null }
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
            $exceptionType = $_.Exception.GetType().FullName
            $componentData[$component.Name] = @()
            $componentResults.Add([pscustomobject]@{
                    Component = $component.Name
                    ClassName = $component.ClassName
                    Required = [bool]$component.Required
                    Status = 'Failed'
                    RecordCount = 0
                    Sha256 = $null
                    OutputPath = $null
                    ErrorCode = $exceptionType
                    ErrorMessage = 'CIM collection failed; exception details were not serialized.'
                })
            $PSCmdlet.WriteError([System.Management.Automation.ErrorRecord]::new(
                    [System.InvalidOperationException]::new("Windows host component $($component.Name) failed ($exceptionType)."),
                    "SsasHealth.Windows.CimCollectionFailed.$($component.Name)",
                    [System.Management.Automation.ErrorCategory]::ReadError,
                    $component.Name
                ))
        }
    }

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
        SchemaVersion = '1.0.0'
        RunId = $RunId
        ServerId = $ServerId
        InstanceId = $InstanceId
        TargetComputerName = $ComputerName
        CollectedAtUtc = $collectedAtUtc
        OperatingSystem = @($componentData['operating-system'])
        ComputerSystem = @($componentData['computer-system'])
        Processors = @($componentData.processors)
        PageFiles = @($componentData['page-files'])
        RelevantServices = @($componentData['relevant-services'])
        NetworkAdapters = @($componentData['network-adapters'])
        TimeZone = @($componentData['time-zone'])
        Components = @($componentResults.ToArray())
        RedactionState = 'Applied'
        Status = $status
    }
    $storageConfig = [ordered]@{
        SchemaVersion = '1.0.0'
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
        CollectorVersion = '0.1.0'
        SchemaVersion = '1.0.0'
        RunId = $RunId
        ServerId = $ServerId
        InstanceId = $InstanceId
        CollectionMode = 'Direct'
        Status = $status
        CollectedAtUtc = $collectedAtUtc
        Components = @($componentResults.ToArray())
        HostConfigPath = Join-Path $evidencePath 'host-config.json'
        StorageConfigPath = Join-Path $evidencePath 'storage-config.json'
        OutputPath = $evidencePath
    }
    Write-SsasHealthJson -InputObject $result -Path (Join-Path $evidencePath 'collector-status.json')
    $result
}
