[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [string] $PackageRoot,
    [Parameter(Mandatory)]
    [string] $RulesPath = (Join-Path $PSScriptRoot '../config/rules/baseline.json')
)

$ErrorActionPreference = 'Stop'
$modulePath = Join-Path $PSScriptRoot '../src/SSAS.HealthCheck/SSAS.HealthCheck.psd1'
Import-Module $modulePath -Force -ErrorAction Stop
$result = Invoke-SsasHealthBaseline -PackageRoot $PackageRoot -RulesPath $RulesPath
$result
switch ($result.Status) {
    'Succeeded' { exit 0 }
    'Partial' { exit 2 }
    default { exit 1 }
}
