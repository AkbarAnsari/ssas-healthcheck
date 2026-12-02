function Get-SsasHealthEstateServerArtifactSnapshot {
    # Capture sorted path/size/hash state for one server only; reject linked evidence.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $PackageRoot,
        [Parameter(Mandatory)]
        [string] $RunId,
        [Parameter(Mandatory)]
        [string] $ServerId
    )

    $serverPath = Join-Path $PackageRoot "runs/$RunId/$ServerId"
    foreach ($candidatePath in @(
            (Join-Path $PackageRoot 'runs'),
            (Join-Path $PackageRoot "runs/$RunId"),
            $serverPath
        )) {
        if (Test-Path -LiteralPath $candidatePath) {
            $candidate = Get-Item -LiteralPath $candidatePath -ErrorAction Stop
            if ($candidate -isnot [System.IO.DirectoryInfo]) {
                throw [System.IO.InvalidDataException]::new("Server evidence path is not a directory: $candidatePath")
            }
            if ($candidate.Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
                throw [System.IO.InvalidDataException]::new("Server evidence path is a reparse point: $candidatePath")
            }
        }
    }
    if (-not (Test-Path -LiteralPath $serverPath -PathType Container)) {
        return @()
    }
    $linkedDirectory = Get-ChildItem -LiteralPath $serverPath -Directory -Recurse -Force -ErrorAction Stop |
        Where-Object { $_.Attributes -band [System.IO.FileAttributes]::ReparsePoint } |
        Select-Object -First 1
    $linkedFile = Get-ChildItem -LiteralPath $serverPath -File -Recurse -Force -ErrorAction Stop |
        Where-Object { $_.Attributes -band [System.IO.FileAttributes]::ReparsePoint } |
        Select-Object -First 1
    if ($linkedDirectory -or $linkedFile) {
        $path = if ($linkedDirectory) { $linkedDirectory.FullName } else { $linkedFile.FullName }
        throw [System.IO.InvalidDataException]::new("Server evidence contains a reparse point: $path")
    }

    $files = Get-ChildItem -LiteralPath $serverPath -File -Recurse -Force -ErrorAction Stop |
        Sort-Object { Get-SsasHealthRelativePath -Root $PackageRoot -Path $_.FullName }
    @($files | ForEach-Object {
            [ordered]@{
                RelativePath = Get-SsasHealthRelativePath -Root $PackageRoot -Path $_.FullName
                Sha256 = Get-SsasHealthSha256 -Path $_.FullName
                SizeBytes = [long]$_.Length
            }
        })
}

function Assert-SsasHealthEstateServerArtifactSnapshot {
    # Refuse resume/retry when any recorded server artifact has been added, removed, or changed.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $PackageRoot,
        [Parameter(Mandatory)]
        [string] $RunId,
        [Parameter(Mandatory)]
        [string] $ServerId,
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [object[]] $ExpectedArtifacts
    )

    $actualArtifacts = @(Get-SsasHealthEstateServerArtifactSnapshot -PackageRoot $PackageRoot -RunId $RunId -ServerId $ServerId)
    if ($actualArtifacts.Count -ne $ExpectedArtifacts.Count) {
        throw [System.IO.InvalidDataException]::new("Resume artifact count changed for server '$ServerId'.")
    }
    for ($index = 0; $index -lt $actualArtifacts.Count; $index++) {
        $expected = $ExpectedArtifacts[$index]
        $actual = $actualArtifacts[$index]
        if ([string]$actual.RelativePath -cne [string]$expected.RelativePath -or
            [string]$actual.Sha256 -cne [string]$expected.Sha256 -or
            [long]$actual.SizeBytes -ne [long]$expected.SizeBytes) {
            throw [System.IO.InvalidDataException]::new("Resume artifact changed for server '$ServerId': $($actual.RelativePath)")
        }
    }
}

function Write-SsasHealthEstateResumeState {
    # Validate a temporary checkpoint before atomic replacement; raw evidence is not rewritten.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [System.Collections.IDictionary] $State,
        [Parameter(Mandatory)]
        [string] $PackageRoot
    )

    $State.UpdatedAtUtc = [DateTime]::UtcNow.ToString('o')
    $statePath = Join-Path $PackageRoot 'logs/estate-state.json'
    $schemaPath = Join-Path $PSScriptRoot '../../../schemas/raw/estate-run-state.schema.json'
    $temporaryPath = "$statePath.$([guid]::NewGuid().ToString('N')).tmp"
    try {
        Write-SsasHealthJson -InputObject $State -Path $temporaryPath
        if (-not (Test-Json -LiteralPath $temporaryPath -SchemaFile $schemaPath -ErrorAction Stop)) {
            throw [System.IO.InvalidDataException]::new('Estate resume state does not match its schema.')
        }
        [System.IO.File]::Move($temporaryPath, $statePath, $true)
    }
    finally {
        if (Test-Path -LiteralPath $temporaryPath -PathType Leaf) {
            Remove-Item -LiteralPath $temporaryPath -Force -ErrorAction Stop
        }
    }
}

function Remove-SsasHealthEstateManifestSeal {
    <#
    .SYNOPSIS
    Reopens package metadata for an already-approved verified estate retry.
    .DESCRIPTION
    The estate caller verifies the old seal and server snapshots first.
    Only package metadata/manifest are replaced here; this is not raw-data repair.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)]
        [string] $PackageRoot
    )

    $packagePath = Join-Path $PackageRoot 'package.json'
    $manifestPath = Join-Path $PackageRoot 'manifest.json'
    $logsPath = Join-Path $PackageRoot 'logs'
    if (-not (Test-Path -LiteralPath $logsPath -PathType Container) -or
        (Get-Item -LiteralPath $logsPath -ErrorAction Stop).Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
        throw [System.IO.InvalidDataException]::new('Estate logs path cannot be missing or a reparse point while reopening the manifest.')
    }
    foreach ($path in @($packagePath, $manifestPath)) {
        if (Test-Path -LiteralPath $path) {
            $item = Get-Item -LiteralPath $path -ErrorAction Stop
            if ($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
                throw [System.IO.InvalidDataException]::new('Cannot reopen an estate package containing a reparse-point manifest or metadata file.')
            }
        }
    }

    $package = Read-SsasHealthJson -Path $packagePath
    if (-not (Test-Path -LiteralPath $manifestPath) -and -not $package.ContainsKey('ManifestSha256')) {
        return $true
    }
    if (-not $PSCmdlet.ShouldProcess($PackageRoot, 'Remove the manifest seal before retrying estate collection')) {
        return $false
    }

    $unsealedPackage = [ordered]@{}
    foreach ($key in $package.Keys) {
        if ([string]$key -cne 'ManifestSha256') {
            $unsealedPackage[[string]$key] = $package[$key]
        }
    }

    $temporaryPath = Join-Path (Join-Path $PackageRoot 'logs') ".estate-package-$([guid]::NewGuid().ToString('N')).tmp"
    try {
        Write-SsasHealthJson -InputObject $unsealedPackage -Path $temporaryPath
        $stagingSchemaPath = Join-Path $PSScriptRoot '../../../schemas/raw/estate-staging-package.schema.json'
        if (-not (Test-Json -LiteralPath $temporaryPath -SchemaFile $stagingSchemaPath -ErrorAction Stop)) {
            throw [System.IO.InvalidDataException]::new('Unsealed estate package metadata does not match its schema.')
        }
        [System.IO.File]::Move($temporaryPath, $packagePath, $true)
        if (Test-Path -LiteralPath $manifestPath) {
            Remove-Item -LiteralPath $manifestPath -Force -ErrorAction Stop
        }
        return $true
    }
    finally {
        if (Test-Path -LiteralPath $temporaryPath -PathType Leaf) {
            Remove-Item -LiteralPath $temporaryPath -Force -ErrorAction Stop
        }
    }
}
