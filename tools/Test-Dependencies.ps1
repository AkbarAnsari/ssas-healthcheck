<#
.SYNOPSIS
Checks the installed runtime, test-tool pins, or an optional collection package.
.PARAMETER SqlServerPackagePath
Path to the approved SqlServer Gallery .nupkg for Invoke-ASCmd. Supplying this
checks the package instead of the development modules. No code is downloaded or run.
.PARAMETER VerifyInstalled
Also require the exact SqlServer version to be discoverable locally. This
checks installed version metadata, not the integrity of the installed files.
.PARAMETER RuntimeOnly
Checks the installed PowerShell runtime and lock/manifest contract without
requiring development modules. Use this for customer offline assessment.
#>
[CmdletBinding(DefaultParameterSetName = 'Development')]
param(
    [Parameter(Mandatory, ParameterSetName = 'Runtime')]
    [switch] $RuntimeOnly,
    [Parameter(Mandatory, ParameterSetName = 'Collection')]
    [ValidateNotNullOrEmpty()]
    [string] $SqlServerPackagePath,

    [Parameter(ParameterSetName = 'Collection')]
    [switch] $VerifyInstalled
)

$ErrorActionPreference = 'Stop'
$lockPath = Join-Path $PSScriptRoot '../dependencies.lock.json'
$lockJson = Get-Content -LiteralPath $lockPath -Raw
$lock = ConvertFrom-Json -InputObject $lockJson
$manifest = Import-PowerShellDataFile -LiteralPath (Join-Path $PSScriptRoot '../src/SSAS.HealthCheck/SSAS.HealthCheck.psd1')
$minimum = [version]$lock.runtime.powershell.minimumVersion
if ($null -eq $minimum -or [version]$manifest.PowerShellVersion -ne $minimum) {
    throw 'The dependency lock and module manifest must declare the same PowerShell minimum.'
}
if ($PSVersionTable.PSVersion -lt $minimum) {
    throw "PowerShell $minimum or later is required."
}
$schemaPath = Join-Path $PSScriptRoot '../schemas/config/dependencies-lock.schema.json'
if (-not (Test-Json -Json $lockJson -SchemaFile $schemaPath)) {
    throw 'Dependency lock does not match its schema.'
}
if ($RuntimeOnly) {
    Write-Output 'Dependency lock and runtime checks passed; no development modules are required for offline assessment.'
    return
}

if ($PSCmdlet.ParameterSetName -eq 'Collection') {
    $pin = $lock.collectionDependencies[0]
    $package = Get-Item -LiteralPath $SqlServerPackagePath -Force
    if ($package -isnot [System.IO.FileInfo] -or $package.Extension -ne '.nupkg' -or
        ($package.Attributes -band [System.IO.FileAttributes]::ReparsePoint)) {
        throw 'SqlServer package must be a regular .nupkg file.'
    }
    if ((Get-FileHash -LiteralPath $package.FullName -Algorithm SHA512).Hash -ne $pin.packageSha512) {
        throw "SqlServer $($pin.version) package SHA-512 mismatch."
    }
    if ($VerifyInstalled) {
        $installed = Get-Module -ListAvailable -Name $pin.name |
            Where-Object Version -eq ([version]$pin.version) |
            Select-Object -First 1
        if (-not $installed) {
            throw "Pinned collection dependency is not installed: $($pin.name) $($pin.version)"
        }
        Write-Output "SqlServer $($pin.version) package checksum and installed version verified."
    }
    else {
        Write-Output "SqlServer $($pin.version) package checksum verified."
    }
    return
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
