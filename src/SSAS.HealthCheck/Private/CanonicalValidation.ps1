function Read-SsasHealthVerifiedCanonicalEvidence {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string] $CanonicalPath
    )

    $canonicalFullPath = Get-SsasHealthFullPath -Path $CanonicalPath
    if (-not (Test-Path -LiteralPath $canonicalFullPath -PathType Leaf)) {
        throw [System.IO.FileNotFoundException]::new("Canonical evidence file is missing: $canonicalFullPath")
    }
    if ((Get-Item -LiteralPath $canonicalFullPath -ErrorAction Stop).Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
        throw [System.IO.InvalidDataException]::new('Canonical evidence cannot be a symbolic link or reparse point.')
    }
    if ([System.IO.Path]::GetFileName($canonicalFullPath) -cne 'canonical-evidence.json') {
        throw [System.IO.InvalidDataException]::new('CanonicalPath must name canonical-evidence.json inside a versioned package.')
    }
    $versionRoot = Split-Path -Parent $canonicalFullPath
    $normalizedRoot = Split-Path -Parent $versionRoot
    $packageRoot = Split-Path -Parent $normalizedRoot
    if ([System.IO.Path]::GetFileName($versionRoot) -cne '1.0.0' -or
        [System.IO.Path]::GetFileName($normalizedRoot) -cne 'normalized') {
        throw [System.IO.InvalidDataException]::new('CanonicalPath must be under normalized/1.0.0.')
    }

    $import = Import-SsasHealthOfflineEvidence -PackageRoot $packageRoot
    $canonicalSchemaPath = Join-Path $PSScriptRoot '../../../schemas/canonical/canonical-evidence.schema.json'
    try {
        $schemaValid = Test-Json -LiteralPath $canonicalFullPath -SchemaFile $canonicalSchemaPath -ErrorAction Stop
    }
    catch {
        throw [System.IO.InvalidDataException]::new('Canonical evidence does not match its schema.', $_.Exception)
    }
    if (-not $schemaValid) {
        throw [System.IO.InvalidDataException]::new('Canonical evidence does not match its schema.')
    }

    $canonical = Read-SsasHealthJson -Path $canonicalFullPath
    $manifest = Read-SsasHealthJson -Path (Join-Path $packageRoot 'manifest.json')
    if ([string]$canonical.RunId -cne [string]$manifest.RunId -or
        [string]$canonical.RunId -cne [string]$import.RunId -or
        @($canonical.Evidence).Count -ne @($manifest.Artifacts).Count) {
        throw [System.IO.InvalidDataException]::new('Canonical evidence does not match the verified package identity or artifact count.')
    }

    $inventory = @(Read-SsasHealthInventory -Path (Join-Path $packageRoot 'inventory.csv'))
    $inventoryByServer = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($server in $inventory) {
        $inventoryByServer.Add([string]$server.ServerId, $server)
    }
    $manifestByEvidenceId = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::Ordinal)
    foreach ($artifact in @($manifest.Artifacts)) {
        $manifestByEvidenceId.Add([string]$artifact.EvidenceId, $artifact)
    }
    $evidenceById = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::Ordinal)
    $evidenceByServer = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($server in $inventory) {
        $evidenceByServer.Add([string]$server.ServerId, [System.Collections.Generic.List[object]]::new())
    }
    foreach ($record in @($canonical.Evidence)) {
        $artifact = $null
        if (-not $manifestByEvidenceId.TryGetValue([string]$record.EvidenceId, [ref]$artifact) -or
            [string]$record.RunId -cne [string]$manifest.RunId -or
            [string]$record.SourceSha256 -cne [string]$artifact.Sha256 -or
            [string]$record.RelativePath -cne [string]$artifact.RelativePath -or
            [string]$record.ServerId -cne [string]$artifact.ServerId -or
            [string]$record.InstanceId -cne [string]$artifact.InstanceId -or
            [string]$record.Status -cne [string]$artifact.Status -or
            [string]$record.Kind -cne [string]$artifact.Kind) {
            throw [System.IO.InvalidDataException]::new("Canonical evidence source does not match its verified manifest entry: $($record.EvidenceId)")
        }
        if (-not $evidenceById.TryAdd([string]$record.EvidenceId, $record)) {
            throw [System.IO.InvalidDataException]::new("Canonical evidence contains a duplicate EvidenceId: $($record.EvidenceId)")
        }
        if (-not [string]::IsNullOrWhiteSpace([string]$record.ServerId)) {
            $serverEvidence = $null
            if (-not $evidenceByServer.TryGetValue([string]$record.ServerId, [ref]$serverEvidence)) {
                throw [System.IO.InvalidDataException]::new("Canonical evidence references an unknown inventory server: $($record.ServerId)")
            }
            $serverEvidence.Add($record)
        }
    }

    [pscustomobject]@{
        PackageRoot = $packageRoot
        Canonical = $canonical
        Manifest = $manifest
        Inventory = $inventory
        EvidenceById = $evidenceById
        EvidenceByServer = $evidenceByServer
    }
}
