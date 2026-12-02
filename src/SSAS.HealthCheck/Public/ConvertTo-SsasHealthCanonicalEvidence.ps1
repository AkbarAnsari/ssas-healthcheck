function ConvertTo-SsasHealthCanonicalEvidence {
    <#
    .SYNOPSIS
    Converts verified evidence artifacts into a versioned canonical dataset.

    .DESCRIPTION
    Keeps raw artifacts unchanged and emits stable, evidence-linked records in
    normalized/1.0.0. Malformed supported documents stop conversion explicitly.

    .PARAMETER PackageRoot
    Root directory of a verified evidence package.

    .EXAMPLE
    ConvertTo-SsasHealthCanonicalEvidence -PackageRoot .\EvidencePack
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string] $PackageRoot
    )

    $root = Get-SsasHealthFullPath -Path $PackageRoot
    $null = Import-SsasHealthOfflineEvidence -PackageRoot $root
    $manifest = Read-SsasHealthJson -Path (Join-Path $root 'manifest.json')

    $records = foreach ($artifact in @($manifest.Artifacts | Sort-Object RelativePath)) {
        $path = Join-Path $root ([string]$artifact.RelativePath)
        $extension = [System.IO.Path]::GetExtension($path).ToLowerInvariant()
        $payload = $null
        $parseStatus = 'MetadataOnly'
        switch ($extension) {
            '.json' {
                $payload = Read-SsasHealthJson -Path $path
                $parseStatus = 'Parsed'
            }
            '.csv' {
                $payload = @(Import-Csv -LiteralPath $path -ErrorAction Stop)
                $parseStatus = 'Parsed'
            }
            '.xml' {
                $xml = [System.Xml.XmlDocument]::new()
                $xml.XmlResolver = $null
                $settings = [System.Xml.XmlReaderSettings]::new()
                $settings.DtdProcessing = [System.Xml.DtdProcessing]::Prohibit
                $settings.XmlResolver = $null
                $reader = [System.Xml.XmlReader]::Create($path, $settings)
                try {
                    $xml.Load($reader)
                }
                finally {
                    $reader.Dispose()
                }
                if ([string]$artifact.RelativePath -match '^runs/[^/]+/[^/]+/ssas/dmv/catalog-[0-9a-f]{16}/TMSCHEMA_(MODEL|TABLES|MEASURES|PARTITIONS|RELATIONSHIPS)\.xml$') {
                    $payload = @(ConvertFrom-SsasHealthXmlRow -Xml $xml.OuterXml)
                }
                else {
                    $payload = $xml.OuterXml
                }
                $parseStatus = 'Parsed'
            }
        }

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
            ParseStatus      = $parseStatus
            Payload          = $payload
        }
    }

    $canonical = [ordered]@{
        SchemaVersion = '1.0.0'
        RunId         = [string]$manifest.RunId
        Evidence      = @($records)
    }
    $outPath = Join-Path $root 'normalized/1.0.0/canonical-evidence.json'
    Write-SsasHealthJson -InputObject $canonical -Path $outPath
    $modelInventory = ConvertTo-SsasHealthModelInventory -RunId ([string]$manifest.RunId) -Evidence @($records)
    $modelInventoryPath = Join-Path $root 'normalized/1.0.0/model-inventory.json'
    Write-SsasHealthJson -InputObject $modelInventory -Path $modelInventoryPath
    [pscustomobject]@{
        Status        = 'Succeeded'
        SchemaVersion = $canonical.SchemaVersion
        RunId         = $canonical.RunId
        EvidenceCount = @($records).Count
        OutputPath    = $outPath
        ModelInventoryPath = $modelInventoryPath
    }
}
