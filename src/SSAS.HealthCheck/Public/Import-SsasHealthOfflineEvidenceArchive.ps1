function Import-SsasHealthOfflineEvidenceArchive {
    <#
    .SYNOPSIS
    Safely stages and verifies an offline evidence package from a ZIP archive.

    .DESCRIPTION
    Validates archive paths and declared resource sizes before extracting
    regular files into a unique quarantine directory. It then verifies the
    extracted package with Import-SsasHealthOfflineEvidence. Failed imports remain
    isolated in quarantine and are never executed.

    .OUTPUTS
    PSCustomObject with quarantine status and, on success, the verified PackageRoot.

    .NOTES
    Writes a new quarantine tree and sidecar, never modifies the source ZIP.
    Rejected content is retained for review; a failed import must not be assessed.

    .PARAMETER ArchivePath
    Path to a ZIP archive containing one evidence package at its root.

    .PARAMETER QuarantineRoot
    Existing or new directory used to isolate extracted packages.

    .PARAMETER OperationalOutputRoot
    Optional access-controlled directory outside the quarantine that receives execution tracking.

    .PARAMETER TrackingScope
    Execution scope supplied by a parent operation; omit when invoking the command directly.

    .EXAMPLE
    Import-SsasHealthOfflineEvidenceArchive -ArchivePath .\EvidencePack.zip -QuarantineRoot .\quarantine -WhatIf
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Low')]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string] $ArchivePath,
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string] $QuarantineRoot,
        [string] $OperationalOutputRoot,
        [object] $TrackingScope
    )

    $tracked = Invoke-SsasHealthTrackedCommand -Command $MyInvocation.MyCommand -BoundParameters $PSBoundParameters -Specification @{
        OperationCode = 'Package.ImportArchive'
        Name = 'Extract and verify archive'
        Placement = 'PackageImport'
        EvidenceRootParameter = 'QuarantineRoot'
    }
    if ($tracked.Handled) { return $tracked.Output }
    $operation = Get-SsasHealthExecutionSelf -Scope $TrackingScope -Command $MyInvocation.MyCommand

    $maxArchiveBytes = 1GB
    $maxEntryBytes = 256MB
    $maxExpandedBytes = 1GB
    $maxEntryCount = 10000
    $maxCompressionRatio = 1000

    $archiveFullPath = Get-SsasHealthFullPath -Path $ArchivePath
    if (-not (Test-Path -LiteralPath $archiveFullPath -PathType Leaf)) {
        throw [System.IO.FileNotFoundException]::new("Evidence archive does not exist: $archiveFullPath")
    }
    $archiveItem = Get-Item -LiteralPath $archiveFullPath -ErrorAction Stop
    if ($archiveItem.Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
        throw [System.IO.InvalidDataException]::new('Evidence archive cannot be a symbolic link or reparse point.')
    }
    if ($archiveItem.Length -le 0 -or $archiveItem.Length -gt $maxArchiveBytes) {
        throw [System.IO.InvalidDataException]::new('Evidence archive size is empty or exceeds the 1 GiB limit.')
    }
    $signatureStream = [System.IO.File]::OpenRead($archiveFullPath)
    try {
        $signature = [byte[]]::new(4)
        if ($signatureStream.Read($signature, 0, $signature.Length) -ne $signature.Length -or
            [System.BitConverter]::ToUInt32($signature, 0) -ne 0x04034b50) {
            throw [System.IO.InvalidDataException]::new('Evidence archive is not a supported ZIP file.')
        }
    }
    finally {
        $signatureStream.Dispose()
    }

    $quarantineFullPath = Get-SsasHealthFullPath -Path $QuarantineRoot
    if (Test-Path -LiteralPath $quarantineFullPath) {
        $quarantineItem = Get-Item -LiteralPath $quarantineFullPath -ErrorAction Stop
        if ($quarantineItem -isnot [System.IO.DirectoryInfo] -or
            $quarantineItem.Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
            throw [System.IO.InvalidDataException]::new('QuarantineRoot must be a regular directory, not a link or file.')
        }
    }
    $archiveHash = Get-SsasHealthSha256 -Path $archiveFullPath
    $stageName = 'quarantine-' + [guid]::NewGuid().ToString('N')
    $stageRoot = Join-Path $quarantineFullPath $stageName
    $packageRoot = Join-Path $stageRoot 'package'

    $archiveStream = [System.IO.File]::Open($archiveFullPath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::Read)
    try {
        $zip = [System.IO.Compression.ZipArchive]::new($archiveStream, [System.IO.Compression.ZipArchiveMode]::Read, $false)
        try {
            if ($zip.Entries.Count -eq 0 -or $zip.Entries.Count -gt $maxEntryCount) {
                throw [System.IO.InvalidDataException]::new('Archive entry count is empty or exceeds the 10,000-entry limit.')
            }

            $entries = [System.Collections.Generic.List[object]]::new()
            $entryKinds = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::OrdinalIgnoreCase)
            $explicitEntries = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
            $declaredExpandedBytes = [long]0
            foreach ($entry in $zip.Entries) {
                $entryName = [string]$entry.FullName
                if ([string]::IsNullOrWhiteSpace($entryName) -or $entryName.Contains([char]0)) {
                    throw [System.IO.InvalidDataException]::new('Archive contains an empty or invalid entry path.')
                }
                $normalizedName = $entryName.Replace('\', '/')
                if ($normalizedName.StartsWith('/') -or $normalizedName -match '^[A-Za-z]:' -or
                    $normalizedName -match '(^|/)\.\.?(/|$)') {
                    throw [System.IO.InvalidDataException]::new('Archive contains an absolute or traversing entry path.')
                }
                $isDirectory = $normalizedName.EndsWith('/')
                $segments = @($normalizedName.Split('/'))
                if ($isDirectory) {
                    $segments = @($segments | Select-Object -SkipLast 1)
                }
                if ($segments.Count -eq 0 -or @($segments | Where-Object {
                            [string]::IsNullOrWhiteSpace($_) -or
                            $_ -match '[<>:"|?*\x00-\x1F]' -or
                            $_ -match '[ .]$' -or
                            $_ -match '(?i)^(CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])(?:\.|$)'
                        }).Count -gt 0) {
                    throw [System.IO.InvalidDataException]::new('Archive contains a path segment that is unsafe on Windows.')
                }
                $relativePath = $segments -join '/'
                $attributes = [int]$entry.ExternalAttributes
                $unixType = ($attributes -shr 16) -band 0xF000
                $dosAttributes = $attributes -band 0xFFFF
                if ($unixType -eq 0xA000 -or
                    ($dosAttributes -band [int][System.IO.FileAttributes]::ReparsePoint) -ne 0 -or
                    ($unixType -ne 0 -and $unixType -notin @(0x8000, 0x4000))) {
                    throw [System.IO.InvalidDataException]::new('Archive contains a link or unsupported filesystem entry.')
                }
                if ($unixType -eq 0x4000) {
                    $isDirectory = $true
                }
                elseif ($unixType -eq 0x8000 -and $isDirectory) {
                    throw [System.IO.InvalidDataException]::new('Archive entry has conflicting file and directory attributes.')
                }

                if (-not $explicitEntries.Add($relativePath)) {
                    throw [System.IO.InvalidDataException]::new('Archive contains duplicate or case-colliding entry paths.')
                }
                for ($index = 1; $index -lt $segments.Count; $index++) {
                    $parentPath = ($segments[0..($index - 1)]) -join '/'
                    if ($entryKinds.ContainsKey($parentPath) -and $entryKinds[$parentPath] -eq 'File') {
                        throw [System.IO.InvalidDataException]::new('Archive contains a file used as a parent directory.')
                    }
                    $entryKinds[$parentPath] = 'Directory'
                }
                if ($isDirectory -and $entryKinds.ContainsKey($relativePath) -and $entryKinds[$relativePath] -eq 'File') {
                    throw [System.IO.InvalidDataException]::new('Archive contains conflicting file and directory paths.')
                }
                if ($isDirectory -and $entry.Length -ne 0) {
                    throw [System.IO.InvalidDataException]::new('Archive directory entry contains file data.')
                }
                if (-not $isDirectory) {
                    if ($entryKinds.ContainsKey($relativePath)) {
                        throw [System.IO.InvalidDataException]::new('Archive contains conflicting file and directory paths.')
                    }
                    if ($entry.Length -gt $maxEntryBytes) {
                        throw [System.IO.InvalidDataException]::new('Archive entry exceeds the 256 MiB per-file limit.')
                    }
                    $declaredExpandedBytes += [long]$entry.Length
                    if ($declaredExpandedBytes -gt $maxExpandedBytes) {
                        throw [System.IO.InvalidDataException]::new('Archive exceeds the 1 GiB expanded-size limit.')
                    }
                    if ($entry.Length -gt 0 -and
                        ($entry.CompressedLength -le 0 -or
                            ([double]$entry.Length / [double]$entry.CompressedLength) -gt $maxCompressionRatio)) {
                        throw [System.IO.InvalidDataException]::new('Archive entry exceeds the permitted compression ratio.')
                    }
                    $entryKinds[$relativePath] = 'File'
                }
                else {
                    $entryKinds[$relativePath] = 'Directory'
                }
                $entries.Add([pscustomobject]@{
                        Entry = $entry
                        RelativePath = $relativePath
                        IsDirectory = $isDirectory
                    })
            }

            if (-not $PSCmdlet.ShouldProcess($archiveFullPath, "Extract and verify evidence in quarantine at $stageRoot")) {
                return [pscustomobject]@{
                    Status = 'NotImported'
                    ArchiveSha256 = $archiveHash
                    QuarantinePath = $null
                    PackageRoot = $null
                    ExecutedContent = $false
                }
            }

            if (-not (Test-Path -LiteralPath $quarantineFullPath -PathType Container)) {
                $null = New-Item -ItemType Directory -Path $quarantineFullPath -Force -ErrorAction Stop
            }
            $null = New-Item -ItemType Directory -Path $packageRoot -ErrorAction Stop
            $copiedBytes = [long]0
            $extractedEntries = 0
            foreach ($record in $entries) {
                Write-SsasHealthExecutionProgress -Operation $operation -Completed $extractedEntries -Total $entries.Count -Unit Entries
                $extractedEntries++
                $targetPath = Join-Path $packageRoot ($record.RelativePath.Replace('/', [System.IO.Path]::DirectorySeparatorChar))
                if ($record.IsDirectory) {
                    $null = New-Item -ItemType Directory -Path $targetPath -Force -ErrorAction Stop
                    continue
                }

                $targetParent = Split-Path -Parent $targetPath
                if (-not (Test-Path -LiteralPath $targetParent -PathType Container)) {
                    $null = New-Item -ItemType Directory -Path $targetParent -Force -ErrorAction Stop
                }
                $inputStream = $record.Entry.Open()
                try {
                    $outputStream = [System.IO.File]::Open(
                        $targetPath,
                        [System.IO.FileMode]::CreateNew,
                        [System.IO.FileAccess]::Write,
                        [System.IO.FileShare]::None
                    )
                    try {
                        $buffer = [byte[]]::new(81920)
                        $entryBytes = [long]0
                        while (($read = $inputStream.Read($buffer, 0, $buffer.Length)) -gt 0) {
                            $entryBytes += $read
                            $copiedBytes += $read
                            if ($entryBytes -gt $maxEntryBytes -or $copiedBytes -gt $maxExpandedBytes) {
                                throw [System.IO.InvalidDataException]::new('Archive expanded beyond its permitted size while extracting.')
                            }
                            $outputStream.Write($buffer, 0, $read)
                        }
                        if ($entryBytes -ne [long]$record.Entry.Length) {
                            throw [System.IO.InvalidDataException]::new('Extracted archive entry size does not match its declared size.')
                        }
                    }
                    finally {
                        $outputStream.Dispose()
                    }
                }
                finally {
                    $inputStream.Dispose()
                }
            }
            Write-SsasHealthExecutionProgress -Operation $operation -Completed $extractedEntries -Total $entries.Count -Unit Entries -Force
        }
        finally {
            $zip.Dispose()
        }
    }
    catch {
        if (Test-Path -LiteralPath $stageRoot -PathType Container) {
            $failureStatus = [ordered]@{
                SchemaVersion = '1.0.0'
                Status = 'Rejected'
                ArchiveFileName = [System.IO.Path]::GetFileName($archiveFullPath)
                ArchiveSha256 = $archiveHash
                VerifiedArtifactCount = 0
                VerifiedAtUtc = $null
                ErrorCode = $_.Exception.GetType().FullName
                RejectedAtUtc = [DateTime]::UtcNow.ToString('o')
                ExecutedContent = $false
            }
            $statusPath = Join-Path $stageRoot 'quarantine-status.json'
            Write-SsasHealthJson -InputObject $failureStatus -Path $statusPath
            $statusSchemaPath = Join-Path $PSScriptRoot '../../../schemas/raw/archive-quarantine-status.schema.json'
            if (-not (Test-Json -LiteralPath $statusPath -SchemaFile $statusSchemaPath -ErrorAction Stop)) {
                throw [System.IO.InvalidDataException]::new('Rejected archive quarantine status does not match its schema.')
            }
            throw [System.IO.InvalidDataException]::new(
                "Archive import failed; extracted content, if any, remains isolated in quarantine at '$stageRoot'.",
                $_.Exception
            )
        }
        throw
    }
    finally {
        $archiveStream.Dispose()
    }

    try {
        $nested = if ($operation) { @{ TrackingScope = $operation } } else { @{} }
        $verification = Import-SsasHealthOfflineEvidence -PackageRoot $packageRoot @nested
        $status = [ordered]@{
            SchemaVersion = '1.0.0'
            Status = 'Verified'
            ArchiveFileName = [System.IO.Path]::GetFileName($archiveFullPath)
            ArchiveSha256 = $archiveHash
            VerifiedArtifactCount = $verification.ArtifactCount
            VerifiedAtUtc = [DateTime]::UtcNow.ToString('o')
            ErrorCode = $null
            ExecutedContent = $false
        }
        Write-SsasHealthJson -InputObject $status -Path (Join-Path $stageRoot 'quarantine-status.json')
        $quarantineStatusSchemaPath = Join-Path $PSScriptRoot '../../../schemas/raw/archive-quarantine-status.schema.json'
        if (-not (Test-Json -LiteralPath (Join-Path $stageRoot 'quarantine-status.json') -SchemaFile $quarantineStatusSchemaPath -ErrorAction Stop)) {
            throw [System.IO.InvalidDataException]::new('Archive quarantine status does not match its schema.')
        }
        [pscustomobject]@{
            Status = 'Succeeded'
            ArchiveSha256 = $archiveHash
            QuarantinePath = $stageRoot
            PackageRoot = $packageRoot
            ArtifactCount = $verification.ArtifactCount
            ExecutedContent = $false
        }
    }
    catch {
        $status = [ordered]@{
            SchemaVersion = '1.0.0'
            Status = 'Rejected'
            ArchiveFileName = [System.IO.Path]::GetFileName($archiveFullPath)
            ArchiveSha256 = $archiveHash
            VerifiedArtifactCount = 0
            VerifiedAtUtc = $null
            ErrorCode = $_.Exception.GetType().FullName
            RejectedAtUtc = [DateTime]::UtcNow.ToString('o')
            ExecutedContent = $false
        }
        Write-SsasHealthJson -InputObject $status -Path (Join-Path $stageRoot 'quarantine-status.json')
        $quarantineStatusSchemaPath = Join-Path $PSScriptRoot '../../../schemas/raw/archive-quarantine-status.schema.json'
        if (-not (Test-Json -LiteralPath (Join-Path $stageRoot 'quarantine-status.json') -SchemaFile $quarantineStatusSchemaPath -ErrorAction Stop)) {
            throw [System.IO.InvalidDataException]::new('Rejected archive quarantine status does not match its schema.')
        }
        throw [System.IO.InvalidDataException]::new(
            "Extracted archive failed evidence package verification and remains quarantined at '$stageRoot'.",
            $_.Exception
        )
    }
}
