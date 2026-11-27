@{
    RootModule        = 'ABFRL.SSAS.HealthCheck.psm1'
    ModuleVersion     = '0.1.0'
    GUID              = 'a54d8eaf-a762-43a6-8886-7d88e0b34e7d'
    Author            = 'ABFRL'
    Description       = 'Read-only SSAS estate evidence packaging, validation, normalization, triage, and reporting.'
    PowerShellVersion = '7.2'
    FunctionsToExport = @(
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
    CmdletsToExport   = @()
    VariablesToExport = @()
    AliasesToExport   = @()
    PrivateData       = @{
        PSData = @{
            Tags = @('SSAS', 'Assessment', 'Evidence', 'ReadOnly')
        }
    }
}
