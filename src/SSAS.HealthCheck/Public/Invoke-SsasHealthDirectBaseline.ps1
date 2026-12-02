function Invoke-SsasHealthDirectBaseline {
    <#
    .SYNOPSIS
    Collects the current read-only SSAS and Windows baseline for one server.

    .DESCRIPTION
    Runs read-only SSAS, Windows, and optional SQL Agent collectors sequentially,
    with Azure VM and Monitor evidence available only through explicit opt-in.
    It seals their outputs as a Direct evidence package and processes the package
    through the offline baseline pipeline. It does not resume a previous run.

    .OUTPUTS
    PSCustomObject with aggregate collection status and the offline assessment.

    .NOTES
    Only separately approved XEvents opts into temporary engine mutation.
    Invalid input/sealing fails closed; required collector failure is not Healthy.

    .PARAMETER Server
    Explicit SSAS server or named instance passed to Invoke-ASCmd.

    .PARAMETER ComputerName
    Explicit local or remote Windows CIM target.

    .PARAMETER ServerId
    Safe inventory identifier for the server.

    .PARAMETER InstanceId
    Stable SSAS instance identifier for the server.

    .PARAMETER Platform
    Inventory platform, either OnPremises or AzureVM.

    .PARAMETER RunId
    Safe identifier for this collection run.

    .PARAMETER PackageRoot
    New or empty output directory for the evidence package and reports.

    .PARAMETER RulesPath
    Path to the reviewed declarative rule catalog.

    .PARAMETER SSASCredential
    Optional in-memory credential for the SSAS connection.

    .PARAMETER WindowsCredential
    Optional in-memory credential for remote Windows CIM collection.

    .PARAMETER SqlAgentServer
    Optional explicit SQL Server Database Engine instance hosting SQL Agent.

    .PARAMETER SqlAgentCredential
    Optional in-memory credential for SQL Agent evidence collection.

    .PARAMETER ApproveDeepDivePerfMon
    Explicitly opts into the bounded five-minute maximum Deep Dive PerfMon capture.

    .PARAMETER DeepDiveDurationSeconds
    Requested Deep Dive capture duration from 2 through 300 seconds.

    .PARAMETER DeepDiveSampleIntervalSeconds
    Deep Dive sampling interval from 1 through 60 seconds; it must divide the duration.

    .PARAMETER DeepDiveMaximumOutputBytes
    Maximum serialized Deep Dive evidence size from 64 KiB through 8 MiB.

    .PARAMETER ApproveXEventCapture
    Explicitly opts into temporary metadata-only ring-buffer captures on SSAS and SQL Server.

    .PARAMETER XEventSqlServerInstance
    Explicit SQL Server Database Engine target required with -ApproveXEventCapture.

    .PARAMETER XEventSqlServerCredential
    Optional in-memory credential for the explicitly selected SQL Server XEvents target.

    .PARAMETER XEventDurationSeconds
    Requested XEvents capture duration from 1 through 300 seconds.

    .PARAMETER ApproveAzureEvidence
    Explicitly opts into read-only Azure VM and Monitor API calls for an AzureVM inventory row.

    .PARAMETER AzureResourceId
    Exact Azure Compute virtual machine resource ID recorded in the inventory.

    .PARAMETER AzureAccessToken
    In-memory SecureString bearer token scoped for the Azure management-plane API.

    .PARAMETER AzureMetricsStartUtc
    Start of the Azure Monitor metrics window, limited to 24 hours.

    .PARAMETER AzureMetricsEndUtc
    End of the Azure Monitor metrics window; defaults to current UTC time.

    .PARAMETER CancellationToken
    Optional token observed between synchronous counter reads and interval waits.

    .EXAMPLE
    Invoke-SsasHealthDirectBaseline -Server 'approved-host\TABULAR' -ComputerName 'approved-host' -ServerId 'HOST-01' -InstanceId 'HOST-01\TABULAR' -Platform OnPremises -RunId assessment-001 -PackageRoot .\out\assessment-001 -RulesPath .\config\rules\baseline.json -WhatIf

    .EXAMPLE
    Invoke-SsasHealthDirectBaseline -Server 'synthetic.example.invalid\TABULAR' -ComputerName 'synthetic.example.invalid' -ServerId 'AZ-01' -InstanceId instance-0001 -Platform AzureVM -RunId azure-001 -PackageRoot .\out\azure-001 -AzureResourceId $resourceId -AzureAccessToken $token -ApproveAzureEvidence -RulesPath .\config\rules\baseline.json -WhatIf
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Medium')]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string] $Server,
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
        [ValidateSet('OnPremises', 'AzureVM')]
        [string] $Platform,
        [Parameter(Mandatory)]
        [ValidatePattern('^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$')]
        [string] $RunId,
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string] $PackageRoot,
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string] $RulesPath,
        [System.Management.Automation.PSCredential] $SSASCredential,
        [System.Management.Automation.PSCredential] $WindowsCredential,
        [ValidateNotNullOrEmpty()]
        [string] $SqlAgentServer,
        [System.Management.Automation.PSCredential] $SqlAgentCredential,
        [switch] $ApproveDeepDivePerfMon,
        [ValidateRange(2, 300)]
        [int] $DeepDiveDurationSeconds = 30,
        [ValidateRange(1, 60)]
        [int] $DeepDiveSampleIntervalSeconds = 1,
        [ValidateRange(65536, 8388608)]
        [int] $DeepDiveMaximumOutputBytes = 1048576,
        [switch] $ApproveXEventCapture,
        [string] $XEventSqlServerInstance,
        [System.Management.Automation.PSCredential] $XEventSqlServerCredential,
        [ValidateRange(1, 300)]
        [int] $XEventDurationSeconds = 30,
        [switch] $ApproveAzureEvidence,
        [string] $AzureResourceId,
        [System.Security.SecureString] $AzureAccessToken,
        [DateTimeOffset] $AzureMetricsStartUtc = [DateTimeOffset]::UtcNow.AddHours(-1),
        [DateTimeOffset] $AzureMetricsEndUtc = [DateTimeOffset]::UtcNow,
        [System.Threading.CancellationToken] $CancellationToken = [System.Threading.CancellationToken]::None
    )

    if ($PSBoundParameters.ContainsKey('SqlAgentCredential') -and -not $PSBoundParameters.ContainsKey('SqlAgentServer')) {
        throw [System.ArgumentException]::new('SqlAgentCredential requires an explicit SqlAgentServer.')
    }
    if ($DeepDiveDurationSeconds % $DeepDiveSampleIntervalSeconds -ne 0) {
        throw [System.ArgumentException]::new('DeepDiveDurationSeconds must be evenly divisible by DeepDiveSampleIntervalSeconds.')
    }
    if ($ApproveXEventCapture -and
        ([string]::IsNullOrWhiteSpace($XEventSqlServerInstance) -or $XEventSqlServerInstance -match '[\r\n]')) {
        throw [System.ArgumentException]::new('XEvents capture requires a valid explicit XEventSqlServerInstance target.')
    }
    if (-not $ApproveXEventCapture -and
        ($PSBoundParameters.ContainsKey('XEventSqlServerInstance') -or $PSBoundParameters.ContainsKey('XEventSqlServerCredential'))) {
        throw [System.ArgumentException]::new('XEventSqlServerInstance and XEventSqlServerCredential require explicit -ApproveXEventCapture.')
    }
    if ($ApproveAzureEvidence -and
        ($Platform -ne 'AzureVM' -or [string]::IsNullOrWhiteSpace($AzureResourceId) -or $null -eq $AzureAccessToken)) {
        throw [System.ArgumentException]::new('Azure collection requires Platform AzureVM, AzureResourceId, and AzureAccessToken when -ApproveAzureEvidence is specified.')
    }
    if (-not $ApproveAzureEvidence -and $PSBoundParameters.ContainsKey('AzureAccessToken')) {
        throw [System.ArgumentException]::new('AzureAccessToken requires explicit -ApproveAzureEvidence.')
    }
    if ($Platform -ne 'AzureVM' -and -not [string]::IsNullOrWhiteSpace($AzureResourceId)) {
        throw [System.ArgumentException]::new('AzureResourceId is only valid when Platform is AzureVM.')
    }

    if (-not (Test-Path -LiteralPath $RulesPath -PathType Leaf)) {
        throw [System.IO.FileNotFoundException]::new("Reviewed rule catalog is missing: $RulesPath")
    }

    $root = Get-SsasHealthFullPath -Path $PackageRoot
    if (Test-Path -LiteralPath $root) {
        $rootItem = Get-Item -LiteralPath $root -ErrorAction Stop
        if ($rootItem -isnot [System.IO.DirectoryInfo]) {
            throw [System.IO.InvalidDataException]::new('PackageRoot exists but is not a directory.')
        }
        if ($rootItem.Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
            throw [System.IO.InvalidDataException]::new('PackageRoot cannot be a symbolic link or reparse point.')
        }
        if (@(Get-ChildItem -LiteralPath $root -Force -ErrorAction Stop).Count -gt 0) {
            throw [System.IO.InvalidDataException]::new('PackageRoot must be new or empty; direct collection does not resume or overwrite an existing run.')
        }
    }

    if (-not $PSCmdlet.ShouldProcess("$ServerId ($Server / $ComputerName)", 'Collect and process a read-only direct baseline')) {
        return [pscustomobject]@{
            Status = 'NotStarted'
            RunId = $RunId
            ServerId = $ServerId
            PackageRoot = $root
            Collectors = @()
        }
    }

    $null = New-Item -ItemType Directory -Path $root -Force -ErrorAction Stop
    $inventoryPath = Join-Path $root 'inventory.csv'
    $packageInstanceId = 'instance-0001'
    [pscustomobject]@{
        ServerId = $ServerId
        InstanceId = $packageInstanceId
        Platform = $Platform
    } | Export-Csv -LiteralPath $inventoryPath -Encoding utf8 -ErrorAction Stop
    Write-SsasHealthJson -InputObject ([ordered]@{
        PackageSchemaVersion = '1.0.0'
        PackageVersion = '0.1.0'
        RunId = $RunId
        CollectionMode = 'Direct'
        CreatedAtUtc = [DateTime]::UtcNow.ToString('o')
    }) -Path (Join-Path $root 'package.json')

    $collection = Invoke-SsasHealthDirectCollectorSet `
        -Server $Server `
        -ComputerName $ComputerName `
        -ServerId $ServerId `
        -InstanceId $packageInstanceId `
        -Platform $Platform `
        -RunId $RunId `
        -OutputRoot $root `
        -SSASCredential $SSASCredential `
        -WindowsCredential $WindowsCredential `
        -SqlAgentServer $SqlAgentServer `
        -SqlAgentCredential $SqlAgentCredential `
        -ApproveDeepDivePerfMon:$ApproveDeepDivePerfMon `
        -DeepDiveDurationSeconds $DeepDiveDurationSeconds `
        -DeepDiveSampleIntervalSeconds $DeepDiveSampleIntervalSeconds `
        -DeepDiveMaximumOutputBytes $DeepDiveMaximumOutputBytes `
        -ApproveXEventCapture:$ApproveXEventCapture `
        -XEventDurationSeconds $XEventDurationSeconds `
        -XEventSqlServerInstance $XEventSqlServerInstance `
        -XEventSqlServerCredential $XEventSqlServerCredential `
        -ApproveAzureEvidence:$ApproveAzureEvidence `
        -AzureResourceId $AzureResourceId `
        -AzureAccessToken $AzureAccessToken `
        -AzureMetricsStartUtc $AzureMetricsStartUtc `
        -AzureMetricsEndUtc $AzureMetricsEndUtc `
        -CancellationToken $CancellationToken
    $collectorResults = $collection.Collectors
    $collectorRunStatus = $collection.Status

    $manifest = New-SsasHealthEvidenceManifest -PackageRoot $root -RunId $RunId -CollectionMode Direct -Confirm:$false
    $assessment = Invoke-SsasHealthBaseline -PackageRoot $root -RulesPath $RulesPath
    $status = if ($assessment.Completeness -eq 'Complete' -and $collectorRunStatus -eq 'Succeeded') {
        'Succeeded'
    }
    else {
        'Partial'
    }

    [pscustomobject]@{
        Status = $status
        RunId = $RunId
        ServerId = $ServerId
        PackageRoot = $root
        ArtifactCount = $manifest.ArtifactCount
        Collectors = @($collectorResults)
        Assessment = $assessment
    }
}
