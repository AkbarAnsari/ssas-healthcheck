function Get-SsasHealthModelArtifactRow {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $PackageRoot,
        [Parameter(Mandatory)]
        [object] $Artifact
    )

    if ([string]$Artifact.Status -cne 'Succeeded') {
        return @()
    }

    $relativePath = [string]$Artifact.RelativePath
    $hasPayload = if ($Artifact -is [System.Collections.IDictionary]) {
        $Artifact.Contains('Payload')
    }
    else {
        $null -ne $Artifact.PSObject.Properties['Payload']
    }
    if ($hasPayload) {
        $payload = Get-SsasHealthModelRowField -Row $Artifact -Name 'Payload'
    }
    else {
        $root = Get-SsasHealthFullPath -Path $PackageRoot
        $fullPath = Get-SsasHealthFullPath -Path (Join-Path $root $relativePath)
        $relative = [System.IO.Path]::GetRelativePath($root, $fullPath)
        if ([System.IO.Path]::IsPathRooted($relative) -or $relative -eq '..' -or
            $relative.StartsWith("..$([System.IO.Path]::DirectorySeparatorChar)", [System.StringComparison]::Ordinal)) {
            throw [System.IO.InvalidDataException]::new('Model readiness evidence path escapes the package root.')
        }
        $file = Get-Item -LiteralPath $fullPath -ErrorAction Stop
        if ($file -isnot [System.IO.FileInfo] -or $file.Attributes -band [System.IO.FileAttributes]::ReparsePoint -or
            [string]::IsNullOrWhiteSpace([string](Get-SsasHealthModelRowField -Row $Artifact -Name 'Sha256')) -or
            (Get-SsasHealthSha256 -Path $fullPath) -cne [string](Get-SsasHealthModelRowField -Row $Artifact -Name 'Sha256')) {
            throw [System.IO.InvalidDataException]::new('Model readiness evidence is missing, linked, or has an invalid hash.')
        }
        $parsed = Get-SsasHealthCanonicalArtifactPayload -Path $fullPath -RelativePath $relativePath
        if ([string]$parsed.ParseStatus -cne 'Parsed') {
            throw [System.IO.InvalidDataException]::new('Model readiness evidence could not be parsed.')
        }
        $payload = $parsed.Payload
    }

    if ($relativePath -match '/DISCOVER_PROPERTIES\.xml$' -and $payload -is [string]) {
        return @(ConvertFrom-SsasHealthXmlRow -Xml $payload)
    }
    @($payload)
}

function Get-SsasHealthModelCapabilityAssessment {
    <#
    .SYNOPSIS
    Determines whether model metadata is supported from verified SSAS properties and DMV evidence.
    .DESCRIPTION
    Reports unsupported models without attempting ASSL, TOM, or ADOMD collection. Unknown
    mode or compatibility values remain unknown; they are never inferred from missing evidence.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $PackageRoot,
        [Parameter(Mandatory)]
        [object] $Server,
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [object[]] $Artifacts
    )

    $serverId = [string]$Server.ServerId
    $runId = [string](Read-SsasHealthJson -Path (Join-Path (Get-SsasHealthFullPath -Path $PackageRoot) 'package.json')).RunId
    if ([string]::IsNullOrWhiteSpace($serverId) -or [string]::IsNullOrWhiteSpace($runId)) {
        throw [System.IO.InvalidDataException]::new('Model capability assessment requires a valid server and package identity.')
    }
    $serverPathPrefix = "runs/$runId/$serverId/ssas/dmv/"
    foreach ($artifact in $Artifacts) {
        if ([string]$artifact.ServerId -cne $serverId -or
            -not ([string]$artifact.RelativePath).StartsWith("runs/$runId/$serverId/", [System.StringComparison]::Ordinal)) {
            throw [System.IO.InvalidDataException]::new('Model capability assessment received evidence from another server or run.')
        }
    }

    $propertyArtifacts = @($Artifacts | Where-Object {
        [string]$_.RelativePath -ceq ($serverPathPrefix + 'DISCOVER_PROPERTIES.xml')
    })
    if ($propertyArtifacts.Count -gt 1) {
        throw [System.IO.InvalidDataException]::new('Model capability assessment found duplicate SSAS properties evidence.')
    }
    $serverMode = $null
    $evidenceIds = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    if ($propertyArtifacts.Count -eq 1 -and [string]$propertyArtifacts[0].Status -ceq 'Succeeded') {
        $null = $evidenceIds.Add([string]$propertyArtifacts[0].EvidenceId)
        $propertyRows = @(Get-SsasHealthModelArtifactRow -PackageRoot $PackageRoot -Artifact $propertyArtifacts[0])
        $modeValues = @(
            foreach ($row in $propertyRows) {
                if ([string](Get-SsasHealthModelRowField -Row $row -Name 'PropertyName') -ceq 'ServerMode') {
                    switch -Regex ([string](Get-SsasHealthModelRowField -Row $row -Name 'Value')) {
                        '^(?i:TABULAR)$' { 'Tabular'; break }
                        '^(?i:MULTIDIMENSIONAL)$' { 'Multidimensional'; break }
                    }
                }
            }
        )
        $distinctModes = @($modeValues | Sort-Object -Unique)
        if ($distinctModes.Count -gt 1) {
            throw [System.IO.InvalidDataException]::new('SSAS properties contain conflicting server modes.')
        }
        if ($distinctModes.Count -eq 1) {
            $serverMode = [string]$distinctModes[0]
        }
    }

    $modelRowsetArtifacts = @($Artifacts | Where-Object {
        [string]$_.RelativePath -match ('^' + [regex]::Escape($serverPathPrefix) + 'catalog-[0-9]{4,6}/TMSCHEMA_[A-Z_]+\.xml$')
    })
    $successfulModelRowsets = @($modelRowsetArtifacts | Where-Object Status -eq 'Succeeded')
    $failedModelRowsets = @($modelRowsetArtifacts | Where-Object Status -in @('Failed', 'Partial'))
    $compatibilityLevels = [System.Collections.Generic.HashSet[int]]::new()
    foreach ($artifact in @($modelRowsetArtifacts | Where-Object {
        [string]$_.RelativePath -match '/TMSCHEMA_MODEL\.xml$' -and [string]$_.Status -ceq 'Succeeded'
    })) {
        $null = $evidenceIds.Add([string]$artifact.EvidenceId)
        foreach ($row in @(Get-SsasHealthModelArtifactRow -PackageRoot $PackageRoot -Artifact $artifact)) {
            $value = Get-SsasHealthModelRowField -Row $row -Name 'CompatibilityLevel'
            if ($null -eq $value -or [string]::IsNullOrWhiteSpace([string]$value)) {
                continue
            }
            $compatibilityLevel = 0
            if (-not [int]::TryParse(
                    [string]$value,
                    [System.Globalization.NumberStyles]::None,
                    [System.Globalization.CultureInfo]::InvariantCulture,
                    [ref]$compatibilityLevel
                ) -or $compatibilityLevel -lt 0) {
                throw [System.IO.InvalidDataException]::new('TMSCHEMA_MODEL contains an invalid compatibility level.')
            }
            $null = $compatibilityLevels.Add($compatibilityLevel)
        }
    }

    $levels = @($compatibilityLevels | Sort-Object)
    $result = [ordered]@{
        Status = 'Unknown'
        ServerMode = $serverMode
        CompatibilityLevels = $levels
        ReasonCode = $null
        Reason = $null
        EvidenceIds = @($evidenceIds | Sort-Object)
    }
    if ($failedModelRowsets.Count -gt 0) {
        $result.Status = 'Incomplete'
        $result.ReasonCode = 'ModelCollectionFailed'
        $result.Reason = 'One or more model metadata rowsets failed or were incomplete.'
    }
    elseif ($serverMode -eq 'Multidimensional') {
        if ($successfulModelRowsets.Count -gt 0) {
            $result.Status = 'Incomplete'
            $result.ReasonCode = 'ModelMetadataConflict'
            $result.Reason = 'Multidimensional server mode conflicts with successful TMSCHEMA evidence.'
        }
        else {
            $result.Status = 'NotApplicable'
            $result.ReasonCode = 'UnsupportedModelType'
            $result.Reason = 'TMSCHEMA model metadata is not supported for Multidimensional models.'
        }
    }
    elseif ($levels.Count -gt 0) {
        $legacyLevels = @($levels | Where-Object { $_ -lt 1200 })
        if ($legacyLevels.Count -eq $levels.Count) {
            $result.Status = 'NotApplicable'
            $result.ReasonCode = 'UnsupportedCompatibilityLevel'
            $result.Reason = 'TMSCHEMA model metadata requires Tabular compatibility level 1200 or later.'
        }
        elseif ($legacyLevels.Count -gt 0) {
            $result.Status = 'Incomplete'
            $result.ReasonCode = 'MixedCompatibilityLevels'
            $result.Reason = 'The server contains models both below and at or above compatibility level 1200.'
        }
        else {
            $result.Status = 'Supported'
        }
    }
    elseif ($serverMode -eq 'Tabular') {
        $result.Status = 'Incomplete'
        $result.ReasonCode = 'ModelCompatibilityUnknown'
        $result.Reason = 'Tabular compatibility level was not available; legacy model support is not assumed.'
    }

    [pscustomobject]$result
}
