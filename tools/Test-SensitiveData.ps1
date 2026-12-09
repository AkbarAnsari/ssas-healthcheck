<#
.SYNOPSIS
Checks repository text files for selected high-confidence credential patterns.
.DESCRIPTION
This local check does not upload content or print matched values. It is not a
substitute for a comprehensive secret scanner or human review.
#>
[CmdletBinding()]
param(
    [string] $RepositoryRoot = (Join-Path $PSScriptRoot '..'),
    [string[]] $FilePath
)

$ErrorActionPreference = 'Stop'
if (-not $PSBoundParameters.ContainsKey('FilePath')) {
    $listed = & git -C $RepositoryRoot ls-files -z --cached --others --exclude-standard
    if ($LASTEXITCODE -ne 0) {
        throw 'Unable to list repository files for sensitive-data scanning.'
    }
    $FilePath = @(($listed -join "`n") -split "`0" | Where-Object { $_ } | ForEach-Object {
            Join-Path $RepositoryRoot $_
        })
}
$patterns = @(
    ('-----BEGIN (?:RSA |EC |OPENSSH )?' + 'PRIVATE KEY-----'),
    ('\b' + 'AKIA' + '[A-Z0-9]{16}\b'),
    ('\b' + 'gh[pousr]_' + '[A-Za-z0-9]{36,255}\b'),
    ('\b' + 'github_pat_' + '[A-Za-z0-9_]{40,255}\b'),
    ('(?i)\b' + 'AccountKey' + '\s*=\s*[A-Za-z0-9+/]{40,}={0,2}')
)
$extensions = @('.ps1', '.psm1', '.psd1', '.json', '.jsonl', '.yaml', '.yml', '.md', '.csv', '.xml', '.txt', '.sql')
$scanned = 0
$findings = [System.Collections.Generic.List[string]]::new()
foreach ($path in $FilePath) {
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
        if ($path -and $PSBoundParameters.ContainsKey('FilePath')) {
            throw "Sensitive-data scan input is missing: $path"
        }
        continue
    }
    $file = Get-Item -LiteralPath $path -ErrorAction Stop
    if ($file -isnot [System.IO.FileInfo] -or $file.Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
        throw 'Sensitive-data scan encountered a non-file or reparse point.'
    }
    if ($file.Extension.ToLowerInvariant() -notin $extensions -and $file.Name -ne '.gitignore') {
        continue
    }
    if ($file.Length -gt 16777216) {
        throw "Sensitive-data scan file exceeds 16 MiB: $($file.FullName)"
    }
    $content = [System.IO.File]::ReadAllText($file.FullName)
    $scanned++
    foreach ($pattern in $patterns) {
        if ($content -match $pattern) {
            $findings.Add($file.FullName)
            break
        }
    }
}
if ($findings.Count -gt 0) {
    throw "Potential credential pattern detected in: $($findings -join ', '). Matched values are not displayed."
}
Write-Output "Sensitive-data scan passed for $scanned text files using selected credential patterns."
