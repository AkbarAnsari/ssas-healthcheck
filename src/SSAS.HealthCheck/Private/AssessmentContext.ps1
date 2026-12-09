function Get-SsasHealthAssessmentContextSha256 {
    <#
    .SYNOPSIS
    Calculates a deterministic hash of operator-only assessment context.
    .DESCRIPTION
    Includes only opaque ServerId values and allowlisted context fields. The
    context values are never returned or written to the evidence package.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNull()]
        [object[]] $Inventory
    )

    $contextFields = @(
        'Environment',
        'Owner',
        'Criticality',
        'SlaProcessingWindow',
        'TimeZone',
        'SqlAgentTimeZoneId',
        'SsasMode',
        'ProcessingWindowStart',
        'ProcessingWindowEnd'
    )
    $rows = [System.Collections.Generic.List[object]]::new()
    $hasContext = $false
    foreach ($server in $Inventory) {
        $context = [ordered]@{
            ServerId = [string]$server.ServerId
        }
        foreach ($field in $contextFields) {
            $property = $server.PSObject.Properties[$field]
            $value = if ($null -ne $property) { [string]$property.Value } else { '' }
            if ($value.Length -gt 256 -or $value -match '[\x00-\x1f\x7f]') {
                throw [System.IO.InvalidDataException]::new("Assessment context field '$field' has an invalid value.")
            }
            $value = $value.Trim()
            if ($value.Length -gt 0) {
                $hasContext = $true
            }
            if ($field -eq 'SqlAgentTimeZoneId' -and $value.Length -gt 0) {
                $null = Resolve-SsasHealthTimeZoneInfo -TimeZoneId $value
            }
            $context[$field] = if ($value.Length -gt 0) { $value } else { $null }
        }

        $start = [string]$context.ProcessingWindowStart
        $end = [string]$context.ProcessingWindowEnd
        if ([string]::IsNullOrEmpty($start) -ne [string]::IsNullOrEmpty($end)) {
            throw [System.IO.InvalidDataException]::new('ProcessingWindowStart and ProcessingWindowEnd must be supplied together.')
        }
        if ($start -and ($start -notmatch '^(?:[01][0-9]|2[0-3]):[0-5][0-9]$' -or
                $end -notmatch '^(?:[01][0-9]|2[0-3]):[0-5][0-9]$')) {
            throw [System.IO.InvalidDataException]::new('Processing window values must use 24-hour HH:mm format.')
        }
        $rows.Add([pscustomobject]$context)
    }

    if (-not $hasContext) {
        return $null
    }

    $canonicalContext = @($rows | Sort-Object -Property ServerId)
    $json = ConvertTo-Json -InputObject $canonicalContext -Depth 10 -Compress
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($json)
    $sha256 = [System.Security.Cryptography.SHA256]::Create()
    try {
        [Convert]::ToHexString($sha256.ComputeHash($bytes)).ToLowerInvariant()
    }
    finally {
        $sha256.Dispose()
    }
}

function Get-SsasHealthCriticalityModifier {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $PackageRoot,
        [string] $AssessmentContextPath
    )

    $packageRootFull = Get-SsasHealthFullPath -Path $PackageRoot
    $package = Read-SsasHealthJson -Path (Join-Path $packageRootFull 'package.json')
    $expectedHash = if ($package.Contains('AssessmentContextSha256')) {
        [string]$package.AssessmentContextSha256
    }
    else {
        $null
    }
    if ([string]::IsNullOrWhiteSpace($AssessmentContextPath)) {
        if (-not [string]::IsNullOrWhiteSpace($expectedHash)) {
            throw [System.IO.InvalidDataException]::new('AssessmentContextPath is required to reproduce scoring for this package.')
        }
        return @{}
    }

    $contextFullPath = Get-SsasHealthFullPath -Path $AssessmentContextPath
    $relative = [System.IO.Path]::GetRelativePath($packageRootFull, $contextFullPath)
    if (-not [System.IO.Path]::IsPathRooted($relative) -and $relative -ne '..' -and
        -not $relative.StartsWith("..$([System.IO.Path]::DirectorySeparatorChar)", [System.StringComparison]::Ordinal)) {
        throw [System.IO.InvalidDataException]::new('Assessment context must remain outside the evidence package.')
    }
    $contextFile = Get-Item -LiteralPath $contextFullPath -ErrorAction Stop
    if ($contextFile -isnot [System.IO.FileInfo] -or $contextFile.Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
        throw [System.IO.InvalidDataException]::new('Assessment context must be a regular file.')
    }
    $inventory = Read-SsasHealthInventory -Path $contextFullPath
    $actualHash = Get-SsasHealthAssessmentContextSha256 -Inventory $inventory
    if ([string]::IsNullOrWhiteSpace($expectedHash) -or
        [string]$actualHash -cne $expectedHash) {
        throw [System.IO.InvalidDataException]::new('Assessment context does not match the hash recorded for this package.')
    }

    $modifiers = @{}
    foreach ($server in $inventory) {
        if ([string]$server.Criticality -ieq 'Tier-1') {
            $modifiers[[string]$server.ServerId] = [decimal]2
        }
    }
    $modifiers
}
