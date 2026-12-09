<#
.SYNOPSIS
Runs the offline module pipeline with process exit codes for automation.
.DESCRIPTION
Never contacts infrastructure or executes imported evidence. Returns exit 0
for Succeeded, 2 for Partial/incomplete, and 1 for other returned failures.
Terminating validation errors also fail the PowerShell process. An optional
-OperationalOutputRoot records execution tracking outside the evidence package.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [string] $PackageRoot,
    [string] $RulesPath = (Join-Path $PSScriptRoot '../config/rules/baseline.json'),
    [string] $OperationalOutputRoot
)

$ErrorActionPreference = 'Stop'
$modulePath = Join-Path $PSScriptRoot '../src/SSAS.HealthCheck/SSAS.HealthCheck.psd1'
Import-Module $modulePath -Force -ErrorAction Stop
$tracking = @{}
if ($PSBoundParameters.ContainsKey('OperationalOutputRoot')) {
    $tracking.OperationalOutputRoot = $OperationalOutputRoot
}
$result = Invoke-SsasHealthBaseline -PackageRoot $PackageRoot -RulesPath $RulesPath @tracking
$result
switch ($result.Status) {
    'Succeeded' { exit 0 }
    'Partial' { exit 2 }
    default { exit 1 }
}
