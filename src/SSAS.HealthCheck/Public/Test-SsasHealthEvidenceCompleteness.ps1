function Test-SsasHealthEvidenceCompleteness {
    <#
    .SYNOPSIS
    Checks evidence manifest integrity and required evidence groups per server.

    .DESCRIPTION
    Validates manifest integrity and source outcomes, then checks the reviewed
    capability requirements by server type. Required missing or unsuccessful
    evidence always produces Incomplete.

    .OUTPUTS
    PSCustomObject containing per-server capabilities, MissingKinds and EvidenceIds.

    .NOTES
    Reimports verified evidence and writes completeness JSON/CSV. Required
    unsuccessful sources never satisfy a capability merely because a file exists.

    .PARAMETER PackageRoot
    Root directory of a version 1.0.0 evidence package.

    .PARAMETER InventoryPath
    Optional inventory CSV. Defaults to inventory.csv in PackageRoot.

    .PARAMETER OperationalOutputRoot
    Optional access-controlled directory outside the package that receives execution tracking.

    .PARAMETER TrackingScope
    Execution scope supplied by a parent operation; omit when invoking the command directly.

    .EXAMPLE
    Test-SsasHealthEvidenceCompleteness -PackageRoot .\EvidencePack
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string] $PackageRoot,
        [string] $InventoryPath,
        [string] $OperationalOutputRoot,
        [object] $TrackingScope
    )

    $tracked = Invoke-SsasHealthTrackedCommand -Command $MyInvocation.MyCommand -BoundParameters $PSBoundParameters -Specification @{
        OperationCode = 'Assess.Completeness'
        Name = 'Check evidence completeness'
        EvidenceRootParameter = 'PackageRoot'
        RunIdFromPackageParameter = 'PackageRoot'
    }
    if ($tracked.Handled) { return $tracked.Output }
    $operation = Get-SsasHealthExecutionSelf -Scope $TrackingScope -Command $MyInvocation.MyCommand
    $nested = if ($operation) { @{ TrackingScope = $operation } } else { @{} }

    $root = Get-SsasHealthFullPath -Path $PackageRoot
    $importResult = Import-SsasHealthOfflineEvidence -PackageRoot $root @nested
    if (-not $InventoryPath) {
        $InventoryPath = Join-Path $root 'inventory.csv'
    }
    $inventory = Read-SsasHealthInventory -Path $InventoryPath

    $manifest = Read-SsasHealthJson -Path (Join-Path $root 'manifest.json')
    $requirements = Read-SsasHealthEvidenceRequirementCatalog
    $serverResults = foreach ($server in $inventory | Sort-Object ServerId) {
        $allServerArtifacts = @($manifest.Artifacts | Where-Object ServerId -eq $server.ServerId)
        Get-SsasHealthServerCompleteness -Server $server -Artifacts $allServerArtifacts `
            -Requirements $requirements -PackageRoot $root
    }

    $overallStatus = if (@($serverResults | Where-Object Status -eq 'Incomplete').Count -gt 0) { 'Incomplete' } else { 'Complete' }
    $result = [pscustomobject]@{
        CompletenessSchemaVersion = '1.2.0'
        RunId                     = [string]$manifest.RunId
        Status                    = $overallStatus
        ManifestVerified          = $true
        VerifiedArtifactCount     = $importResult.ArtifactCount
        Servers                   = @($serverResults)
    }

    $outPath = Join-Path $root 'normalized/1.0.0/completeness.json'
    Write-SsasHealthJson -InputObject $result -Path $outPath
    $csvPath = Join-Path $root 'normalized/1.0.0/completeness.csv'
    $serverResults | Select-Object ServerId, InstanceId, Platform, Status, ArtifactCount,
        @{ Name = 'PresentKinds'; Expression = { $_.PresentKinds -join ';' } },
        @{ Name = 'MissingKinds'; Expression = { $_.MissingKinds -join ';' } } |
        Export-Csv -LiteralPath $csvPath -Encoding utf8

    $result
}
