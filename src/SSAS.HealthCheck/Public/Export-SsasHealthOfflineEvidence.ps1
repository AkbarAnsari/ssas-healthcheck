function Export-SsasHealthOfflineEvidence {
    <#
    .SYNOPSIS
    Collects authorized read-only evidence on customer infrastructure and seals it.
    .DESCRIPTION
    Runs the same collector set used by direct collection, writes a sanitized
    inventory, hashes and seals the portable package, and verifies the result.
    Credentials and tokens remain in memory. The command does not assess evidence.
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Medium')]
    param(
        [Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string] $Server,
        [Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string] $ComputerName,
        [Parameter(Mandatory)] [ValidatePattern('^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$')] [string] $ServerId,
        [Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string] $InstanceId,
        [Parameter(Mandatory)] [ValidateSet('OnPremises', 'AzureVM', 'AzureAnalysisServices')] [string] $Platform,
        [Parameter(Mandatory)] [ValidatePattern('^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$')] [string] $RunId,
        [Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string] $PackageRoot,
        [PSCredential] $SSASCredential,
        [PSCredential] $WindowsCredential,
        [string] $SqlAgentServer,
        [PSCredential] $SqlAgentCredential,
        [string] $SqlAgentTimeZoneId,
        [ValidatePattern('^\\d{4}-\\d{2}-\\d{2}$')] [string] $SqlAgentHistoryStartDate,
        [ValidatePattern('^\\d{4}-\\d{2}-\\d{2}$')] [string] $SqlAgentHistoryEndDate,
        [ValidateRange(1, 10000)] [int] $SqlAgentHistoryMaximumRows = 5000,
        [switch] $ApproveAzureEvidence,
        [string] $AzureResourceId,
        [SecureString] $AzureAccessToken,
        [DateTimeOffset] $AzureMetricsStartUtc = [DateTimeOffset]::UtcNow.AddHours(-1),
        [DateTimeOffset] $AzureMetricsEndUtc = [DateTimeOffset]::UtcNow,
        [ValidateRange(1048576, 1073741824)] [long] $MaximumOutputBytes = 1073741824,
        [string] $OperationalOutputRoot,
        [object] $TrackingScope
    )

    if (-not $PSCmdlet.ShouldProcess($PackageRoot, "Collect and seal authorized offline evidence for $ServerId")) {
        return [pscustomobject]@{ Status = 'NotExported'; RunId = $RunId; PackageRoot = $PackageRoot }
    }
    $null = $OperationalOutputRoot
    if ($Platform -ceq 'AzureVM' -and $ApproveAzureEvidence -and
        ([string]::IsNullOrWhiteSpace($AzureResourceId) -or $null -eq $AzureAccessToken)) {
        throw [ArgumentException]::new('Approved Azure VM export requires AzureResourceId and an in-memory AzureAccessToken.')
    }
    $root = Get-SsasHealthFullPath -Path $PackageRoot
    if (Test-Path -LiteralPath $root) {
        $entries = @(Get-ChildItem -LiteralPath $root -Force -ErrorAction Stop)
        if ($entries.Count -gt 0) { throw [IO.InvalidDataException]::new('PackageRoot must be new or empty.') }
    }
    else {
        $null = New-Item -ItemType Directory -Path $root -Force -ErrorAction Stop
    }
    $opaqueInstanceId = ConvertTo-SsasHealthOpaqueInstanceId -InstanceId $InstanceId
    $inventoryFile = Join-Path ([IO.Path]::GetTempPath()) "ssas-health-inventory-$([guid]::NewGuid().ToString('N')).csv"
    try {
        [pscustomobject]@{ ServerId = $ServerId; InstanceId = $opaqueInstanceId; Platform = $Platform } |
            Export-Csv -LiteralPath $inventoryFile -Encoding utf8
        $parameters = @{
            Server = $Server; ComputerName = $ComputerName; ServerId = $ServerId; InstanceId = $opaqueInstanceId
            Platform = $Platform; RunId = $RunId; OutputRoot = $root; ErrorAction = 'Stop'
            SqlAgentHistoryMaximumRows = $SqlAgentHistoryMaximumRows
        }
        foreach ($pair in @{
            SSASCredential = $SSASCredential; WindowsCredential = $WindowsCredential; SqlAgentServer = $SqlAgentServer
            SqlAgentCredential = $SqlAgentCredential; SqlAgentTimeZoneId = $SqlAgentTimeZoneId
            SqlAgentHistoryStartDate = $SqlAgentHistoryStartDate; SqlAgentHistoryEndDate = $SqlAgentHistoryEndDate
            AzureResourceId = $AzureResourceId; AzureAccessToken = $AzureAccessToken
        }.GetEnumerator()) {
            if ($null -ne $pair.Value -and -not ($pair.Value -is [string] -and [string]::IsNullOrWhiteSpace($pair.Value))) {
                $parameters[[string]$pair.Key] = $pair.Value
            }
        }
        if ($ApproveAzureEvidence) {
            $parameters.ApproveAzureEvidence = $true
            $parameters.AzureMetricsStartUtc = $AzureMetricsStartUtc
            $parameters.AzureMetricsEndUtc = $AzureMetricsEndUtc
        }
        if ($TrackingScope) { $parameters.TrackingScope = $TrackingScope }
        $collection = Invoke-SsasHealthDirectCollectorSet @parameters
        $usedBytes = Assert-SsasHealthEvidenceSizeBound -Path $root -MaximumBytes $MaximumOutputBytes
        $seal = New-SsasHealthOfflineEvidencePackage -PackageRoot $root -RunId $RunId -InventoryPath $inventoryFile -Confirm:$false
        [pscustomobject]@{
            Status = $seal.Status; RunId = $RunId; PackageRoot = $root
            CollectionStatus = $collection.Status; Collection = $collection
            ArtifactCount = $seal.ArtifactCount; VerifiedArtifactCount = $seal.VerifiedArtifactCount
            OutputBytes = $usedBytes; ManifestSha256 = $seal.ManifestSha256
        }
    }
    finally {
        if (Test-Path -LiteralPath $inventoryFile -PathType Leaf) {
            Remove-Item -LiteralPath $inventoryFile -Force -ErrorAction Stop
        }
    }
}
