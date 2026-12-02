<#
.SYNOPSIS
Checks the installed runtime and exact test-tool pins without downloading code.
#>
$ErrorActionPreference = 'Stop'
$lockPath = Join-Path $PSScriptRoot '../dependencies.lock.json'
$lock = Get-Content -LiteralPath $lockPath -Raw | ConvertFrom-Json
if (@($lock.assessmentDependencies).Count -ne 0) {
    throw 'Assessment-time dependencies require explicit owner review and pinning.'
}
if ($PSVersionTable.PSVersion -lt [version]$lock.runtime.powershell.minimumVersion) {
    throw "PowerShell $($lock.runtime.powershell.minimumVersion) or later is required."
}

foreach ($dependency in $lock.developmentDependencies) {
    $module = Get-Module -ListAvailable -Name $dependency.name |
        Where-Object Version -eq ([version]$dependency.version) |
        Select-Object -First 1
    if (-not $module) {
        throw "Pinned development dependency is not installed: $($dependency.name) $($dependency.version)"
    }
}

Write-Output 'Dependency lock and runtime checks passed.'
