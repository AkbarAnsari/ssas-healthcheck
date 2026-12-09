# Only installed toolkit functions are loaded as code. Imported evidence is always data.
$privateFunctions = Get-ChildItem -LiteralPath (Join-Path $PSScriptRoot 'Private') -Filter '*.ps1' -File | Sort-Object Name
foreach ($functionFile in $privateFunctions) {
    . $functionFile.FullName
}
Test-SsasHealthSchemaEnforcement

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
    'Get-SsasHealthSSASDmvSnapshotEvidence',
    'Get-SsasHealthSSASConfigEvidence',
    'Get-SsasHealthWindowsHostEvidence',
    'Get-SsasHealthWindowsPerfCounterEvidence',
    'Get-SsasHealthWindowsDeepDivePerfMonEvidence',
    'Get-SsasHealthSSASXEventEvidence',
    'Get-SsasHealthSqlServerXEventEvidence',
    'Invoke-SsasHealthDeepDive',
    'Get-SsasHealthSqlAgentEvidence',
    'Get-SsasHealthAzureVMEvidence',
    'Get-SsasHealthExecutionStatus',
    'Get-SsasHealthJob',
    'Invoke-SsasHealthWorkflow',
    'New-SsasHealthJob',
    'Get-SsasHealthJobStatus',
    'Get-SsasHealthJobHistory',
    'Start-SsasHealthJob',
    'Stop-SsasHealthJob',
    'Resume-SsasHealthJob',
    'Get-SsasHealthPlatformCapability',
    'Test-SsasHealthPlatformPreflight',
    'Export-SsasHealthOfflineEvidence',
    'Test-SsasHealthEvidenceEquivalence',
    'Invoke-SsasHealthDiagnosticCorrelation',
    'Get-SsasHealthJobVisibility',
    'Publish-SsasHealthExecutiveSummary'
)
