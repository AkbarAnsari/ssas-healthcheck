function Get-SsasHealthSSASConfigEvidence {
    <#
    .SYNOPSIS
    Collects a privacy-minimized summary of SSAS configuration and log metadata.

    .DESCRIPTION
    Direct mode reads the instance's DataDir and LogDir properties, then reads
    the configuration and log files without persisting their contents. Offline
    mode parses the same files from explicit paths outside the evidence root.

    .PARAMETER Server
    Explicit SSAS server or named instance for direct collection.

    .PARAMETER ComputerName
    Local or remote Windows host that owns the SSAS instance.

    .PARAMETER IniPath
    Offline path to msmdsrv.ini. The source must be outside OutputRoot.

    .PARAMETER LogPath
    Offline path to msmdsrv.log. The source must be outside OutputRoot.

    .PARAMETER TimeZoneId
    Optional Windows time-zone ID for interpreting timezone-naive offline log timestamps.
    Without it, local timestamps remain unknown and UTC timestamps are null.

    .PARAMETER ServerId
    Opaque inventory identifier used in the evidence path.

    .PARAMETER InstanceId
    Instance identifier associated with the evidence.

    .PARAMETER RunId
    Run identifier used in the evidence path.

    .PARAMETER OutputRoot
    Evidence package root. The sanitized artifact is written under ssas/config.

    .PARAMETER Credential
    Optional in-memory SSAS credential used only for the fixed properties query.

    .PARAMETER WindowsCredential
    Optional in-memory credential used only for approved remote PowerShell remoting.

    .PARAMETER OperationalOutputRoot
    Optional access-controlled directory outside the package for execution tracking.

    .PARAMETER TrackingScope
    Execution scope supplied by a parent workflow.

    .EXAMPLE
    Get-SsasHealthSSASConfigEvidence -Server 'synthetic-a.example.invalid\TABULAR' `
        -ComputerName 'synthetic-a.example.invalid' -ServerId SYN-A -InstanceId instance-0001 `
        -RunId config-001 -OutputRoot .\out\config-001 -WhatIf

    .EXAMPLE
    Get-SsasHealthSSASConfigEvidence -IniPath .\approved-input\msmdsrv.ini `
        -LogPath .\approved-input\msmdsrv.log -TimeZoneId 'UTC' -ServerId SYN-A `
        -InstanceId instance-0001 -RunId config-002 -OutputRoot .\out\config-002
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Low', DefaultParameterSetName = 'Direct')]
    param(
        [Parameter(Mandatory, ParameterSetName = 'Direct')]
        [ValidateNotNullOrEmpty()]
        [string] $Server,
        [Parameter(Mandatory, ParameterSetName = 'Direct')]
        [ValidateNotNullOrEmpty()]
        [string] $ComputerName,
        [Parameter(Mandatory, ParameterSetName = 'Offline')]
        [ValidateNotNullOrEmpty()]
        [string] $IniPath,
        [Parameter(Mandatory, ParameterSetName = 'Offline')]
        [ValidateNotNullOrEmpty()]
        [string] $LogPath,
        [Parameter(ParameterSetName = 'Offline')]
        [ValidateNotNullOrEmpty()]
        [string] $TimeZoneId,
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
        [Parameter(ParameterSetName = 'Direct')]
        [System.Management.Automation.PSCredential] $Credential,
        [Parameter(ParameterSetName = 'Direct')]
        [System.Management.Automation.PSCredential] $WindowsCredential,
        [string] $OperationalOutputRoot,
        [object] $TrackingScope
    )

    $tracked = Invoke-SsasHealthTrackedCommand -Command $MyInvocation.MyCommand -BoundParameters $PSBoundParameters -Specification @{
        OperationCode = 'Collect.SsasConfig'
        Name = 'SSAS configuration and log summary'
        Placement = 'ServerCollection'
        ServerIdParameter = 'ServerId'
        InstanceIdParameter = 'InstanceId'
        RunIdParameter = 'RunId'
        EvidenceRootParameter = 'OutputRoot'
        TargetParameters = @{ HostName = 'ComputerName'; SsasInstance = 'Server' }
    }
    if ($tracked.Handled) { return $tracked.Output }
    $operation = Get-SsasHealthExecutionSelf -Scope $TrackingScope -Command $MyInvocation.MyCommand

    $InstanceId = ConvertTo-SsasHealthOpaqueInstanceId -InstanceId $InstanceId
    $outputRootFull = Get-SsasHealthFullPath -Path $OutputRoot
    $evidenceDirectory = Join-Path $outputRootFull "runs/$RunId/$ServerId/ssas/config"
    $evidencePath = Join-Path $evidenceDirectory 'config-summary.json'
    $target = if ($PSCmdlet.ParameterSetName -eq 'Direct') {
        "$ServerId ($Server / $ComputerName)"
    }
    else {
        "$ServerId (offline SSAS configuration inputs)"
    }
    if (-not $PSCmdlet.ShouldProcess($target, 'Read and write minimized SSAS configuration evidence')) {
        return [pscustomobject]@{
            Status = 'NotCollected'
            RunId = $RunId
            ServerId = $ServerId
            InstanceId = $InstanceId
            OutputPath = $evidencePath
        }
    }
    if (Test-Path -LiteralPath $evidencePath) {
        throw [System.IO.InvalidDataException]::new('SSAS configuration evidence already exists; refusing to overwrite it.')
    }

    $configurationText = $null
    $logText = $null
    $timeZoneSource = ''
    $sourceConfigurationStatus = 'Succeeded'
    $sourceConfigurationError = $null
    $sourceLogStatus = 'Succeeded'
    $sourceLogError = $null
    $reasonCode = $null
    $directDirectories = @()

    if ($PSCmdlet.ParameterSetName -eq 'Direct') {
        $invokeCommand = Get-Command -Name Invoke-ASCmd -ErrorAction SilentlyContinue
        if (-not $invokeCommand) {
            throw [System.InvalidOperationException]::new('Invoke-ASCmd is unavailable. Install the approved SqlServer module before direct collection.')
        }
        $discoverStep = Enter-SsasHealthExecutionOperation -TrackingScope $operation `
            -OperationCode 'Collect.SsasConfig.DiscoverPaths' -Name 'Discover SSAS configuration and log directories'
        try {
            $pathProperties = @(Get-SsasHealthPrivacyPolicy).SsasConfigPathProperties
            if (@('DataDir', 'LogDir' | Where-Object { $_ -notin $pathProperties }).Count -gt 0) {
                throw [System.IO.InvalidDataException]::new('The privacy allowlist does not permit the required SSAS path properties.')
            }
            $invokeParameters = @{ Server = $Server; ErrorAction = 'Stop' }
            if ($null -ne $Credential) {
                $invokeParameters.Credential = $Credential
            }
            $query = "SELECT PropertyName, Value FROM `$SYSTEM.DISCOVER_PROPERTIES WHERE PropertyName IN ('DataDir', 'LogDir')"
            $response = Invoke-ASCmd @invokeParameters -Query $query
            if ($response -isnot [string]) {
                $response = @($response) -join [Environment]::NewLine
            }
            $rows = @(ConvertFrom-SsasHealthXmlRow -Xml ([string]$response))
            $properties = @{}
            foreach ($row in $rows) {
                $name = [string]$row.PropertyName
                if ($name -in @('DataDir', 'LogDir') -and -not $properties.ContainsKey($name)) {
                    $properties[$name] = [string]$row.Value
                }
                elseif ($name -in @('DataDir', 'LogDir')) {
                    throw [System.IO.InvalidDataException]::new('SSAS path discovery returned duplicate properties.')
                }
            }
            Complete-SsasHealthExecutionOperation -Operation $discoverStep -Status Succeeded
        }
        catch {
            Write-SsasHealthExecutionFailure -Operation $discoverStep -ErrorRecord $_
            throw [System.InvalidOperationException]::new('SSAS configuration path discovery failed.')
        }

        if (-not $properties.ContainsKey('DataDir') -or -not $properties.ContainsKey('LogDir') -or
            [string]::IsNullOrWhiteSpace($properties.DataDir) -or [string]::IsNullOrWhiteSpace($properties.LogDir)) {
            $sourceConfigurationStatus = 'NotApplicable'
            $sourceConfigurationError = 'PropertiesUnavailable'
            $sourceLogStatus = 'NotApplicable'
            $sourceLogError = 'PropertiesUnavailable'
            $reasonCode = 'PropertiesUnavailable'
        }
        else {
            $readStep = Enter-SsasHealthExecutionOperation -TrackingScope $operation `
                -OperationCode 'Collect.SsasConfig.ReadFiles' -Name 'Read bounded SSAS configuration and log files'
            $shortComputerName = ($ComputerName -split '\.', 2)[0]
            $isLocal = $ComputerName -in @('.', 'localhost', '127.0.0.1', $env:COMPUTERNAME) -or
                $shortComputerName -ieq $env:COMPUTERNAME
            $reader = Get-SsasHealthSSASConfigFileContent
            try {
                if ($isLocal) {
                    $remoteResult = & $reader $properties.DataDir $properties.LogDir
                }
                else {
                    $remoteParameters = @{
                        ComputerName = $ComputerName
                        ScriptBlock = $reader
                        ArgumentList = @($properties.DataDir, $properties.LogDir)
                        ErrorAction = 'Stop'
                    }
                    if ($null -ne $WindowsCredential) {
                        $remoteParameters.Credential = $WindowsCredential
                    }
                    $remoteResult = Invoke-Command @remoteParameters
                }
                if ($remoteResult.Count -ne 1) {
                    throw [System.IO.InvalidDataException]::new('Remote SSAS file read returned an unexpected result count.')
                }
                $remoteResult = $remoteResult[0]
                $configurationText = [string]$remoteResult.Configuration.Content
                $logText = [string]$remoteResult.Log.Content
                $timeZoneId = [string]$remoteResult.TimeZoneId
                $timeZoneSource = 'Host'
                $sourceConfigurationStatus = [string]$remoteResult.Configuration.Status
                $sourceConfigurationError = [string]$remoteResult.Configuration.ErrorCode
                $sourceLogStatus = [string]$remoteResult.Log.Status
                $sourceLogError = [string]$remoteResult.Log.ErrorCode
                Complete-SsasHealthExecutionOperation -Operation $readStep -Status Succeeded
            }
            catch {
                Write-SsasHealthExecutionFailure -Operation $readStep -ErrorRecord $_
                $sourceConfigurationStatus = 'Failed'
                $sourceConfigurationError = 'RemoteReadFailed'
                $sourceLogStatus = 'Failed'
                $sourceLogError = 'RemoteReadFailed'
                $reasonCode = 'RemoteReadFailed'
            }
            $directDirectories = @(
                [pscustomobject]@{ Role = 'Data'; Alias = 'dir-0001' }
                [pscustomobject]@{ Role = 'Configuration'; Alias = 'dir-0002' }
                [pscustomobject]@{ Role = 'Log'; Alias = 'dir-0003' }
            )
        }
    }
    else {
        $iniFullPath = Test-SsasHealthConfigSourcePath -Path $IniPath -MaximumBytes 4194304
        $logFullPath = Test-SsasHealthConfigSourcePath -Path $LogPath -MaximumBytes 16777216
        if ([string]::Equals($iniFullPath, $logFullPath, [System.StringComparison]::OrdinalIgnoreCase)) {
            throw [System.ArgumentException]::new('IniPath and LogPath must identify different files.')
        }
        $rootPrefix = $outputRootFull.TrimEnd([System.IO.Path]::DirectorySeparatorChar, [System.IO.Path]::AltDirectorySeparatorChar) +
            [System.IO.Path]::DirectorySeparatorChar
        if ($iniFullPath.StartsWith($rootPrefix, [System.StringComparison]::OrdinalIgnoreCase) -or
            $logFullPath.StartsWith($rootPrefix, [System.StringComparison]::OrdinalIgnoreCase) -or
            [string]::Equals($iniFullPath, $outputRootFull, [System.StringComparison]::OrdinalIgnoreCase) -or
            [string]::Equals($logFullPath, $outputRootFull, [System.StringComparison]::OrdinalIgnoreCase)) {
            throw [System.IO.InvalidDataException]::new('Raw SSAS configuration inputs must be outside OutputRoot.')
        }
        $configurationText = Read-SsasHealthConfigSourceText -Path $iniFullPath -MaximumBytes 4194304
        $logText = Read-SsasHealthConfigSourceText -Path $logFullPath -MaximumBytes 16777216
        if (-not [string]::IsNullOrWhiteSpace($TimeZoneId)) {
            $timeZoneSource = 'Supplied'
        }
        $directDirectories = @(
            [pscustomobject]@{ Role = 'Data'; Alias = 'dir-0001' }
            [pscustomobject]@{ Role = 'Configuration'; Alias = 'dir-0002' }
            [pscustomobject]@{ Role = 'Log'; Alias = 'dir-0003' }
        )
    }

    $parseStep = Enter-SsasHealthExecutionOperation -TrackingScope $operation `
        -OperationCode 'Collect.SsasConfig.Parse' -Name 'Parse allowlisted configuration settings and log summary'
    $parsed = ConvertFrom-SsasHealthSSASConfiguration -ConfigurationXml ([string]$configurationText) -LogText $logText `
        -TimeZoneId $TimeZoneId -TimeZoneSource $timeZoneSource
    if ($sourceConfigurationStatus -ne 'Succeeded') {
        $parsed.ConfigurationStatus = $sourceConfigurationStatus
        $parsed.ConfigurationErrorCode = $sourceConfigurationError
        $parsed.Settings = @()
        $parsed.IgnoredSettingCount = 0
    }
    if ($sourceLogStatus -ne 'Succeeded') {
        $parsed.LogStatus = $sourceLogStatus
        $parsed.LogErrorCode = $sourceLogError
        $parsed.LogSummary = [pscustomobject]@{
            LineCount = 0
            ErrorCount = 0
            WarningCount = 0
            TimestampedLineCount = 0
            FirstTimestampUtc = $null
            LastTimestampUtc = $null
            TimestampNormalization = 'Unknown'
        }
    }
    $statuses = @($parsed.ConfigurationStatus, $parsed.LogStatus)
    $status = if (@($statuses | Where-Object { $_ -eq 'Failed' }).Count -eq 2) {
        'Failed'
    }
    elseif (@($statuses | Where-Object { $_ -eq 'Failed' }).Count -gt 0) {
        'Partial'
    }
    elseif (@($statuses | Where-Object { $_ -eq 'Succeeded' }).Count -eq 0) {
        'NotApplicable'
    }
    elseif (@($statuses | Where-Object { $_ -ne 'Succeeded' }).Count -gt 0) {
        'Partial'
    }
    else {
        'Succeeded'
    }
    if (-not $reasonCode -and $status -eq 'NotApplicable') {
        $reasonCode = 'PropertiesUnavailable'
    }
    Complete-SsasHealthExecutionOperation -Operation $parseStep -Status $status

    $document = [ordered]@{
        CollectorName = 'Get-SsasHealthSSASConfigEvidence'
        CollectorVersion = '0.1.0'
        SchemaVersion = '1.0.0'
        RunId = $RunId
        ServerId = $ServerId
        InstanceId = $InstanceId
        CollectionMode = if ($PSCmdlet.ParameterSetName -eq 'Direct') { 'Direct' } else { 'OfflineExport' }
        Status = $status
        StatusReasonCode = $reasonCode
        CollectedAtUtc = [DateTime]::UtcNow.ToString('o')
        Directories = @($directDirectories)
        Configuration = [ordered]@{
            Status = $parsed.ConfigurationStatus
            ErrorCode = $parsed.ConfigurationErrorCode
            Settings = @($parsed.Settings)
            IgnoredSettingCount = [int]$parsed.IgnoredSettingCount
        }
        Log = [ordered]@{
            Status = $parsed.LogStatus
            ErrorCode = $parsed.LogErrorCode
            Summary = $parsed.LogSummary
        }
    }
    $schemaPath = Join-Path $PSScriptRoot '../../../schemas/raw/ssas-config-evidence.schema.json'
    if (-not (Test-Json -Json ($document | ConvertTo-Json -Depth 20 -Compress) -SchemaFile $schemaPath -ErrorAction Stop)) {
        throw [System.IO.InvalidDataException]::new('SSAS configuration evidence does not match its schema.')
    }
    $null = New-Item -ItemType Directory -Path $evidenceDirectory -Force -ErrorAction Stop
    try {
        Write-SsasHealthJson -InputObject $document -Path $evidencePath
        $null = Assert-SsasHealthPrivacyEvidence -Path $evidencePath `
            -RelativePath "runs/$RunId/$ServerId/ssas/config/config-summary.json"
    }
    catch {
        if (Test-Path -LiteralPath $evidencePath -PathType Leaf) {
            Remove-Item -LiteralPath $evidencePath -Force -ErrorAction Stop
        }
        throw
    }
    Complete-SsasHealthExecutionOperation -Operation $operation -Status $status

    [pscustomobject]@{
        Status = $status
        RunId = $RunId
        ServerId = $ServerId
        InstanceId = $InstanceId
        EvidencePath = $evidencePath
        ConfigurationStatus = $parsed.ConfigurationStatus
        LogStatus = $parsed.LogStatus
    }
}
