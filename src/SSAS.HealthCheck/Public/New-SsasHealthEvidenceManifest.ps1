function New-SsasHealthEvidenceManifest {
    <#
    .SYNOPSIS
    Hashes package artifacts and writes a deterministic evidence manifest.

    .DESCRIPTION
    Records source files below PackageRoot, excluding package metadata, the
    manifest, and generated normalized, report, and log output. Artifact status
    reflects validated source outcomes; file existence alone is not success.
    Source artifacts are read only and are never rewritten.

    .OUTPUTS
    Manifest object containing artifact IDs, hashes, statuses and privacy results.

    .NOTES
    Use only at the trusted collection/sealing origin. Hashing changed evidence
    cannot authenticate it; never reseal a suspect package to bypass a rejection.

    .PARAMETER PackageRoot
    Root directory of the evidence package.

    .PARAMETER RunId
    Stable identifier for the collection run.

    .PARAMETER CollectorVersion
    Version of the collector or exporter that created the package.

    .PARAMETER OperationalOutputRoot
    Optional access-controlled directory outside the package that receives execution tracking.

    .PARAMETER TrackingScope
    Execution scope supplied by a parent operation; omit when invoking the command directly.

    .EXAMPLE
    New-SsasHealthEvidenceManifest -PackageRoot .\EvidencePack -RunId pilot-001
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string] $PackageRoot,
        [Parameter(Mandatory)]
        [ValidatePattern('^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$')]
        [string] $RunId,
        [ValidateSet('Direct', 'OfflineExport')]
        [string] $CollectionMode,
        [ValidateNotNullOrEmpty()]
        [string] $CollectorVersion = '0.1.0',
        [string] $OperationalOutputRoot,
        [object] $TrackingScope
    )

    $tracked = Invoke-SsasHealthTrackedCommand -Command $MyInvocation.MyCommand -BoundParameters $PSBoundParameters -Specification @{
        OperationCode = 'Package.Manifest'
        Name = 'Create evidence manifest'
        Placement = 'PackageSeal'
        EvidenceRootParameter = 'PackageRoot'
        RunIdParameter = 'RunId'
    }
    if ($tracked.Handled) { return $tracked.Output }
    $operation = Get-SsasHealthExecutionSelf -Scope $TrackingScope -Command $MyInvocation.MyCommand

    $root = Get-SsasHealthFullPath -Path $PackageRoot
    if (-not (Test-Path -LiteralPath $root -PathType Container)) {
        throw [System.IO.DirectoryNotFoundException]::new("Package root does not exist: $root")
    }
    if ((Get-Item -LiteralPath $root).Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
        throw [System.IO.InvalidDataException]::new('Package root cannot be a symbolic link or reparse point.')
    }

    $manifestPath = Join-Path $root 'manifest.json'
    $packagePath = Join-Path $root 'package.json'
    if (-not (Test-Path -LiteralPath $packagePath -PathType Leaf)) {
        throw [System.IO.FileNotFoundException]::new("Package metadata is missing: $packagePath")
    }
    if ((Get-Item -LiteralPath $packagePath -ErrorAction Stop).Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
        throw [System.IO.InvalidDataException]::new('Package metadata cannot be a symbolic link or reparse point.')
    }
    if ((Test-Path -LiteralPath $manifestPath) -and
        ((Get-Item -LiteralPath $manifestPath -ErrorAction Stop).Attributes -band [System.IO.FileAttributes]::ReparsePoint)) {
        throw [System.IO.InvalidDataException]::new('Evidence manifest cannot be a symbolic link or reparse point.')
    }
    $package = Read-SsasHealthJson -Path $packagePath
    if ($package.PackageSchemaVersion -ne '1.0.0' -or [string]$package.RunId -ne $RunId) {
        throw [System.IO.InvalidDataException]::new('Package schema version or RunId does not match the requested manifest.')
    }
    if ([string]::IsNullOrWhiteSpace($CollectionMode)) {
        $CollectionMode = [string]$package.CollectionMode
    }
    if ($CollectionMode -notin @('Direct', 'OfflineExport') -or $package.CollectionMode -ne $CollectionMode) {
        throw [System.IO.InvalidDataException]::new('CollectionMode must match the package metadata and be Direct or OfflineExport.')
    }
    $inventoryPath = Join-Path $root 'inventory.csv'
    $inventory = Read-SsasHealthInventory -Path $inventoryPath
    $instanceByServer = @{}
    foreach ($server in $inventory) {
        $instanceByServer[[string]$server.ServerId] = [string]$server.InstanceId
    }

    $linkedDirectory = Get-ChildItem -LiteralPath $root -Directory -Recurse -Force -ErrorAction Stop |
        Where-Object { $_.Attributes -band [System.IO.FileAttributes]::ReparsePoint } |
        Select-Object -First 1
    if ($linkedDirectory) {
        throw [System.IO.InvalidDataException]::new("Evidence directories cannot contain symbolic links or reparse points: $($linkedDirectory.FullName)")
    }
    $files = Get-ChildItem -LiteralPath $root -File -Recurse -Force -ErrorAction Stop |
        Where-Object {
            $relative = (Get-SsasHealthRelativePath -Root $root -Path $_.FullName).ToLowerInvariant()
            $_.FullName -ne $manifestPath -and
            $_.Name -ne 'package.json' -and
            $relative -notmatch '^(normalized|reports|logs)/'
        } |
        Sort-Object { Get-SsasHealthRelativePath -Root $root -Path $_.FullName }

    $artifacts = [System.Collections.Generic.List[object]]::new()
    $totalFiles = @($files).Count
    foreach ($file in $files) {
        Write-SsasHealthExecutionProgress -Operation $operation -Completed $artifacts.Count -Total $totalFiles -Unit Artifacts
        if ($file.Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
            throw [System.IO.InvalidDataException]::new("Evidence artifacts cannot be symbolic links or reparse points: $($file.FullName)")
        }
        $relativePath = Get-SsasHealthRelativePath -Root $root -Path $file.FullName
        $privacyResult = Assert-SsasHealthPrivacyEvidence -Path $file.FullName -RelativePath $relativePath
        $segments = $relativePath -split '/'
        $serverId = $null
        if ($segments[0] -eq 'runs') {
            if ($segments.Count -lt 4 -or $segments[1] -ne $RunId) {
                throw [System.IO.InvalidDataException]::new("Evidence path must belong to the requested run and server: $relativePath")
            }
            $serverId = $segments[2]
            if (-not $instanceByServer.ContainsKey($serverId)) {
                throw [System.IO.InvalidDataException]::new("Evidence server '$serverId' is missing from inventory.")
            }
        }
        $identity = "$relativePath`n$(Get-SsasHealthSha256 -Path $file.FullName)"
        $identityHash = [System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::UTF8.GetBytes($identity))
        $evidenceId = 'ev-' + [Convert]::ToHexString($identityHash).ToLowerInvariant().Substring(0, 20)
        $timestampMetadata = Get-SsasHealthExplicitEvidenceTimestamp -Path $file.FullName -RelativePath $relativePath
        $sourceStatus = Get-SsasHealthArtifactSourceStatus -PackageRoot $root -RelativePath $relativePath `
            -RunId $RunId -CollectionMode $CollectionMode -ServerId ([string]$serverId) `
            -InstanceId $(if ($serverId) { [string]$instanceByServer[$serverId] } else { '' })
        $declaredSchemaVersion = '1.0.0'
        if ($file.Extension -ieq '.json') {
            try {
                $raw = Read-SsasHealthJson -Path $file.FullName
                if ($raw.SchemaVersion) { $declaredSchemaVersion = [string]$raw.SchemaVersion }
            }
            catch {
                throw [IO.InvalidDataException]::new("Evidence JSON cannot be parsed: $relativePath", $_.Exception)
            }
        }
        $sourceIdentity = "$serverId`n$instanceByServer[$serverId]`n$relativePath`n$sourceStatus"
        $artifacts.Add([ordered]@{
                EvidenceId      = $evidenceId
                RelativePath    = $relativePath
                ServerId        = $serverId
                InstanceId      = if ($serverId) { $instanceByServer[$serverId] } else { $null }
                RunId           = $RunId
                CollectorName   = [System.IO.Path]::GetFileNameWithoutExtension($file.Name)
                CollectorVersion = $CollectorVersion
                CollectionMode  = $CollectionMode
                SourceCommandId = if ($relativePath -match '/ssas/dmv/(?:catalog-[0-9]{4,6}/)?([^/]+)\.(xml|json|csv)$') {
                    "DMV-$([System.IO.Path]::GetFileNameWithoutExtension($relativePath))-v1"
                } else { $null }
                SchemaVersion   = $declaredSchemaVersion
                SourceIdentity  = 'src-' + [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData(
                    [Text.Encoding]::UTF8.GetBytes($sourceIdentity))).ToLowerInvariant().Substring(0, 20)
                SizeBytes       = $file.Length
                CollectedAtUtc  = $timestampMetadata.CollectedAtUtc
                FileLastWriteTimeUtc = $file.LastWriteTimeUtc.ToString('o')
                OriginalTimestamp = $timestampMetadata.OriginalTimestamp
                OriginalTimeZone = $timestampMetadata.OriginalTimeZone
                OriginalUtcOffset = $timestampMetadata.OriginalUtcOffset
                TimestampStatus = $timestampMetadata.TimestampStatus
                TimestampSourceField = $timestampMetadata.TimestampSourceField
                Sha256          = Get-SsasHealthSha256 -Path $file.FullName
                Status          = $sourceStatus
                ErrorCode       = $null
                ErrorMessage    = $null
                RedactionState  = if ($CollectionMode -eq 'Direct' -and $relativePath -match '/ssas/dmv/') { 'Applied' } else { 'Unknown' }
                PrivacyPolicyVersion = $privacyResult.PolicyVersion
                PrivacyValidationStatus = $privacyResult.ValidationStatus
                RedactionApplied = $privacyResult.RedactionApplied
                RedactedFieldCount = $privacyResult.RedactedFieldCount
                ExcludedFieldCount = $privacyResult.ExcludedFieldCount
                PseudonymizationApplied = $privacyResult.PseudonymizationApplied
                SensitiveContentFindingCount = $privacyResult.SensitiveContentFindingCount
                PrivacyReasonCodes = @($privacyResult.PrivacyReasonCodes)
                Kind            = Get-SsasHealthArtifactKind -RelativePath $relativePath
            })
    }
    Write-SsasHealthExecutionProgress -Operation $operation -Completed $artifacts.Count -Total $totalFiles -Unit Artifacts -Force

    $manifest = [ordered]@{
        ManifestVersion = '1.1.0'
        RunId           = $RunId
        ManifestCreatedAtUtc = [DateTime]::UtcNow.ToString('o')
        ArtifactCount   = $artifacts.Count
        PrivacyPolicyVersion = [string](Get-SsasHealthPrivacyPolicy).Policy.PolicyVersion
        PrivacyValidationStatus = 'Passed'
        Artifacts       = @($artifacts.ToArray())
    }
    $privacyPolicy = (Get-SsasHealthPrivacyPolicy).Policy
    Assert-SsasHealthPrivacyObject -Value $manifest -Policy $privacyPolicy `
        -ArtifactPath 'manifest.json' -FieldPath '$'
    Assert-SsasHealthPrivacyObject -Value $package -Policy $privacyPolicy `
        -ArtifactPath 'package.json' -FieldPath '$'

    if ($PSCmdlet.ShouldProcess($root, 'Write evidence manifest and bind its SHA-256 in package metadata')) {
        Write-SsasHealthJson -InputObject $manifest -Path $manifestPath
        $package['ManifestSha256'] = Get-SsasHealthSha256 -Path $manifestPath
        Write-SsasHealthJson -InputObject $package -Path $packagePath
    }

    [pscustomobject]$manifest
}
