function ConvertTo-SsasHealthCanonicalEvidence {
    <#
    .SYNOPSIS
    Converts verified evidence artifacts into a versioned canonical dataset.

    .DESCRIPTION
    Keeps raw artifacts unchanged and emits stable, evidence-linked records in
    normalized/1.0.0. Malformed supported documents stop conversion explicitly.

    .OUTPUTS
    PSCustomObject with canonical and model-inventory output paths and record count.

    .NOTES
    Verifies the package first. Raw evidence is read-only and never executed;
    normalized files are derived outputs and may be regenerated.

    .PARAMETER PackageRoot
    Root directory of a verified evidence package.

    .PARAMETER OperationalOutputRoot
    Optional access-controlled directory outside the package that receives execution tracking.

    .PARAMETER TrackingScope
    Execution scope supplied by a parent operation; omit when invoking the command directly.

    .EXAMPLE
    ConvertTo-SsasHealthCanonicalEvidence -PackageRoot .\EvidencePack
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
        OperationCode = 'Assess.Normalize'
        Name = 'Normalize evidence'
        EvidenceRootParameter = 'PackageRoot'
        RunIdFromPackageParameter = 'PackageRoot'
    }
    if ($tracked.Handled) { return $tracked.Output }
    $operation = Get-SsasHealthExecutionSelf -Scope $TrackingScope -Command $MyInvocation.MyCommand
    $nested = if ($operation) { @{ TrackingScope = $operation } } else { @{} }

    $root = Get-SsasHealthFullPath -Path $PackageRoot
    $null = Import-SsasHealthOfflineEvidence -PackageRoot $root @nested
    $manifest = Read-SsasHealthJson -Path (Join-Path $root 'manifest.json')

    $parsedArtifacts = 0
    $artifactTotal = @($manifest.Artifacts).Count
    $records = foreach ($artifact in @($manifest.Artifacts | Sort-Object RelativePath)) {
        Write-SsasHealthExecutionProgress -Operation $operation -Completed $parsedArtifacts -Total $artifactTotal -Unit Artifacts
        $parsedArtifacts++
        $path = Join-Path $root ([string]$artifact.RelativePath)
        $parsed = Get-SsasHealthCanonicalArtifactPayload -Path $path `
            -RelativePath ([string]$artifact.RelativePath) -EvidenceId ([string]$artifact.EvidenceId)

        [ordered]@{
            EvidenceId       = [string]$artifact.EvidenceId
            RunId            = [string]$artifact.RunId
            ServerId         = [string]$artifact.ServerId
            InstanceId       = [string]$artifact.InstanceId
            Kind             = [string]$artifact.Kind
            RelativePath     = [string]$artifact.RelativePath
            SourceSha256     = [string]$artifact.Sha256
            CollectedAtUtc   = $artifact.CollectedAtUtc
            FileLastWriteTimeUtc = $artifact.FileLastWriteTimeUtc
            TimestampStatus  = $artifact.TimestampStatus
            TimestampSourceField = $artifact.TimestampSourceField
            OriginalTimestamp = $artifact.OriginalTimestamp
            OriginalTimeZone = $artifact.OriginalTimeZone
            OriginalUtcOffset = $artifact.OriginalUtcOffset
            CollectorName    = [string]$artifact.CollectorName
            CollectionMode   = [string]$artifact.CollectionMode
            Status           = [string]$artifact.Status
            ParseStatus      = $parsed.ParseStatus
            Payload          = $parsed.Payload
        }
    }

    $canonical = [ordered]@{
        SchemaVersion = '1.0.0'
        RunId         = [string]$manifest.RunId
        Evidence      = @($records)
    }
    Write-SsasHealthExecutionProgress -Operation $operation -Completed $parsedArtifacts -Total $artifactTotal -Unit Artifacts -Force
    $outPath = Join-Path $root 'normalized/1.0.0/canonical-evidence.json'
    Write-SsasHealthJson -InputObject $canonical -Path $outPath
    $modelInventory = ConvertTo-SsasHealthModelInventory -RunId ([string]$manifest.RunId) -Evidence @($records)
    $modelInventoryPath = Join-Path $root 'normalized/1.0.0/model-inventory.json'
    Write-SsasHealthJson -InputObject $modelInventory -Path $modelInventoryPath
    $processingHistory = ConvertTo-SsasHealthProcessingHistory -RunId ([string]$manifest.RunId) -Evidence @($records)
    $processingHistoryPath = Join-Path $root 'normalized/1.0.0/processing-history.json'
    Write-SsasHealthJson -InputObject $processingHistory -Path $processingHistoryPath
    $processingHistorySchemaPath = Join-Path $PSScriptRoot '../../../schemas/canonical/processing-history.schema.json'
    if (-not (Test-Json -LiteralPath $processingHistoryPath -SchemaFile $processingHistorySchemaPath -ErrorAction Stop)) {
        throw [System.IO.InvalidDataException]::new('Processing history does not match its output schema.')
    }
    $entitySet = ConvertTo-SsasHealthCanonicalEntitySet -CanonicalEvidence $canonical -Manifest $manifest
    $entitySetPath = Join-Path $root 'normalized/2.0.0/canonical-entities.json'
    Write-SsasHealthJson -InputObject $entitySet -Path $entitySetPath
    $entitySetSchema = Join-Path $PSScriptRoot '../../../schemas/canonical/canonical-entities-v2.schema.json'
    if (-not (Test-Json -LiteralPath $entitySetPath -SchemaFile $entitySetSchema -ErrorAction Stop)) {
        throw [IO.InvalidDataException]::new('Canonical entity set does not match its schema.')
    }
    [pscustomobject]@{
        Status        = 'Succeeded'
        SchemaVersion = $canonical.SchemaVersion
        RunId         = $canonical.RunId
        EvidenceCount = @($records).Count
        OutputPath    = $outPath
        ModelInventoryPath = $modelInventoryPath
        ProcessingHistoryPath = $processingHistoryPath
        EntitySetPath = $entitySetPath
        EntitySchemaVersion = $entitySet.SchemaVersion
    }
}
