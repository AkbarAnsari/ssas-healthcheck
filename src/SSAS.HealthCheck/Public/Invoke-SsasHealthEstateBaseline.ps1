function Invoke-SsasHealthEstateBaseline {
    <#
    .SYNOPSIS
    Collects a read-only direct baseline sequentially for an estate inventory.

    .DESCRIPTION
    Creates one Direct evidence package, records a checkpoint after each server,
    continues after collector failures, and assesses the combined package once.
    Resume skips only successful servers whose recorded artifacts still verify.

    .OUTPUTS
    PSCustomObject with server summaries and the combined offline assessment.

    .NOTES
    Operator targets stay in the separate source CSV; package inventory uses
    aliases. Retry may reset verified partial server output; it is not rollback.
    Temporary XEvents is a separately approved mutating exception to baseline.

    .PARAMETER InventoryPath
    CSV inventory containing ServerId, InstanceId, Platform, HostName, and SSASInstance.

    .PARAMETER RunId
    Safe identifier shared by all servers in this run.

    .PARAMETER PackageRoot
    New or empty output directory, or the existing package directory when resuming.

    .PARAMETER RulesPath
    Path to the reviewed declarative rule catalog.

    .PARAMETER Resume
    Resumes a prior estate run after validating its state and inputs.

    .PARAMETER SqlAgentHistoryStartDate
    Optional inclusive SQL Server-local history start date in yyyy-MM-dd format.

    .PARAMETER SqlAgentHistoryEndDate
    Optional inclusive SQL Server-local history end date; supply with the start date.

    .PARAMETER SqlAgentHistoryMaximumRows
    Maximum SQL Agent history rows persisted per targeted server, from 1 through 10000.

    .PARAMETER ApproveXEventCapture
    Explicitly opts into temporary metadata-only captures for each SSAS and SQL Server target.

    .PARAMETER XEventDurationSeconds
    Requested XEvents capture duration from 1 through 300 seconds.

    .PARAMETER ApproveAzureEvidence
    Explicitly opts into read-only Azure VM and Monitor requests for AzureVM inventory rows.

    .PARAMETER AzureAccessToken
    In-memory SecureString management-plane token; it is never serialized.

    .PARAMETER AzureMetricsStartUtc
    Start of the Azure Monitor metrics window, limited to 24 hours.

    .PARAMETER AzureMetricsEndUtc
    End of the Azure Monitor metrics window; defaults to current UTC time.

    .PARAMETER CancellationToken
    Optional token observed between estate servers and Azure requests.

    .PARAMETER OperationalOutputRoot
    Optional access-controlled directory outside PackageRoot that receives execution.json and
    execution-events.jsonl. These files name real servers, so they are never part of the package.
    Resuming with the same RunId appends a new attempt and keeps earlier attempts.

    .PARAMETER TrackingScope
    Execution scope supplied by a parent workflow; omit when invoking the command directly.

    .EXAMPLE
    Invoke-SsasHealthEstateBaseline -InventoryPath .\estate.csv -RunId assessment-001 -PackageRoot .\out\assessment-001 -RulesPath .\config\rules\baseline.json -WhatIf
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Medium')]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string] $InventoryPath,
        [Parameter(Mandatory)]
        [ValidatePattern('^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$')]
        [string] $RunId,
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string] $PackageRoot,
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string] $RulesPath,
        [switch] $Resume,
        [System.Management.Automation.PSCredential] $SSASCredential,
        [System.Management.Automation.PSCredential] $WindowsCredential,
        [System.Management.Automation.PSCredential] $SqlAgentCredential,
        [ValidatePattern('^\d{4}-\d{2}-\d{2}$')]
        [string] $SqlAgentHistoryStartDate,
        [ValidatePattern('^\d{4}-\d{2}-\d{2}$')]
        [string] $SqlAgentHistoryEndDate,
        [ValidateRange(1, 10000)]
        [int] $SqlAgentHistoryMaximumRows = 5000,
        [switch] $ApproveXEventCapture,
        [ValidateRange(1, 300)]
        [int] $XEventDurationSeconds = 30,
        [System.Management.Automation.PSCredential] $XEventSqlServerCredential,
        [switch] $ApproveAzureEvidence,
        [System.Security.SecureString] $AzureAccessToken,
        [DateTimeOffset] $AzureMetricsStartUtc = [DateTimeOffset]::UtcNow.AddHours(-1),
        [DateTimeOffset] $AzureMetricsEndUtc = [DateTimeOffset]::UtcNow,
        [System.Threading.CancellationToken] $CancellationToken = [System.Threading.CancellationToken]::None,
        [string] $OperationalOutputRoot,
        [object] $TrackingScope
    )

    $tracked = Invoke-SsasHealthTrackedCommand -Command $MyInvocation.MyCommand -BoundParameters $PSBoundParameters -Specification @{
        OperationCode = 'Workflow.Estate'
        Name = 'Estate assessment workflow'
        NodeType = 'Workflow'
        WorkflowType = 'Estate'
        IgnoreResultStatus = $true
        RunIdParameter = 'RunId'
        ResumeParameter = 'Resume'
        EvidenceRootParameter = 'PackageRoot'
    }
    if ($tracked.Handled) { return $tracked.Output }
    $operation = Get-SsasHealthExecutionSelf -Scope $TrackingScope -Command $MyInvocation.MyCommand

    $inventoryFullPath = Get-SsasHealthFullPath -Path $InventoryPath
    $rulesFullPath = Get-SsasHealthFullPath -Path $RulesPath
    foreach ($inputPath in @($inventoryFullPath, $rulesFullPath)) {
        if (-not (Test-Path -LiteralPath $inputPath -PathType Leaf)) {
            throw [System.IO.FileNotFoundException]::new("Required estate input file is missing: $inputPath")
        }
        if ((Get-Item -LiteralPath $inputPath -ErrorAction Stop).Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
            throw [System.IO.InvalidDataException]::new("Estate input cannot be a symbolic link or reparse point: $inputPath")
        }
    }

    $inventory = Read-SsasHealthInventory -Path $inventoryFullPath
    $assessmentContextHash = Get-SsasHealthAssessmentContextSha256 -Inventory $inventory
    $inventoryColumns = @($inventory[0].PSObject.Properties.Name)
    foreach ($requiredColumn in @('HostName', 'SSASInstance')) {
        if ($requiredColumn -notin $inventoryColumns) {
            throw [System.IO.InvalidDataException]::new("Estate inventory is missing required target column '$requiredColumn'.")
        }
    }
    foreach ($server in $inventory) {
        if ([string]::IsNullOrWhiteSpace([string]$server.HostName) -or
            [string]::IsNullOrWhiteSpace([string]$server.SSASInstance) -or
            [string]$server.HostName -match '[\r\n]' -or
            [string]$server.SSASInstance -match '[\r\n]' -or
            ([string]$server.SqlAgentServer -match '[\r\n]')) {
            throw [System.IO.InvalidDataException]::new("Estate inventory contains an invalid target for server '$($server.ServerId)'.")
        }
    }
    if ($null -ne $SqlAgentCredential -and
        @($inventory | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_.SqlAgentServer) }).Count -eq 0) {
        throw [System.ArgumentException]::new('SqlAgentCredential requires at least one explicit SqlAgentServer inventory value.')
    }
    $historySettingsProvided = $PSBoundParameters.ContainsKey('SqlAgentHistoryStartDate') -or
        $PSBoundParameters.ContainsKey('SqlAgentHistoryEndDate') -or
        $PSBoundParameters.ContainsKey('SqlAgentHistoryMaximumRows')
    $hasSqlAgentTarget = @($inventory | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_.SqlAgentServer) }).Count -gt 0
    if ($historySettingsProvided -and -not $hasSqlAgentTarget) {
        throw [System.ArgumentException]::new('SQL Agent history options require at least one explicit SqlAgentServer inventory value.')
    }
    $null = Resolve-SsasHealthSqlAgentHistoryWindow -StartDate $SqlAgentHistoryStartDate -EndDate $SqlAgentHistoryEndDate `
        -MaximumRows $SqlAgentHistoryMaximumRows
    if ($ApproveXEventCapture -and
        @($inventory | Where-Object { [string]::IsNullOrWhiteSpace([string]$_.SqlAgentServer) }).Count -gt 0) {
        throw [System.ArgumentException]::new('XEvents capture requires a non-empty SqlAgentServer target for every estate inventory row.')
    }
    if ($null -ne $XEventSqlServerCredential -and -not $ApproveXEventCapture) {
        throw [System.ArgumentException]::new('XEventSqlServerCredential requires explicit -ApproveXEventCapture.')
    }
    if (-not $ApproveAzureEvidence -and $PSBoundParameters.ContainsKey('AzureAccessToken')) {
        throw [System.ArgumentException]::new('AzureAccessToken requires explicit -ApproveAzureEvidence.')
    }
    if ($ApproveAzureEvidence) {
        $azureInventory = @($inventory | Where-Object { [string]$_.Platform -ieq 'AzureVM' })
        if ($azureInventory.Count -eq 0) {
            throw [System.ArgumentException]::new('-ApproveAzureEvidence requires at least one AzureVM inventory row.')
        }
        if ($null -eq $AzureAccessToken -or $AzureAccessToken.Length -eq 0 -or $AzureAccessToken.Length -gt 8192) {
            throw [System.ArgumentException]::new('Approved Azure collection requires an in-memory SecureString AzureAccessToken of 1 through 8192 characters.')
        }
        $inventoryColumns = @($inventory[0].PSObject.Properties.Name)
        if ('AzureResourceId' -notin $inventoryColumns) {
            throw [System.IO.InvalidDataException]::new('Azure estate inventory must include an AzureResourceId column.')
        }
        foreach ($azureServer in $azureInventory) {
            $resourceId = [string]$azureServer.AzureResourceId
            if ([string]::IsNullOrWhiteSpace($resourceId) -or
                -not (Test-SsasHealthAzureVmResourceId -ResourceId $resourceId)) {
                throw [System.IO.InvalidDataException]::new("Azure estate row '$($azureServer.ServerId)' must contain a valid Azure VM resource ID.")
            }
        }
        if (-not (Test-SsasHealthAzureMetricsWindow -StartUtc $AzureMetricsStartUtc -EndUtc $AzureMetricsEndUtc)) {
            throw [System.ArgumentException]::new('Azure metrics window must be ordered, no longer than 24 hours, and not more than five minutes in the future.')
        }
    }

    $root = Get-SsasHealthFullPath -Path $PackageRoot
    $rootExists = Test-Path -LiteralPath $root
    if ($rootExists) {
        $rootItem = Get-Item -LiteralPath $root -ErrorAction Stop
        if ($rootItem -isnot [System.IO.DirectoryInfo]) {
            throw [System.IO.InvalidDataException]::new('PackageRoot exists but is not a directory.')
        }
        if ($rootItem.Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
            throw [System.IO.InvalidDataException]::new('PackageRoot cannot be a symbolic link or reparse point.')
        }
    }

    $logsPath = Join-Path $root 'logs'
    if (Test-Path -LiteralPath $logsPath) {
        $logsItem = Get-Item -LiteralPath $logsPath -ErrorAction Stop
        if ($logsItem -isnot [System.IO.DirectoryInfo] -or $logsItem.Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
            throw [System.IO.InvalidDataException]::new('Estate logs path cannot be a non-directory, symbolic link, or reparse point.')
        }
    }
    $statePath = Join-Path $logsPath 'estate-state.json'
    $packageInventoryPath = Join-Path $root 'inventory.csv'
    $inventoryHash = Get-SsasHealthSha256 -Path $inventoryFullPath
    $rulesHash = Get-SsasHealthSha256 -Path $rulesFullPath
    $instanceIdByServer = @{}
    $state = $null
    if ($Resume) {
        if (-not $rootExists -or -not (Test-Path -LiteralPath $statePath -PathType Leaf)) {
            throw [System.IO.FileNotFoundException]::new('Resume requires an existing estate-state.json checkpoint.')
        }
        if ((Get-Item -LiteralPath $statePath -ErrorAction Stop).Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
            throw [System.IO.InvalidDataException]::new('Estate resume state cannot be a symbolic link or reparse point.')
        }
        $stateSchemaPath = Join-Path $PSScriptRoot '../../../schemas/raw/estate-run-state.schema.json'
        if (-not (Test-Json -LiteralPath $statePath -SchemaFile $stateSchemaPath -ErrorAction Stop)) {
            throw [System.IO.InvalidDataException]::new('Estate resume state does not match its schema.')
        }
        $state = Read-SsasHealthJson -Path $statePath
        $hasStateContextHash = $state.Contains('AssessmentContextSha256')
        if ($hasStateContextHash -and
            [string]$state.AssessmentContextSha256 -cne [string]$assessmentContextHash) {
            throw [System.IO.InvalidDataException]::new('Resume assessment context differs from the checkpointed run.')
        }
        $packageInventory = Read-SsasHealthInventory -Path $packageInventoryPath
        $packageInventoryColumns = @($packageInventory[0].PSObject.Properties.Name)
        if (@($packageInventoryColumns | Where-Object { $_ -notin @('ServerId', 'InstanceId', 'Platform') }).Count -gt 0) {
            throw [System.IO.InvalidDataException]::new('Resume package inventory contains fields outside the privacy allowlist.')
        }
        foreach ($packageServer in $packageInventory) {
            if ([string]$packageServer.InstanceId -notmatch '^instance-[0-9]{4,6}$') {
                throw [System.IO.InvalidDataException]::new('Resume package inventory contains an invalid opaque instance alias.')
            }
            $instanceIdByServer[[string]$packageServer.ServerId] = [string]$packageServer.InstanceId
        }
        if ([string]$state.RunId -cne $RunId -or
            [string]$state.InventorySha256 -cne $inventoryHash -or
            [string]$state.RulesSha256 -cne $rulesHash -or
            [string]$state.PackageInventorySha256 -cne (Get-SsasHealthSha256 -Path $packageInventoryPath)) {
            throw [System.IO.InvalidDataException]::new('Resume RunId, inventory, or rules differ from the checkpointed run.')
        }
        $stateServerIds = @($state.Servers | ForEach-Object { [string]$_.ServerId } | Sort-Object)
        $inputServerIds = @($inventory | ForEach-Object { [string]$_.ServerId } | Sort-Object)
        if (Compare-Object -ReferenceObject $stateServerIds -DifferenceObject $inputServerIds) {
            throw [System.IO.InvalidDataException]::new('Resume inventory server set differs from the checkpoint.')
        }
        foreach ($requiredPackageFile in @((Join-Path $root 'package.json'), (Join-Path $root 'inventory.csv'))) {
            if (-not (Test-Path -LiteralPath $requiredPackageFile -PathType Leaf) -or
                (Get-Item -LiteralPath $requiredPackageFile -ErrorAction Stop).Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
                throw [System.IO.InvalidDataException]::new("Resume package file is missing or unsafe: $requiredPackageFile")
            }
        }
        $packagePath = Join-Path $root 'package.json'
        $manifestPath = Join-Path $root 'manifest.json'
        $package = Read-SsasHealthJson -Path $packagePath
        $hasPackageContextHash = $package.Contains('AssessmentContextSha256')
        if ($hasPackageContextHash -ne $hasStateContextHash -or
            ($hasPackageContextHash -and
                [string]$package.AssessmentContextSha256 -cne [string]$assessmentContextHash)) {
            throw [System.IO.InvalidDataException]::new('Resume assessment context differs from package metadata.')
        }
        $packageSchema = Join-Path $PSScriptRoot '../../../schemas/raw/package.schema.json'
        $stagingPackageSchema = Join-Path $PSScriptRoot '../../../schemas/raw/estate-staging-package.schema.json'
        if ([string]$package.RunId -cne $RunId -or [string]$package.CollectionMode -cne 'Direct') {
            throw [System.IO.InvalidDataException]::new('Resume package metadata does not match the estate run.')
        }
        if (Test-Path -LiteralPath $manifestPath) {
            if ((Get-Item -LiteralPath $manifestPath -ErrorAction Stop).Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
                throw [System.IO.InvalidDataException]::new('Resume manifest cannot be a symbolic link or reparse point.')
            }
            $manifestSchema = Join-Path $PSScriptRoot '../../../schemas/manifest/evidence-manifest.schema.json'
            $manifest = Read-SsasHealthJson -Path $manifestPath
            if (-not (Test-Json -LiteralPath $manifestPath -SchemaFile $manifestSchema -ErrorAction Stop) -or
                [string]$manifest.RunId -cne $RunId) {
                throw [System.IO.InvalidDataException]::new('Resume manifest does not match the estate run.')
            }
            if ($package.ContainsKey('ManifestSha256')) {
                if (-not (Test-Json -LiteralPath $packagePath -SchemaFile $packageSchema -ErrorAction Stop) -or
                    (Get-SsasHealthSha256 -Path $manifestPath) -cne [string]$package.ManifestSha256) {
                    throw [System.IO.InvalidDataException]::new('Resume package manifest commitment is invalid.')
                }
            }
            elseif (-not (Test-Json -LiteralPath $packagePath -SchemaFile $stagingPackageSchema -ErrorAction Stop)) {
                throw [System.IO.InvalidDataException]::new('Resume package staging metadata does not match its schema.')
            }
        }
        elseif (-not (Test-Json -LiteralPath $packagePath -SchemaFile $stagingPackageSchema -ErrorAction Stop)) {
            throw [System.IO.InvalidDataException]::new('Resume package staging metadata does not match its schema.')
        }
    }
    elseif ($rootExists -and @(Get-ChildItem -LiteralPath $root -Force -ErrorAction Stop).Count -gt 0) {
        throw [System.IO.InvalidDataException]::new('PackageRoot must be new or empty; use -Resume for a checkpointed estate run.')
    }

    if (-not $PSCmdlet.ShouldProcess("$RunId ($($inventory.Count) servers)", 'Collect or resume a read-only estate baseline')) {
        return [pscustomobject]@{
            Status = 'NotStarted'
            RunId = $RunId
            PackageRoot = $root
            ServerCount = $inventory.Count
            Servers = @()
        }
    }

    $CancellationToken.ThrowIfCancellationRequested()
    if (-not $rootExists) {
        $null = New-Item -ItemType Directory -Path $root -Force -ErrorAction Stop
    }
    if (-not (Test-Path -LiteralPath $logsPath -PathType Container)) {
        $null = New-Item -ItemType Directory -Path $logsPath -ErrorAction Stop
    }
    $lockPath = Join-Path $logsPath 'estate-run.lock'
    if ((Test-Path -LiteralPath $lockPath) -and
        ((Get-Item -LiteralPath $lockPath -ErrorAction Stop).Attributes -band [System.IO.FileAttributes]::ReparsePoint)) {
        throw [System.IO.InvalidDataException]::new('Estate run lock cannot be a symbolic link or reparse point.')
    }

    $lockStream = $null
    try {
        try {
            $lockStream = [System.IO.File]::Open(
                $lockPath,
                [System.IO.FileMode]::OpenOrCreate,
                [System.IO.FileAccess]::ReadWrite,
                [System.IO.FileShare]::None
            )
        }
        catch [System.IO.IOException] {
            throw [System.IO.IOException]::new('Another estate process holds the run lock.', $_.Exception)
        }

        if (-not $Resume) {
            # Keep the package inventory stable across resume while replacing source instance identities with aliases.
            $packageInventory = for ($index = 0; $index -lt $inventory.Count; $index++) {
                $server = $inventory[$index]
                $instanceAlias = 'instance-{0:d4}' -f ($index + 1)
                $instanceIdByServer[[string]$server.ServerId] = $instanceAlias
                [pscustomobject]@{
                    ServerId = [string]$server.ServerId
                    InstanceId = $instanceAlias
                    Platform = [string]$server.Platform
                }
            }
            $packageInventory | Export-Csv -LiteralPath $packageInventoryPath -Encoding utf8 -ErrorAction Stop
            $packageInventoryHash = Get-SsasHealthSha256 -Path $packageInventoryPath
            Write-SsasHealthJson -InputObject ([ordered]@{
                    PackageSchemaVersion = '1.0.0'
                    PackageVersion = '0.1.0'
                    RunId = $RunId
                    CollectionMode = 'Direct'
                    CreatedAtUtc = [DateTime]::UtcNow.ToString('o')
                    AssessmentContextSha256 = $assessmentContextHash
                }) -Path (Join-Path $root 'package.json')
            $stateServers = foreach ($server in $inventory) {
                [ordered]@{
                    ServerId = [string]$server.ServerId
                    Status = 'Pending'
                    StartedAtUtc = $null
                    EndedAtUtc = $null
                    ErrorCode = $null
                    Collectors = @()
                    Artifacts = @()
                }
            }
            $state = [ordered]@{
                SchemaVersion = '1.1.0'
                RunId = $RunId
                InventorySha256 = $inventoryHash
                PackageInventorySha256 = $packageInventoryHash
                RulesSha256 = $rulesHash
                AssessmentContextSha256 = $assessmentContextHash
                Status = 'Running'
                CreatedAtUtc = [DateTime]::UtcNow.ToString('o')
                UpdatedAtUtc = [DateTime]::UtcNow.ToString('o')
                Servers = @($stateServers)
            }
            Write-SsasHealthEstateResumeState -State $state -PackageRoot $root
        }

        $serverSummaries = [System.Collections.Generic.List[object]]::new()
        # Register every server as Pending so unfinished work stays visible; unrun nodes are closed with the workflow.
        $serverNodes = @{}
        if ($operation) {
            foreach ($server in $inventory) {
                $serverNodes[[string]$server.ServerId] = Enter-SsasHealthExecutionOperation -TrackingScope $operation -NodeType ServerScope `
                    -OperationCode 'Server.Scope' -Name 'Server scope' -ServerId ([string]$server.ServerId) `
                    -InstanceId ([string]$instanceIdByServer[[string]$server.ServerId]) `
                    -Target (ConvertTo-SsasHealthExecutionTarget -HostName ([string]$server.HostName) -SsasInstance ([string]$server.SSASInstance) -SqlInstance ([string]$server.SqlAgentServer)) `
                    -Association (Get-SsasHealthExecutionAssociation -Operation $operation -ServerId ([string]$server.ServerId)) -Pending
            }
        }
        foreach ($server in $inventory) {
            $CancellationToken.ThrowIfCancellationRequested()
            $serverNode = $serverNodes[[string]$server.ServerId]
            Enter-SsasHealthExecutionPendingOperation -Operation $serverNode
            $entry = $state.Servers | Where-Object ServerId -eq $server.ServerId | Select-Object -First 1
            if (-not $entry) {
                throw [System.IO.InvalidDataException]::new("Resume checkpoint is missing server '$($server.ServerId)'.")
            }
            $serverPath = Join-Path $root "runs/$RunId/$($server.ServerId)"
            if ([string]$entry.Status -eq 'Succeeded') {
                $verifyAction = Enter-SsasHealthExecutionOperation -TrackingScope $serverNode -OperationCode 'Verify.Artifacts' -Name 'Verify collected artifacts'
                Assert-SsasHealthEstateServerArtifactSnapshot `
                    -PackageRoot $root -RunId $RunId -ServerId ([string]$server.ServerId) `
                    -ExpectedArtifacts @($entry.Artifacts)
                Complete-SsasHealthExecutionOperation -Operation $verifyAction -Status Succeeded
                Complete-SsasHealthExecutionOperation -Operation $serverNode -Status Skipped -StatusReasonCode ResumedVerifiedSuccess
                $serverSummaries.Add([pscustomobject]@{
                        ServerId = [string]$server.ServerId
                        Status = 'Succeeded'
                        Skipped = $true
                        Collectors = @($entry.Collectors)
                    })
                continue
            }

            if ([string]$entry.Status -in @('Partial', 'Failed', 'Resetting')) {
                if ([string]$entry.Status -ne 'Resetting') {
                    Assert-SsasHealthEstateServerArtifactSnapshot `
                        -PackageRoot $root -RunId $RunId -ServerId ([string]$server.ServerId) `
                        -ExpectedArtifacts @($entry.Artifacts)
                    if (Test-Path -LiteralPath (Join-Path $root 'manifest.json')) {
                        foreach ($snapshotEntry in $state.Servers) {
                            $snapshotServerPath = Join-Path $root "runs/$RunId/$($snapshotEntry.ServerId)"
                            if ([string]$snapshotEntry.Status -eq 'Resetting' -and
                                -not (Test-Path -LiteralPath $snapshotServerPath -PathType Container)) {
                                continue
                            }
                            Assert-SsasHealthEstateServerArtifactSnapshot `
                                -PackageRoot $root -RunId $RunId -ServerId ([string]$snapshotEntry.ServerId) `
                                -ExpectedArtifacts @($snapshotEntry.Artifacts)
                        }
                    }
                    if (-not (Remove-SsasHealthEstateManifestSeal -PackageRoot $root -Confirm:$false)) {
                        throw [System.InvalidOperationException]::new('Estate manifest seal could not be removed for resume.')
                    }
                    $entry.Status = 'Resetting'
                    Write-SsasHealthEstateResumeState -State $state -PackageRoot $root
                }
                elseif (Test-Path -LiteralPath $serverPath -PathType Container) {
                    Assert-SsasHealthEstateServerArtifactSnapshot `
                        -PackageRoot $root -RunId $RunId -ServerId ([string]$server.ServerId) `
                        -ExpectedArtifacts @($entry.Artifacts)
                }
                if (Test-Path -LiteralPath $serverPath -PathType Container) {
                    Remove-Item -LiteralPath $serverPath -Recurse -Force -ErrorAction Stop
                }
                $entry.Status = 'Pending'
                $entry.StartedAtUtc = $null
                $entry.EndedAtUtc = $null
                $entry.ErrorCode = $null
                $entry.Collectors = @()
                $entry.Artifacts = @()
                Write-SsasHealthEstateResumeState -State $state -PackageRoot $root
            }
            elseif ([string]$entry.Status -eq 'InProgress') {
                Assert-SsasHealthEstateServerArtifactSnapshot `
                    -PackageRoot $root -RunId $RunId -ServerId ([string]$server.ServerId) `
                    -ExpectedArtifacts @($entry.Artifacts)
            }
            else {
                Assert-SsasHealthEstateServerArtifactSnapshot `
                    -PackageRoot $root -RunId $RunId -ServerId ([string]$server.ServerId) `
                    -ExpectedArtifacts @($entry.Artifacts)
            }

            $entry.Status = 'InProgress'
            $entry.StartedAtUtc = [DateTime]::UtcNow.ToString('o')
            $entry.EndedAtUtc = $null
            $entry.ErrorCode = $null
            $entry.Collectors = @()
            $entry.Artifacts = @()
            $state.Status = 'Running'
            Write-SsasHealthEstateResumeState -State $state -PackageRoot $root

            $collection = $null
            $collectionError = $null
            try {
                $collectorParameters = @{
                    Server = [string]$server.SSASInstance
                    ComputerName = [string]$server.HostName
                    ServerId = [string]$server.ServerId
                    InstanceId = [string]$instanceIdByServer[[string]$server.ServerId]
                    Platform = [string]$server.Platform
                    RunId = $RunId
                    OutputRoot = $root
                }
                $collectorParameters.CancellationToken = $CancellationToken
                if ($null -ne $SSASCredential) {
                    $collectorParameters.SSASCredential = $SSASCredential
                }
                if ($null -ne $WindowsCredential) {
                    $collectorParameters.WindowsCredential = $WindowsCredential
                }
                if ($ApproveXEventCapture) {
                    $collectorParameters.ApproveXEventCapture = $true
                    $collectorParameters.XEventDurationSeconds = $XEventDurationSeconds
                    $collectorParameters.XEventSqlServerInstance = [string]$server.SqlAgentServer
                    if ($null -ne $XEventSqlServerCredential) {
                        $collectorParameters.XEventSqlServerCredential = $XEventSqlServerCredential
                    }
                    elseif ($null -ne $SqlAgentCredential) {
                        $collectorParameters.XEventSqlServerCredential = $SqlAgentCredential
                    }
                }
                if ($ApproveAzureEvidence -and [string]$server.Platform -ieq 'AzureVM') {
                    $collectorParameters.ApproveAzureEvidence = $true
                    $collectorParameters.AzureResourceId = [string]$server.AzureResourceId
                    $collectorParameters.AzureAccessToken = $AzureAccessToken
                    $collectorParameters.AzureMetricsStartUtc = $AzureMetricsStartUtc
                    $collectorParameters.AzureMetricsEndUtc = $AzureMetricsEndUtc
                }
                if (-not [string]::IsNullOrWhiteSpace([string]$server.SqlAgentServer)) {
                    $collectorParameters.SqlAgentServer = [string]$server.SqlAgentServer
                    $collectorParameters.SqlAgentHistoryMaximumRows = $SqlAgentHistoryMaximumRows
                    if (-not [string]::IsNullOrWhiteSpace([string]$server.SqlAgentTimeZoneId)) {
                        $collectorParameters.SqlAgentTimeZoneId = [string]$server.SqlAgentTimeZoneId
                    }
                    if (-not [string]::IsNullOrWhiteSpace($SqlAgentHistoryStartDate)) {
                        $collectorParameters.SqlAgentHistoryStartDate = $SqlAgentHistoryStartDate
                        $collectorParameters.SqlAgentHistoryEndDate = $SqlAgentHistoryEndDate
                    }
                    if ($null -ne $SqlAgentCredential) {
                        $collectorParameters.SqlAgentCredential = $SqlAgentCredential
                    }
                }
                if ($serverNode) {
                    $collectorParameters.TrackingScope = $serverNode
                }
                $collection = Invoke-SsasHealthDirectCollectorSet @collectorParameters
                $entry.Status = [string]$collection.Status
                $entry.StartedAtUtc = [string]$collection.StartedAtUtc
                $entry.EndedAtUtc = [string]$collection.EndedAtUtc
                $entry.Collectors = @($collection.Collectors)
            }
            catch [System.OperationCanceledException] {
                $entry.Status = 'Partial'
                $entry.EndedAtUtc = [DateTime]::UtcNow.ToString('o')
                $entry.ErrorCode = $_.Exception.GetType().FullName
                $entry.Collectors = @()
                $entry.Artifacts = @(Get-SsasHealthEstateServerArtifactSnapshot `
                        -PackageRoot $root -RunId $RunId -ServerId ([string]$server.ServerId))
                Write-SsasHealthEstateResumeState -State $state -PackageRoot $root
                throw
            }
            catch {
                $entry.Status = 'Failed'
                $entry.EndedAtUtc = [DateTime]::UtcNow.ToString('o')
                $entry.ErrorCode = $_.Exception.GetType().FullName
                # The server stays open for verification; its unfinished collection nodes fail with this error.
                $collectionError = $_
                if ($serverNode) {
                    Close-SsasHealthExecutionDescendant -Context $serverNode.Context -NodeId $serverNode.NodeId `
                        -Outcome (Get-SsasHealthExecutionFailure -ErrorRecord $collectionError)
                }
            }
            $verifyAction = Enter-SsasHealthExecutionOperation -TrackingScope $serverNode -OperationCode 'Verify.Artifacts' -Name 'Verify collected artifacts'
            $snapshotStep = Enter-SsasHealthExecutionOperation -TrackingScope $verifyAction -OperationCode 'Verify.ArtifactHashes' -Name 'Snapshot artifact hashes'
            $entry.Artifacts = @(Get-SsasHealthEstateServerArtifactSnapshot -PackageRoot $root -RunId $RunId -ServerId ([string]$server.ServerId))
            Write-SsasHealthExecutionProgress -Operation $snapshotStep -Completed @($entry.Artifacts).Count -Total @($entry.Artifacts).Count -Unit Artifacts -Force
            Complete-SsasHealthExecutionOperation -Operation $snapshotStep -Status Succeeded
            Complete-SsasHealthExecutionOperation -Operation $verifyAction -Status Succeeded
            if ([string]$entry.Status -eq 'Succeeded' -and @($entry.Artifacts).Count -eq 0) {
                throw [System.IO.InvalidDataException]::new("Successful server '$($server.ServerId)' produced no evidence artifacts.")
            }
            Write-SsasHealthEstateResumeState -State $state -PackageRoot $root
            if ($collectionError) {
                Write-SsasHealthExecutionFailure -Operation $serverNode -ErrorRecord $collectionError
            }
            else {
                Complete-SsasHealthExecutionOperation -Operation $serverNode
            }
            $serverSummaries.Add([pscustomobject]@{
                    ServerId = [string]$server.ServerId
                    Status = [string]$entry.Status
                    Skipped = $false
                    ErrorCode = $entry.ErrorCode
                    Collectors = @($entry.Collectors)
                })
        }

        $sealAction = Enter-SsasHealthExecutionOperation -TrackingScope $operation -NodeType Action `
            -OperationCode 'Package.Seal' -Name 'Seal and verify evidence package'
        $sealScope = if ($sealAction) { @{ TrackingScope = $sealAction } } else { @{} }
        $manifest = New-SsasHealthEvidenceManifest -PackageRoot $root -RunId $RunId -CollectionMode Direct -Confirm:$false @sealScope
        Complete-SsasHealthExecutionOperation -Operation $sealAction
        try {
            if ((Get-SsasHealthSha256 -Path $rulesFullPath) -cne $rulesHash) {
                throw [System.IO.InvalidDataException]::new('Rules file changed while the estate was being collected.')
            }
            $nested = @{}
            if ($operation) {
                $nested.TrackingScope = $operation
            }
            if (-not [string]::IsNullOrWhiteSpace($assessmentContextHash)) {
                $nested.AssessmentContextPath = $inventoryFullPath
            }
            $assessment = Invoke-SsasHealthBaseline -PackageRoot $root -RulesPath $rulesFullPath @nested
        }
        catch {
            $state.Status = 'Failed'
            Write-SsasHealthEstateResumeState -State $state -PackageRoot $root
            throw
        }
        $hasUnsuccessfulServer = @($state.Servers | Where-Object Status -ne 'Succeeded').Count -gt 0
        $overallStatus = if (-not $hasUnsuccessfulServer -and $assessment.Completeness -eq 'Complete') {
            'Succeeded'
        }
        else {
            'Partial'
        }
        $state.Status = $overallStatus
        Write-SsasHealthEstateResumeState -State $state -PackageRoot $root

        [pscustomobject]@{
            Status = $overallStatus
            RunId = $RunId
            PackageRoot = $root
            ServerCount = $inventory.Count
            SkippedServerCount = @($serverSummaries | Where-Object Skipped).Count
            ArtifactCount = $manifest.ArtifactCount
            Servers = @($serverSummaries.ToArray())
            Assessment = $assessment
            ResumeStatePath = $statePath
        }
    }
    finally {
        if ($null -ne $lockStream) {
            $lockStream.Dispose()
        }
    }
}
