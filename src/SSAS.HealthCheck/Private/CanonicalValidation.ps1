function Get-SsasHealthCanonicalArtifactPayload {
    <#
    .SYNOPSIS
    Parses a previously verified artifact without modifying or executing it.
    .DESCRIPTION
    Callers verify path, hash, privacy, and schema first. Returns payload and
    parse status; XML resolution is disabled and malformed input throws.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Path,
        [Parameter(Mandatory)]
        [string] $RelativePath
    )

    $extension = [System.IO.Path]::GetExtension($Path).ToLowerInvariant()
    $payload = $null
    $parseStatus = 'MetadataOnly'
    switch ($extension) {
        '.json' {
            $payload = Read-SsasHealthJson -Path $Path
            $parseStatus = 'Parsed'
        }
        '.csv' {
            $payload = @(Import-Csv -LiteralPath $Path -ErrorAction Stop)
            $parseStatus = 'Parsed'
        }
        '.xml' {
            $xml = [System.Xml.XmlDocument]::new()
            $xml.XmlResolver = $null
            $settings = [System.Xml.XmlReaderSettings]::new()
            $settings.DtdProcessing = [System.Xml.DtdProcessing]::Prohibit
            $settings.XmlResolver = $null
            $reader = [System.Xml.XmlReader]::Create($Path, $settings)
            try {
                $xml.Load($reader)
            }
            finally {
                $reader.Dispose()
            }
            if ($RelativePath -match '^runs/[^/]+/[^/]+/ssas/dmv/catalog-[0-9]{4,6}/TMSCHEMA_(MODEL|TABLES|MEASURES|PARTITIONS|RELATIONSHIPS)\.xml$') {
                $payload = @(ConvertFrom-SsasHealthXmlRow -Xml $xml.OuterXml)
            }
            else {
                $payload = $xml.OuterXml
            }
            $parseStatus = 'Parsed'
        }
    }

    [pscustomobject]@{
        Payload = $payload
        ParseStatus = $parseStatus
    }
}

function Test-SsasHealthCanonicalValueEqual {
    # Compare parsed values structurally, preserving array order and JSON numeric equivalence.
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Expected,
        [AllowNull()]
        [object] $Actual
    )

    # Canonical payloads are derived data, so compare them recursively with payloads rebuilt from verified raw evidence.
    if ($null -eq $Expected -or $null -eq $Actual) {
        return $null -eq $Expected -and $null -eq $Actual
    }

    $expectedIsObject = $Expected -is [System.Collections.IDictionary] -or
        $Expected -is [System.Management.Automation.PSCustomObject]
    $actualIsObject = $Actual -is [System.Collections.IDictionary] -or
        $Actual -is [System.Management.Automation.PSCustomObject]
    if ($expectedIsObject -or $actualIsObject) {
        if (-not ($expectedIsObject -and $actualIsObject)) {
            return $false
        }
        $expectedKeys = if ($Expected -is [System.Collections.IDictionary]) {
            @($Expected.Keys | ForEach-Object { [string]$_ })
        }
        else {
            @($Expected.PSObject.Properties.Name)
        }
        $actualKeys = if ($Actual -is [System.Collections.IDictionary]) {
            @($Actual.Keys | ForEach-Object { [string]$_ })
        }
        else {
            @($Actual.PSObject.Properties.Name)
        }
        if ($expectedKeys.Count -ne $actualKeys.Count) {
            return $false
        }
        if ($expectedKeys.Count -gt 0 -and
            (Compare-Object -ReferenceObject $expectedKeys -DifferenceObject $actualKeys -CaseSensitive)) {
            return $false
        }
        foreach ($key in $expectedKeys) {
            $expectedValue = if ($Expected -is [System.Collections.IDictionary]) {
                $Expected[$key]
            }
            else {
                $Expected.PSObject.Properties[$key].Value
            }
            $actualValue = if ($Actual -is [System.Collections.IDictionary]) {
                $Actual[$key]
            }
            else {
                $Actual.PSObject.Properties[$key].Value
            }
            if (-not (Test-SsasHealthCanonicalValueEqual -Expected $expectedValue -Actual $actualValue)) {
                return $false
            }
        }
        return $true
    }

    $expectedIsSequence = $Expected -is [System.Collections.IEnumerable] -and $Expected -isnot [string]
    $actualIsSequence = $Actual -is [System.Collections.IEnumerable] -and $Actual -isnot [string]
    if ($expectedIsSequence -or $actualIsSequence) {
        if (-not ($expectedIsSequence -and $actualIsSequence)) {
            return $false
        }
        $expectedItems = @($Expected)
        $actualItems = @($Actual)
        if ($expectedItems.Count -ne $actualItems.Count) {
            return $false
        }
        for ($index = 0; $index -lt $expectedItems.Count; $index++) {
            if (-not (Test-SsasHealthCanonicalValueEqual -Expected $expectedItems[$index] -Actual $actualItems[$index])) {
                return $false
            }
        }
        return $true
    }

    $expectedIsNumber = $Expected -is [byte] -or $Expected -is [sbyte] -or
        $Expected -is [short] -or $Expected -is [ushort] -or
        $Expected -is [int] -or $Expected -is [uint] -or
        $Expected -is [long] -or $Expected -is [ulong] -or
        $Expected -is [float] -or $Expected -is [double] -or
        $Expected -is [decimal]
    $actualIsNumber = $Actual -is [byte] -or $Actual -is [sbyte] -or
        $Actual -is [short] -or $Actual -is [ushort] -or
        $Actual -is [int] -or $Actual -is [uint] -or
        $Actual -is [long] -or $Actual -is [ulong] -or
        $Actual -is [float] -or $Actual -is [double] -or
        $Actual -is [decimal]
    if ($expectedIsNumber -or $actualIsNumber) {
        if (-not ($expectedIsNumber -and $actualIsNumber)) {
            return $false
        }
        return [decimal]$Expected -eq [decimal]$Actual
    }

    [object]::Equals($Expected, $Actual)
}

function Read-SsasHealthVerifiedCanonicalEvidence {
    <#
    .SYNOPSIS
    Revalidates canonical payloads and provenance against the sealed raw package.
    .DESCRIPTION
    Rejects edited normalized values, duplicate evidence, or invalid inventory
    associations. Returns verified indexes used by server-partitioned consumers.
    #>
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
        if (-not $manifestByEvidenceId.TryGetValue([string]$record.EvidenceId, [ref]$artifact)) {
            throw [System.IO.InvalidDataException]::new("Canonical evidence source does not match its verified manifest entry: $($record.EvidenceId)")
        }
        if ([string]$record.RunId -cne [string]$manifest.RunId -or
            [string]$record.SourceSha256 -cne [string]$artifact.Sha256 -or
            [string]$record.RelativePath -cne [string]$artifact.RelativePath -or
            [string]$record.ServerId -cne [string]$artifact.ServerId -or
            [string]$record.InstanceId -cne [string]$artifact.InstanceId -or
            [string]$record.Status -cne [string]$artifact.Status -or
            [string]$record.Kind -cne [string]$artifact.Kind) {
            throw [System.IO.InvalidDataException]::new("Canonical evidence source does not match its verified manifest entry: $($record.EvidenceId)")
        }
        foreach ($fieldName in @(
                'CollectedAtUtc', 'FileLastWriteTimeUtc', 'TimestampStatus', 'TimestampSourceField',
                'OriginalTimestamp', 'OriginalTimeZone', 'OriginalUtcOffset', 'CollectorName',
                'CollectionMode'
            )) {
            $manifestValue = $artifact.$fieldName
            $canonicalValue = $record.$fieldName
            if (($null -eq $canonicalValue) -ne ($null -eq $manifestValue) -or
                [string]$canonicalValue -cne [string]$manifestValue) {
                throw [System.IO.InvalidDataException]::new("Canonical evidence field '$fieldName' does not match its verified manifest entry: $($record.EvidenceId)")
            }
        }
        $sourcePath = Join-Path $packageRoot ([string]$artifact.RelativePath)
        $expectedPayload = Get-SsasHealthCanonicalArtifactPayload -Path $sourcePath -RelativePath ([string]$artifact.RelativePath)
        if ([string]$record.ParseStatus -cne [string]$expectedPayload.ParseStatus -or
            -not (Test-SsasHealthCanonicalValueEqual -Expected $record.Payload -Actual $expectedPayload.Payload)) {
            throw [System.IO.InvalidDataException]::new("Canonical evidence payload does not match its verified source file: $($artifact.RelativePath)")
        }
        if (-not $evidenceById.TryAdd([string]$record.EvidenceId, $record)) {
            throw [System.IO.InvalidDataException]::new("Canonical evidence contains a duplicate EvidenceId: $($record.EvidenceId)")
        }
        if (-not [string]::IsNullOrWhiteSpace([string]$record.ServerId)) {
            $serverEvidence = $null
            if (-not $evidenceByServer.TryGetValue([string]$record.ServerId, [ref]$serverEvidence)) {
                throw [System.IO.InvalidDataException]::new("Canonical evidence references an unknown inventory server: $($record.ServerId)")
            }
            $inventoryServer = $null
            if (-not $inventoryByServer.TryGetValue([string]$record.ServerId, [ref]$inventoryServer) -or
                [string]$record.InstanceId -cne [string]$inventoryServer.InstanceId) {
                throw [System.IO.InvalidDataException]::new("Canonical evidence instance provenance does not match its inventory server: $($record.EvidenceId)")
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
