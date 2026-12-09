# Public offline/collection interface; optional XEvents mutates owned temporary instrumentation.
@{
    RootModule        = 'SSAS.HealthCheck.psm1'
    ModuleVersion     = '0.1.0'
    GUID              = 'a54d8eaf-a762-43a6-8886-7d88e0b34e7d'
    Author            = 'SSAS Health Check contributors'
    Description       = 'Read-only SSAS estate evidence packaging, validation, normalization, triage, and reporting.'
    PowerShellVersion = '7.4'
    CompatiblePSEditions = @('Core')
    FunctionsToExport = @(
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
        'Get-SsasHealthExecutionStatus'
        'Get-SsasHealthJob'
        'Invoke-SsasHealthWorkflow',
        'New-SsasHealthJob',
        'Get-SsasHealthJobStatus',
        'Get-SsasHealthJobHistory',
        'Start-SsasHealthJob',
        'Stop-SsasHealthJob',
        'Resume-SsasHealthJob'
        'Get-SsasHealthPlatformCapability'
        'Test-SsasHealthPlatformPreflight'
        'Export-SsasHealthOfflineEvidence'
        'Test-SsasHealthEvidenceEquivalence'
        'Invoke-SsasHealthDiagnosticCorrelation'
        'Get-SsasHealthJobVisibility'
        'Publish-SsasHealthExecutiveSummary'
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
