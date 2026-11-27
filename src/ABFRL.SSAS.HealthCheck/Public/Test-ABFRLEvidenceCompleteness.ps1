function Test-ABFRLEvidenceCompleteness {
    <#
    .SYNOPSIS
    Checks evidence manifest integrity and required evidence groups per server.

    .DESCRIPTION
    Validates every manifest hash and checks baseline artifacts by declared
    server type. Missing required evidence always produces Incomplete.

    .PARAMETER PackageRoot
    Root directory of a version 1.0.0 evidence package.

    .PARAMETER InventoryPath
    Optional inventory CSV. Defaults to inventory.csv in PackageRoot.

    .EXAMPLE
    Test-ABFRLEvidenceCompleteness -PackageRoot .\EvidencePack
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string] $PackageRoot,
        [string] $InventoryPath
    )

    $root = Get-ABFRLFullPath -Path $PackageRoot
    $importResult = Import-ABFRLOfflineEvidence -PackageRoot $root
    if (-not $InventoryPath) {
        $InventoryPath = Join-Path $root 'inventory.csv'
    }
    $inventory = Read-ABFRLInventory -Path $InventoryPath

    $manifest = Read-ABFRLJson -Path (Join-Path $root 'manifest.json')
    $serverResults = foreach ($server in $inventory | Sort-Object ServerId) {
        $allServerArtifacts = @($manifest.Artifacts | Where-Object ServerId -eq $server.ServerId)
        $serverArtifacts = @($allServerArtifacts | Where-Object Status -eq 'Succeeded')
        $kinds = @($serverArtifacts | ForEach-Object Kind | Sort-Object -Unique)
        if ([string]$server.Platform -eq 'AzureVM') {
            $azureEvidencePaths = @{
                'vm-inventory.json' = $false
                'monitor-metrics.json' = $false
            }
            foreach ($artifact in $serverArtifacts | Where-Object { [string]$_.Kind -eq 'azure' }) {
                $fileName = [System.IO.Path]::GetFileName([string]$artifact.RelativePath)
                if ($azureEvidencePaths.ContainsKey($fileName)) {
                    $evidencePath = Join-Path $root ([string]$artifact.RelativePath)
                    $azureEvidence = Read-ABFRLJson -Path $evidencePath
                    if ([string]$azureEvidence.Status -eq 'Succeeded') {
                        $azureEvidencePaths[$fileName] = $true
                    }
                }
            }
            if (@($azureEvidencePaths.Values | Where-Object { -not $_ }).Count -gt 0) {
                $kinds = @($kinds | Where-Object { $_ -ne 'azure' })
            }
        }
        $excludedKinds = @($allServerArtifacts | Where-Object Status -eq 'Excluded' | ForEach-Object Kind | Sort-Object -Unique)
        $missing = [System.Collections.Generic.List[string]]::new()
        foreach ($requiredKind in @('ssas/dmv', 'ssas/model', 'host')) {
            if ($requiredKind -notin $kinds) {
                $missing.Add($requiredKind)
            }
        }
        if ([string]$server.Platform -match 'Azure' -and 'azure' -notin $kinds) {
            $missing.Add('azure')
        }

        [pscustomobject]@{
            ServerId        = [string]$server.ServerId
            InstanceId      = [string]$server.InstanceId
            Platform        = [string]$server.Platform
            Status          = if ($missing.Count -eq 0) { 'Complete' } else { 'Incomplete' }
            ArtifactCount   = $serverArtifacts.Count
            ExcludedKinds   = $excludedKinds
            PresentKinds    = $kinds
            MissingKinds    = @($missing.ToArray())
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
    Write-ABFRLJson -InputObject $result -Path $outPath
    $csvPath = Join-Path $root 'normalized/1.0.0/completeness.csv'
    $serverResults | Select-Object ServerId, InstanceId, Platform, Status, ArtifactCount,
        @{ Name = 'PresentKinds'; Expression = { $_.PresentKinds -join ';' } },
        @{ Name = 'MissingKinds'; Expression = { $_.MissingKinds -join ';' } } |
        Export-Csv -LiteralPath $csvPath -Encoding utf8

    $result
}
