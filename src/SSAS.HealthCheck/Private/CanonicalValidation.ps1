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
        [string] $RelativePath,
        [string] $EvidenceId
    )

    $extension = [System.IO.Path]::GetExtension($Path).ToLowerInvariant()
    $payload = $null
    $parseStatus = 'MetadataOnly'
    switch ($extension) {
        '.json' {
            $payload = Read-SsasHealthJson -Path $Path
            if ($RelativePath -cmatch '^runs/[^/]+/[^/]+/deepdive/dmv-snapshots-[0-9a-f]{32}\.json$') {
                if ([string]::IsNullOrWhiteSpace($EvidenceId)) {
                    throw [System.IO.InvalidDataException]::new('DMV snapshot normalization requires a verified evidence ID.')
                }
                $payload.Snapshots = @(foreach ($sample in $payload.Samples) {
                        [ordered]@{
                            SnapshotId = "$EvidenceId-$($sample.SampleIndex)"
                            EvidenceIds = @($EvidenceId)
                            RunId = $payload.RunId
                            ServerId = $payload.ServerId
                            InstanceId = $payload.InstanceId
                            CaptureId = $payload.CaptureId
                            ParentCaptureId = $payload.ParentCaptureId
                            SampleIndex = $sample.SampleIndex
                            CapturedAtUtc = $sample.TimestampUtc
                            ElapsedMilliseconds = $sample.ElapsedMilliseconds
                            Rowsets = $sample.Rowsets
                        }
                    })
                $null = $payload.Remove('Samples')
            }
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

    if ($Expected.GetType() -eq $Actual.GetType()) {
        if (($Expected -is [double] -or $Expected -is [float]) -and -not [double]::IsFinite($Expected)) {
            return $false
        }
        return [object]::Equals($Expected, $Actual)
    }

    $expectedIsNumber = $Expected -is [byte] -or $Expected -is [sbyte] -or
        $Expected -is [short] -or $Expected -is [ushort] -or
        $Expected -is [int] -or $Expected -is [uint] -or
        $Expected -is [long] -or $Expected -is [ulong] -or
        $Expected -is [float] -or $Expected -is [double] -or
        $Expected -is [decimal] -or $Expected -is [bigint]
    $actualIsNumber = $Actual -is [byte] -or $Actual -is [sbyte] -or
        $Actual -is [short] -or $Actual -is [ushort] -or
        $Actual -is [int] -or $Actual -is [uint] -or
        $Actual -is [long] -or $Actual -is [ulong] -or
        $Actual -is [float] -or $Actual -is [double] -or
        $Actual -is [decimal] -or $Actual -is [bigint]
    if ($expectedIsNumber -or $actualIsNumber) {
        if (-not ($expectedIsNumber -and $actualIsNumber)) {
            return $false
        }
        return Test-SsasHealthCanonicalNumberEqual -Expected $Expected -Actual $Actual
    }

    [object]::Equals($Expected, $Actual)
}

function Test-SsasHealthCanonicalNumberEqual {
    param([object] $Expected, [object] $Actual)

    $expectedFloating = $Expected -is [double] -or $Expected -is [float]
    $actualFloating = $Actual -is [double] -or $Actual -is [float]
    if ($expectedFloating -and $actualFloating) {
        return [double]::IsFinite($Expected) -and [double]$Expected -eq [double]$Actual
    }

    if ($expectedFloating -or $actualFloating) {
        $floating = if ($expectedFloating) { $Expected } else { $Actual }
        $other = if ($expectedFloating) { $Actual } else { $Expected }
        if (-not [double]::IsFinite($floating)) { return $false }
        if ($other -is [decimal]) {
            # Compare the float's round-trip JSON value without rounding it to 15 decimal digits.
            $culture = [System.Globalization.CultureInfo]::InvariantCulture
            $roundTrip = $floating.ToString('R', $culture)
            $parsed = [decimal]0
            return [decimal]::TryParse($roundTrip, [System.Globalization.NumberStyles]::Float, $culture, [ref]$parsed) -and
                $parsed -eq $other -and
                [double]::Parse($parsed.ToString('G29', $culture), $culture) -eq
                [double]::Parse($roundTrip, $culture)
        }
        return [double]::IsInteger($floating) -and [bigint]::new([double]$floating) -eq [bigint]$other
    }

    if (($Expected -is [decimal] -and [decimal]::Truncate($Expected) -ne $Expected) -or
        ($Actual -is [decimal] -and [decimal]::Truncate($Actual) -ne $Actual)) {
        return $false
    }
    [bigint]$Expected -eq [bigint]$Actual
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
        $expectedPayload = Get-SsasHealthCanonicalArtifactPayload -Path $sourcePath `
            -RelativePath ([string]$artifact.RelativePath) -EvidenceId ([string]$artifact.EvidenceId)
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

function Read-SsasHealthVerifiedCanonicalEntitySet {
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string] $Path)

    $fullPath = Get-SsasHealthFullPath -Path $Path
    if ([IO.Path]::GetFileName($fullPath) -cne 'canonical-entities.json' -or
        [IO.Path]::GetFileName([IO.Path]::GetDirectoryName($fullPath)) -cne '2.0.0') {
        throw [IO.InvalidDataException]::new('Canonical entity path must be normalized/2.0.0/canonical-entities.json.')
    }


    $schema = Join-Path $PSScriptRoot '../../../schemas/canonical/canonical-entities-v2.schema.json'
    if (-not (Test-Json -LiteralPath $fullPath -SchemaFile $schema -ErrorAction Stop)) {
        throw [IO.InvalidDataException]::new('Canonical entity set does not match schema 2.0.0.')
    }
    $normalized = Split-Path -Parent (Split-Path -Parent $fullPath)
    $v1Path = Join-Path $normalized '1.0.0/canonical-evidence.json'
    $verified = Read-SsasHealthVerifiedCanonicalEvidence -CanonicalPath $v1Path
    $expected = ConvertTo-SsasHealthCanonicalEntitySet -CanonicalEvidence $verified.Canonical -Manifest $verified.Manifest
    $actual = Read-SsasHealthJson -Path $fullPath
    $expected.GeneratedAtUtc = $actual.GeneratedAtUtc
    if (-not (Test-SsasHealthCanonicalValueEqual -Expected $expected -Actual $actual)) {
        throw [IO.InvalidDataException]::new('Canonical entity set does not match its verified source evidence.')
    }
    [pscustomobject]@{ EntitySet = $actual; VerifiedEvidence = $verified }
}

function Assert-SsasHealthEvidenceSizeBound {
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string] $Path, [Parameter(Mandatory)] [long] $MaximumBytes)

    $usedBytes = [long]((Get-ChildItem -LiteralPath $Path -File -Recurse -Force -ErrorAction Stop |
        Measure-Object -Property Length -Sum).Sum ?? 0)
    if ($usedBytes -gt $MaximumBytes) {
        throw [IO.InvalidDataException]::new("Offline evidence output exceeds the $MaximumBytes byte bound.")
    }
    $usedBytes
}
