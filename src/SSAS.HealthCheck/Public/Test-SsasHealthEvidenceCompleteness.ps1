function Test-SsasHealthEvidenceCompleteness {
    <#
    .SYNOPSIS
    Checks evidence manifest integrity and required evidence groups per server.

    .DESCRIPTION
    Validates manifest integrity and source outcomes, then checks the reviewed
    capability requirements by server type. Required missing or unsuccessful
    evidence always produces Incomplete.

    .PARAMETER PackageRoot
    Root directory of a version 1.0.0 evidence package.

    .PARAMETER InventoryPath
    Optional inventory CSV. Defaults to inventory.csv in PackageRoot.

    .EXAMPLE
    Test-SsasHealthEvidenceCompleteness -PackageRoot .\EvidencePack
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string] $PackageRoot,
        [string] $InventoryPath
    )

    $root = Get-SsasHealthFullPath -Path $PackageRoot
    $importResult = Import-SsasHealthOfflineEvidence -PackageRoot $root
    if (-not $InventoryPath) {
        $InventoryPath = Join-Path $root 'inventory.csv'
    }
    $inventory = Read-SsasHealthInventory -Path $InventoryPath

    $manifest = Read-SsasHealthJson -Path (Join-Path $root 'manifest.json')
    $requirements = Read-SsasHealthEvidenceRequirementCatalog
    $serverResults = foreach ($server in $inventory | Sort-Object ServerId) {
        $allServerArtifacts = @($manifest.Artifacts | Where-Object ServerId -eq $server.ServerId)
        $serverArtifacts = @($allServerArtifacts | Where-Object Status -eq 'Succeeded')
        $capabilities = @(Get-SsasHealthCapabilityResult -Server $server -Artifacts $allServerArtifacts -Requirements $requirements)
        $kinds = @($capabilities | Where-Object Status -eq 'Complete' | ForEach-Object Id)
        $excludedKinds = @($allServerArtifacts | Where-Object Status -eq 'Excluded' | ForEach-Object Kind | Sort-Object -Unique)
        $missing = @($capabilities | Where-Object Status -ne 'Complete' | ForEach-Object Id)

        [pscustomobject]@{
            ServerId        = [string]$server.ServerId
            InstanceId      = [string]$server.InstanceId
            Platform        = [string]$server.Platform
            Status          = if ($missing.Count -eq 0) { 'Complete' } else { 'Incomplete' }
            ArtifactCount   = $serverArtifacts.Count
            ExcludedKinds   = $excludedKinds
            PresentKinds    = $kinds
            MissingKinds    = $missing
            Capabilities    = $capabilities
            EvidenceIds     = @($serverArtifacts | ForEach-Object EvidenceId | Sort-Object)
        }
    }

    $overallStatus = if (@($serverResults | Where-Object Status -eq 'Incomplete').Count -gt 0) { 'Incomplete' } else { 'Complete' }
    $result = [pscustomobject]@{
        CompletenessSchemaVersion = '1.0.0'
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
