$privateFunctions = Get-ChildItem -LiteralPath (Join-Path $PSScriptRoot 'Private') -Filter '*.ps1' -File | Sort-Object Name
foreach ($functionFile in $privateFunctions) {
    . $functionFile.FullName
}

$publicFunctions = Get-ChildItem -LiteralPath (Join-Path $PSScriptRoot 'Public') -Filter '*.ps1' -File | Sort-Object Name
foreach ($functionFile in $publicFunctions) {
    . $functionFile.FullName
}

Export-ModuleMember -Function @(
    'Import-ABFRLOfflineEvidence',
    'Import-ABFRLOfflineEvidenceArchive',
    'New-ABFRLOfflineEvidencePackage',
    'New-ABFRLEvidenceManifest',
    'Test-ABFRLEvidenceCompleteness',
    'Test-ABFRLEvidenceFreshness',
    'ConvertTo-ABFRLCanonicalEvidence',
    'Invoke-ABFRLRuleEvaluation',
    'Get-ABFRLTriageStatus',
    'Publish-ABFRLHealthReport',
    'Invoke-ABFRLBaseline',
    'Invoke-ABFRLDirectBaseline',
    'Invoke-ABFRLEstateBaseline',
    'Get-ABFRLSSASDmvEvidence',
    'Get-ABFRLWindowsHostEvidence',
    'Get-ABFRLWindowsPerfCounterEvidence',
    'Get-ABFRLWindowsDeepDivePerfMonEvidence',
    'Get-ABFRLSSASXEventEvidence',
    'Get-ABFRLSqlServerXEventEvidence',
    'Get-ABFRLSqlAgentEvidence',
    'Get-ABFRLAzureVMEvidence'
)
