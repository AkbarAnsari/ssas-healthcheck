function Import-SsasHealthOfflineEvidence {
    <#
    .SYNOPSIS
    Validates an offline evidence directory without executing its contents.

    .DESCRIPTION
    Reads package metadata and validates manifest paths and SHA-256 hashes.
    Imported evidence remains in place and is never executed or modified.

    .OUTPUTS
    PSCustomObject describing the verified run and artifact count.

    .NOTES
    Privacy, schema, identity, status, size and hash failures throw. Success
    validates the package, not its required evidence completeness or health.

    .PARAMETER PackageRoot
    Path to an extracted evidence package directory.

    .PARAMETER OperationalOutputRoot
    Optional access-controlled directory outside the package that receives execution tracking.

    .PARAMETER TrackingScope
    Execution scope supplied by a parent operation; omit when invoking the command directly.

    .EXAMPLE
    Import-SsasHealthOfflineEvidence -PackageRoot .\EvidencePack
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string] $PackageRoot,
        [string] $OperationalOutputRoot,
        [object] $TrackingScope
    )

    $tracked = Invoke-SsasHealthTrackedCommand -Command $MyInvocation.MyCommand -BoundParameters $PSBoundParameters -Specification @{
        OperationCode = 'Assess.VerifyPackage'
        Name = 'Verify package and manifest'
        Placement = 'PackageImport'
        EvidenceRootParameter = 'PackageRoot'
        RunIdFromPackageParameter = 'PackageRoot'
    }
    if ($tracked.Handled) { return $tracked.Output }
    $operation = Get-SsasHealthExecutionSelf -Scope $TrackingScope -Command $MyInvocation.MyCommand

    $root = Get-SsasHealthFullPath -Path $PackageRoot
    if (-not (Test-Path -LiteralPath $root -PathType Container)) {
        throw [System.IO.DirectoryNotFoundException]::new("Evidence package does not exist: $root")
    }
    if ((Get-Item -LiteralPath $root -ErrorAction Stop).Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
        throw [System.IO.InvalidDataException]::new('Evidence package root cannot be a symbolic link or reparse point.')
    }
    $linkedDirectory = Get-ChildItem -LiteralPath $root -Directory -Recurse -Force -ErrorAction Stop |
        Where-Object { $_.Attributes -band [System.IO.FileAttributes]::ReparsePoint } |
        Select-Object -First 1
    $linkedFile = Get-ChildItem -LiteralPath $root -File -Recurse -Force -ErrorAction Stop |
        Where-Object { $_.Attributes -band [System.IO.FileAttributes]::ReparsePoint } |
        Select-Object -First 1
    if ($linkedDirectory -or $linkedFile) {
        $linkPath = if ($linkedDirectory) { $linkedDirectory.FullName } else { $linkedFile.FullName }
        throw [System.IO.InvalidDataException]::new("Evidence packages cannot contain symbolic links or reparse points: $linkPath")
    }

    $packageFile = Join-Path $root 'package.json'
    $manifestFile = Join-Path $root 'manifest.json'
    foreach ($requiredPath in @($packageFile, $manifestFile)) {
        if (-not (Test-Path -LiteralPath $requiredPath -PathType Leaf)) {
            throw [System.IO.InvalidDataException]::new("Required package file is missing: $([System.IO.Path]::GetFileName($requiredPath))")
        }
        if ((Get-Item -LiteralPath $requiredPath -ErrorAction Stop).Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
            throw [System.IO.InvalidDataException]::new("Package metadata cannot be a symbolic link or reparse point: $([System.IO.Path]::GetFileName($requiredPath))")
        }
    }

    $package = Read-SsasHealthJson -Path $packageFile
    $manifest = Read-SsasHealthJson -Path $manifestFile
    $packageSchemaPath = Join-Path $PSScriptRoot '../../../schemas/raw/package.schema.json'
    $manifestSchemaPath = Join-Path $PSScriptRoot '../../../schemas/manifest/evidence-manifest.schema.json'
    if (-not (Test-Json -LiteralPath $packageFile -SchemaFile $packageSchemaPath -ErrorAction Stop)) {
        throw [System.IO.InvalidDataException]::new('Package metadata does not match the package schema.')
    }
    if (-not (Test-Json -LiteralPath $manifestFile -SchemaFile $manifestSchemaPath -ErrorAction Stop)) {
        throw [System.IO.InvalidDataException]::new('Evidence manifest does not match the manifest schema.')
    }
    if ($package.PackageSchemaVersion -ne '1.0.0' -or $manifest.ManifestVersion -ne '1.1.0') {
        throw [System.IO.InvalidDataException]::new('Unsupported evidence package or manifest version.')
    }
    $privacyPolicy = Get-SsasHealthPrivacyPolicy
    if ([string]$manifest.PrivacyPolicyVersion -cne [string]$privacyPolicy.Policy.PolicyVersion -or
        [string]$manifest.PrivacyValidationStatus -cne 'Passed') {
        throw [System.IO.InvalidDataException]::new('Manifest privacy policy version or validation status is not accepted.')
    }
    if ([string]$package.RunId -ne [string]$manifest.RunId) {
        throw [System.IO.InvalidDataException]::new('Package and manifest RunId values do not match.')
    }
    if ([string]::IsNullOrWhiteSpace([string]$package.ManifestSha256) -or
        (Get-SsasHealthSha256 -Path $manifestFile) -ne ([string]$package.ManifestSha256).ToLowerInvariant()) {
        throw [System.IO.InvalidDataException]::new('Manifest SHA-256 does not match the package commitment.')
    }
    Assert-SsasHealthPrivacyObject -Value $manifest -Policy $privacyPolicy.Policy `
        -ArtifactPath 'manifest.json' -FieldPath '$'
    Assert-SsasHealthPrivacyObject -Value $package -Policy $privacyPolicy.Policy `
        -ArtifactPath 'package.json' -FieldPath '$'
    if ([int]$manifest.ArtifactCount -ne @($manifest.Artifacts).Count) {
        throw [System.IO.InvalidDataException]::new('Manifest ArtifactCount does not match the artifacts array.')
    }
    $rawManifest = [System.Text.Json.JsonDocument]::Parse([System.IO.File]::ReadAllText($manifestFile))
    $rawTimestampByEvidenceId = @{}
    try {
        foreach ($rawArtifact in $rawManifest.RootElement.GetProperty('Artifacts').EnumerateArray()) {
            $rawEvidenceId = $rawArtifact.GetProperty('EvidenceId').GetString()
            $rawOriginalTimestampElement = [System.Text.Json.JsonElement]::new()
            if ($rawArtifact.TryGetProperty('OriginalTimestamp', [ref]$rawOriginalTimestampElement) -and
                $rawOriginalTimestampElement.ValueKind -eq [System.Text.Json.JsonValueKind]::String) {
                $rawTimestampByEvidenceId[$rawEvidenceId] = $rawOriginalTimestampElement.GetString()
            }
        }
    }
    finally {
        $rawManifest.Dispose()
    }
    $inventory = Read-SsasHealthInventory -Path (Join-Path $root 'inventory.csv')
    $inventoryServerIds = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($server in $inventory) {
        $null = $inventoryServerIds.Add([string]$server.ServerId)
    }
    $instanceByServer = @{}
    $azureCaptureByServer = @{}
    foreach ($server in $inventory) {
        $instanceByServer[[string]$server.ServerId] = [string]$server.InstanceId
    }

    $verified = 0
    $seenIds = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $seenPaths = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $seenSourceRoles = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($artifact in @($manifest.Artifacts)) {
        if ([string]$artifact.RunId -ne [string]$manifest.RunId) {
            throw [System.IO.InvalidDataException]::new("Artifact RunId does not match the package: $($artifact.RelativePath)")
        }
        $rawOriginalTimestamp = $null
        if ($rawTimestampByEvidenceId.ContainsKey([string]$artifact.EvidenceId)) {
            $rawOriginalTimestamp = [string]$rawTimestampByEvidenceId[[string]$artifact.EvidenceId]
        }
        Assert-SsasHealthManifestTimestampState -Artifact $artifact -RawOriginalTimestamp $rawOriginalTimestamp
        if ([string]$artifact.Status -eq 'Excluded' -and
            [string]::IsNullOrWhiteSpace([string]$artifact.ExclusionReason)) {
            throw [System.IO.InvalidDataException]::new("Excluded artifact requires a non-empty ExclusionReason: $($artifact.RelativePath)")
        }
        if ([string]$artifact.Status -eq 'NotApplicable' -and
            [string]::IsNullOrWhiteSpace([string]$artifact.StatusReason)) {
            throw [System.IO.InvalidDataException]::new("NotApplicable artifact requires a non-empty StatusReason: $($artifact.RelativePath)")
        }
        if (-not (Test-SsasHealthSafeRelativePath -Path ([string]$artifact.RelativePath))) {
            throw [System.IO.InvalidDataException]::new("Unsafe artifact path in manifest: $($artifact.RelativePath)")
        }
        if (-not $seenIds.Add([string]$artifact.EvidenceId)) {
            throw [System.IO.InvalidDataException]::new("Duplicate EvidenceId in manifest: $($artifact.EvidenceId)")
        }
        if (-not $seenPaths.Add(([string]$artifact.RelativePath).Replace('\', '/'))) {
            throw [System.IO.InvalidDataException]::new("Duplicate artifact path in manifest: $($artifact.RelativePath)")
        }
        $sourceIdentity = "$($artifact.ServerId)`n$($artifact.InstanceId)`n$([IO.Path]::GetFileName([string]$artifact.RelativePath))`n$($artifact.CollectorName)`n$($artifact.CollectedAtUtc)`n$($artifact.Sha256)"
        if (-not $seenSourceRoles.Add($sourceIdentity)) {
            throw [IO.InvalidDataException]::new("Duplicate logical source evidence in manifest: $($artifact.RelativePath)")
        }

        $artifactPath = Get-SsasHealthFullPath -Path (Join-Path $root ([string]$artifact.RelativePath))
        $relativePath = Get-SsasHealthRelativePath -Root $root -Path $artifactPath
        if ($relativePath -ne ([string]$artifact.RelativePath).Replace('\', '/')) {
            throw [System.IO.InvalidDataException]::new("Artifact path escapes package root: $($artifact.RelativePath)")
        }
        $segments = $relativePath -split '/'
        if ($segments[0] -eq 'runs') {
            if ($segments.Count -lt 4 -or $segments[1] -ne [string]$manifest.RunId -or
                [string]$artifact.ServerId -ne $segments[2] -or -not $inventoryServerIds.Contains($segments[2]) -or
                [string]$artifact.InstanceId -ne $instanceByServer[$segments[2]]) {
                throw [System.IO.InvalidDataException]::new("Artifact path and server association do not match the package inventory: $relativePath")
            }
        }
        elseif ($relativePath -eq 'inventory.csv') {
            if ($null -ne $artifact.ServerId) {
                throw [System.IO.InvalidDataException]::new('Inventory artifact cannot be associated with a server.')
            }
        }
        elseif ($null -ne $artifact.ServerId) {
            throw [System.IO.InvalidDataException]::new("Non-run artifact cannot be associated with a server: $relativePath")
        }
        if ([string]$artifact.Kind -ne (Get-SsasHealthArtifactKind -RelativePath $relativePath)) {
            throw [System.IO.InvalidDataException]::new("Artifact Kind does not match its path: $relativePath")
        }
        if (-not (Test-Path -LiteralPath $artifactPath -PathType Leaf)) {
            throw [System.IO.FileNotFoundException]::new("Manifest artifact is missing: $($artifact.RelativePath)")
        }

        $file = Get-Item -LiteralPath $artifactPath -ErrorAction Stop
        if ($artifact.CollectedAtUtc) {
            $collectedAt = [DateTimeOffset]::Parse([string]$artifact.CollectedAtUtc, [Globalization.CultureInfo]::InvariantCulture)
            if ($collectedAt -gt [DateTimeOffset]::UtcNow.AddMinutes(10)) {
                throw [IO.InvalidDataException]::new("Artifact collection timestamp is implausibly in the future: $($artifact.RelativePath)")
            }
            if ($collectedAt -gt [DateTimeOffset]::Parse([string]$manifest.ManifestCreatedAtUtc, [Globalization.CultureInfo]::InvariantCulture).AddMinutes(10)) {
                throw [IO.InvalidDataException]::new("Artifact collection timestamp is after the manifest creation time: $($artifact.RelativePath)")
            }
        }
        if ($file.Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
            throw [System.IO.InvalidDataException]::new("Manifest artifact cannot be a symbolic link or reparse point: $($artifact.RelativePath)")
        }
        if ($file.Length -ne [long]$artifact.SizeBytes) {
            throw [System.IO.InvalidDataException]::new("Artifact size mismatch: $($artifact.RelativePath)")
        }
        if ((Get-SsasHealthSha256 -Path $artifactPath) -ne ([string]$artifact.Sha256).ToLowerInvariant()) {
            throw [System.IO.InvalidDataException]::new("Artifact SHA-256 mismatch: $($artifact.RelativePath)")
        }
        $privacyResult = Assert-SsasHealthPrivacyEvidence -Path $artifactPath -RelativePath $relativePath
        if ([string]$artifact.PrivacyPolicyVersion -cne [string]$privacyResult.PolicyVersion -or
            [string]$artifact.PrivacyValidationStatus -cne 'Passed' -or
            [string]$artifact.PrivacyValidationStatus -cne [string]$privacyResult.ValidationStatus -or
            [bool]$artifact.RedactionApplied -ne [bool]$privacyResult.RedactionApplied -or
            [int]$artifact.RedactedFieldCount -ne [int]$privacyResult.RedactedFieldCount -or
            [int]$artifact.ExcludedFieldCount -ne [int]$privacyResult.ExcludedFieldCount -or
            [bool]$artifact.PseudonymizationApplied -ne [bool]$privacyResult.PseudonymizationApplied -or
            [int]$artifact.SensitiveContentFindingCount -ne [int]$privacyResult.SensitiveContentFindingCount -or
            (@($artifact.PrivacyReasonCodes) -join ',') -cne (@($privacyResult.PrivacyReasonCodes) -join ',')) {
            throw [System.IO.InvalidDataException]::new("Artifact privacy provenance is missing or does not match '$relativePath'.")
        }
        $sourceStatus = Get-SsasHealthArtifactSourceStatus -PackageRoot $root -RelativePath $relativePath `
            -RunId ([string]$manifest.RunId) -CollectionMode ([string]$package.CollectionMode) -ServerId ([string]$artifact.ServerId) `
            -InstanceId ([string]$artifact.InstanceId)
        $statusPrecedence = @{ Succeeded = 0; NotApplicable = 1; Excluded = 2; Partial = 3; Failed = 4 }
        if ($statusPrecedence[[string]$artifact.Status] -lt $statusPrecedence[[string]$sourceStatus]) {
            throw [System.IO.InvalidDataException]::new("Artifact status contradicts its source outcome: $relativePath")
        }
        $evidenceSchemaPath = Get-SsasHealthRawEvidenceSchemaPath -RelativePath $relativePath
        if ($evidenceSchemaPath) {
            if (-not (Test-Json -LiteralPath $artifactPath -SchemaFile $evidenceSchemaPath -ErrorAction Stop)) {
                throw [System.IO.InvalidDataException]::new("Raw evidence does not match its schema: $relativePath")
            }
        }
        if ($relativePath -match '(?i)^runs/[^/]+/([^/]+)/azure/(vm-inventory|monitor-metrics|disks|network|extensions)\.json$') {
            $serverId = $Matches[1]
            $inventoryServer = @($inventory | Where-Object { [string]$_.ServerId -ceq $serverId })
            if ($inventoryServer.Count -ne 1 -or [string]$inventoryServer[0].Platform -ine 'AzureVM') {
                throw [System.IO.InvalidDataException]::new("Azure evidence requires a matching AzureVM inventory row: $relativePath")
            }
            $azureEvidence = Read-SsasHealthJson -Path $artifactPath
            $captureFileName = [System.IO.Path]::GetFileName($relativePath)
            Assert-SsasHealthAzureEvidencePayload -Evidence $azureEvidence -FileName $captureFileName
            if ([string]$azureEvidence.RunId -cne [string]$manifest.RunId -or
                [string]$azureEvidence.ServerId -cne $serverId -or
                [string]$azureEvidence.InstanceId -cne [string]$inventoryServer[0].InstanceId -or
                [string]$azureEvidence.CollectionMode -cne [string]$package.CollectionMode) {
                throw [System.IO.InvalidDataException]::new("Azure evidence provenance does not match the package inventory: $relativePath")
            }
            if (-not $azureCaptureByServer.ContainsKey($serverId)) {
                $azureCaptureByServer[$serverId] = @{}
            }
            if ($azureCaptureByServer[$serverId].ContainsKey($captureFileName)) {
                throw [System.IO.InvalidDataException]::new("Azure evidence contains a duplicate artifact role: $relativePath")
            }
            $azureCaptureByServer[$serverId][$captureFileName] = [string]$azureEvidence.CaptureId
        }
        $identity = "$relativePath`n$(([string]$artifact.Sha256).ToLowerInvariant())"
        $identityHash = [System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::UTF8.GetBytes($identity))
        $expectedEvidenceId = 'ev-' + [Convert]::ToHexString($identityHash).ToLowerInvariant().Substring(0, 20)
        if ([string]$artifact.EvidenceId -ne $expectedEvidenceId) {
            throw [System.IO.InvalidDataException]::new("EvidenceId does not match the artifact path and content hash: $relativePath")
        }
        $verified++
        Write-SsasHealthExecutionProgress -Operation $operation -Completed $verified -Total @($manifest.Artifacts).Count -Unit Artifacts
    }
    foreach ($serverId in $azureCaptureByServer.Keys) {
        $captureFiles = $azureCaptureByServer[$serverId]
        if (@($captureFiles.Values | Sort-Object -Unique).Count -gt 1) {
            throw [System.IO.InvalidDataException]::new("Azure evidence artifacts do not share a capture ID for server '$serverId'.")
        }
    }
    if (-not $seenPaths.Contains('inventory.csv')) {
        throw [System.IO.InvalidDataException]::new('Inventory must be listed as a manifest artifact.')
    }

    $unlisted = Get-ChildItem -LiteralPath $root -File -Recurse -Force -ErrorAction Stop |
        Where-Object {
            $relativePath = (Get-SsasHealthRelativePath -Root $root -Path $_.FullName).Replace('\', '/')
            $relativePath -notin @('package.json', 'manifest.json') -and
            $relativePath -notmatch '^(normalized|reports|logs)/' -and
            -not $seenPaths.Contains($relativePath)
        } |
        Select-Object -First 1
    if ($unlisted) {
        throw [System.IO.InvalidDataException]::new("Unlisted package artifact: $($unlisted.FullName)")
    }

    [pscustomobject]@{
        Status          = 'Succeeded'
        PackageRoot     = $root
        RunId           = [string]$manifest.RunId
        ArtifactCount   = $verified
        PackageVersion  = [string]$package.PackageVersion
        VerifiedAtUtc   = [DateTime]::UtcNow.ToString('o')
        ExecutedContent = $false
    }
}
