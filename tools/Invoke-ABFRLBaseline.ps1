[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [string] $PackageRoot,
    [Parameter(Mandatory)]
    [string] $RulesPath = (Join-Path $PSScriptRoot '../config/rules/baseline.json')
)

$ErrorActionPreference = 'Stop'
$modulePath = Join-Path $PSScriptRoot '../src/ABFRL.SSAS.HealthCheck/ABFRL.SSAS.HealthCheck.psd1'
Import-Module $modulePath -Force -ErrorAction Stop
$result = Invoke-ABFRLBaseline -PackageRoot $PackageRoot -RulesPath $RulesPath
$result
switch ($result.Status) {
    'Succeeded' { exit 0 }
    'Partial' { exit 2 }
    default { exit 1 }
}
