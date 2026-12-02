# Only installed toolkit functions are loaded as code. Imported evidence is always data.
$privateFunctions = Get-ChildItem -LiteralPath (Join-Path $PSScriptRoot 'Private') -Filter '*.ps1' -File | Sort-Object Name
foreach ($functionFile in $privateFunctions) {
    . $functionFile.FullName
}

$publicFunctions = Get-ChildItem -LiteralPath (Join-Path $PSScriptRoot 'Public') -Filter '*.ps1' -File | Sort-Object Name
foreach ($functionFile in $publicFunctions) {
    . $functionFile.FullName
}

Export-ModuleMember -Function @(
    'Import-SsasHealthOfflineEvidence',
    'Import-SsasHealthOfflineEvidenceArchive',
    'New-SsasHealthOfflineEvidencePackage',
    'New-SsasHealthEvidenceManifest',
    'Test-SsasHealthEvidenceCompleteness',
    'Test-SsasHealthEvidenceFreshness',
    'ConvertTo-SsasHealthCanonicalEvidence',
    'Invoke-SsasHealthRuleEvaluation',
    'Get-SsasHealthTriageStatus',
    'Publish-SsasHealthHealthReport',
    'Invoke-SsasHealthBaseline',
    'Invoke-SsasHealthDirectBaseline',
    'Invoke-SsasHealthEstateBaseline',
    'Get-SsasHealthSSASDmvEvidence',
    'Get-SsasHealthWindowsHostEvidence',
    'Get-SsasHealthWindowsPerfCounterEvidence',
    'Get-SsasHealthWindowsDeepDivePerfMonEvidence',
    'Get-SsasHealthSSASXEventEvidence',
    'Get-SsasHealthSqlServerXEventEvidence',
    'Get-SsasHealthSqlAgentEvidence',
    'Get-SsasHealthAzureVMEvidence'
)
