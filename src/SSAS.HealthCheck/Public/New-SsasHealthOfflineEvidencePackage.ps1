function New-SsasHealthOfflineEvidencePackage {
    <#
    .SYNOPSIS
    Seals a customer-prepared evidence directory as a verified OfflineExport package.

    .DESCRIPTION
    Validates the inventory and run-scoped evidence tree, writes package metadata,
    creates the SHA-256 manifest, and verifies the completed package. Source
    evidence files are read only and are never executed.

    .PARAMETER PackageRoot
    Existing staging directory containing runs/<RunId>/<ServerId>/ evidence.

    .PARAMETER RunId
    Identifier of the single run being sealed.

    .PARAMETER InventoryPath
    Inventory CSV to include. Defaults to inventory.csv in PackageRoot.

    .EXAMPLE
    New-SsasHealthOfflineEvidencePackage -PackageRoot .\EvidencePack -RunId assessment-2026-01
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Medium')]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string] $PackageRoot,
        [Parameter(Mandatory)]
        [ValidatePattern('^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$')]
        [string] $RunId,
        [string] $InventoryPath
    )

    $root = Get-SsasHealthFullPath -Path $PackageRoot
    if (-not (Test-Path -LiteralPath $root -PathType Container)) {
        throw [System.IO.DirectoryNotFoundException]::new("Evidence staging directory does not exist: $root")
    }
    if ((Get-Item -LiteralPath $root -ErrorAction Stop).Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
        throw [System.IO.InvalidDataException]::new('Evidence staging directory cannot be a symbolic link or reparse point.')
    }

    $packagePath = Join-Path $root 'package.json'
    $manifestPath = Join-Path $root 'manifest.json'
    if ((Test-Path -LiteralPath $packagePath) -or (Test-Path -LiteralPath $manifestPath)) {
        throw [System.IO.InvalidDataException]::new('Staging directory already contains package metadata; refusing to overwrite it.')
    }

    if ([string]::IsNullOrWhiteSpace($InventoryPath)) {
        $InventoryPath = Join-Path $root 'inventory.csv'
    }
    $inventorySource = Get-SsasHealthFullPath -Path $InventoryPath
    $inventory = Read-SsasHealthInventory -Path $inventorySource
    $inventoryTarget = Join-Path $root 'inventory.csv'
    if ($inventorySource -ne $inventoryTarget -and (Test-Path -LiteralPath $inventoryTarget)) {
        throw [System.IO.InvalidDataException]::new('PackageRoot already contains inventory.csv; refusing to overwrite it.')
    }
    $inventoryFile = Get-Item -LiteralPath $inventorySource -ErrorAction Stop
    if ($inventoryFile.Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
        throw [System.IO.InvalidDataException]::new('Inventory cannot be a symbolic link or reparse point.')
    }

    $runPath = Join-Path $root "runs/$RunId"
    if (-not (Test-Path -LiteralPath $runPath -PathType Container)) {
        throw [System.IO.DirectoryNotFoundException]::new("Evidence for RunId '$RunId' is missing.")
    }
    $linkedDirectory = Get-ChildItem -LiteralPath $root -Directory -Recurse -Force -ErrorAction Stop |
        Where-Object { $_.Attributes -band [System.IO.FileAttributes]::ReparsePoint } |
        Select-Object -First 1
    $linkedFile = Get-ChildItem -LiteralPath $root -File -Recurse -Force -ErrorAction Stop |
        Where-Object { $_.Attributes -band [System.IO.FileAttributes]::ReparsePoint } |
        Select-Object -First 1
    if ($linkedDirectory -or $linkedFile) {
        $linkPath = if ($linkedDirectory) { $linkedDirectory.FullName } else { $linkedFile.FullName }
        throw [System.IO.InvalidDataException]::new("Evidence cannot contain symbolic links or reparse points: $linkPath")
    }
    $evidenceFiles = @(Get-ChildItem -LiteralPath $runPath -File -Recurse -Force -ErrorAction Stop)
    if ($evidenceFiles.Count -eq 0) {
        throw [System.IO.InvalidDataException]::new('At least one evidence file is required before sealing a package.')
    }

    $runDirectories = @(Get-ChildItem -LiteralPath (Join-Path $root 'runs') -Directory -Force -ErrorAction Stop)
    if (@($runDirectories | Where-Object Name -ne $RunId).Count -gt 0) {
        throw [System.IO.InvalidDataException]::new('An OfflineExport package must contain evidence for only the requested RunId.')
    }
    $packageFiles = @(Get-ChildItem -LiteralPath $root -File -Recurse -Force -ErrorAction Stop)
    foreach ($file in $packageFiles) {
        $relative = Get-SsasHealthRelativePath -Root $root -Path $file.FullName
        if ($relative -ne 'inventory.csv' -and $relative -notmatch "^runs/$([regex]::Escape($RunId))/[^/]+/.+") {
            throw [System.IO.InvalidDataException]::new("Staging file is outside the inventory or selected run: $relative")
        }
    }
    $runServerDirectories = @(Get-ChildItem -LiteralPath $runPath -Directory -Force -ErrorAction Stop)
    $runServerIds = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($serverDirectory in $runServerDirectories) {
        $null = $runServerIds.Add($serverDirectory.Name)
    }
    foreach ($server in $inventory) {
        if (-not $runServerIds.Contains([string]$server.ServerId)) {
            throw [System.IO.InvalidDataException]::new("Inventory server '$($server.ServerId)' has no evidence directory for this run.")
        }
    }
    $inventoryServerIds = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($server in $inventory) {
        $null = $inventoryServerIds.Add([string]$server.ServerId)
    }
    foreach ($serverDirectory in $runServerDirectories) {
        if (-not $inventoryServerIds.Contains($serverDirectory.Name)) {
            throw [System.IO.InvalidDataException]::new("Evidence directory '$($serverDirectory.Name)' is absent from the inventory.")
        }
    }

    if (-not $PSCmdlet.ShouldProcess($root, "Create and verify OfflineExport package $RunId")) {
        return [pscustomobject]@{
            Status = 'NotCreated'
            RunId = $RunId
            PackageRoot = $root
            InventoryCount = $inventory.Count
            ArtifactCount = $evidenceFiles.Count
        }
    }

    if ($inventorySource -ne $inventoryTarget) {
        Copy-Item -LiteralPath $inventorySource -Destination $inventoryTarget -ErrorAction Stop
    }
    $package = [ordered]@{
        PackageSchemaVersion = '1.0.0'
        PackageVersion = '0.1.0'
        RunId = $RunId
        CollectionMode = 'OfflineExport'
        CreatedAtUtc = [DateTime]::UtcNow.ToString('o')
    }
    Write-SsasHealthJson -InputObject $package -Path $packagePath
    $manifest = New-SsasHealthEvidenceManifest -PackageRoot $root -RunId $RunId -CollectionMode OfflineExport -Confirm:$false
    $verified = Import-SsasHealthOfflineEvidence -PackageRoot $root

    [pscustomobject]@{
        Status = 'Succeeded'
        RunId = $RunId
        PackageRoot = $root
        InventoryCount = $inventory.Count
        ArtifactCount = $manifest.ArtifactCount
        ManifestSha256 = (Read-SsasHealthJson -Path $packagePath).ManifestSha256
        VerifiedArtifactCount = $verified.ArtifactCount
    }
}
