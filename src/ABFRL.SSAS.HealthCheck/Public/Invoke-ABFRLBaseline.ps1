function Invoke-ABFRLBaseline {
    <#
    .SYNOPSIS
    Runs offline evidence validation, normalization, triage, and reporting.

    .DESCRIPTION
    This initial release orchestrates an already-collected, approved offline
    package. It does not collect from live infrastructure or modify resources.

    .PARAMETER PackageRoot
    Root directory of an evidence package containing package.json and manifest.json.

    .PARAMETER RulesPath
    Path to the reviewed declarative rule catalog.

    .EXAMPLE
    Invoke-ABFRLBaseline -PackageRoot .\EvidencePack -RulesPath .\config\rules\baseline.json
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string] $PackageRoot,
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string] $RulesPath
    )

    $import = Import-ABFRLOfflineEvidence -PackageRoot $PackageRoot
    Write-ABFRLAssessmentLog -PackageRoot $PackageRoot -RunId $import.RunId -EventName BaselineStarted -Status Started
    try {
        $completeness = Test-ABFRLEvidenceCompleteness -PackageRoot $PackageRoot
        $canonical = ConvertTo-ABFRLCanonicalEvidence -PackageRoot $PackageRoot
        $ruleResults = Invoke-ABFRLRuleEvaluation -CanonicalPath $canonical.OutputPath -RulesPath $RulesPath
        $triage = Get-ABFRLTriageStatus `
            -CompletenessPath (Join-Path $PackageRoot 'normalized/1.0.0/completeness.json') `
            -RuleResultsPath $ruleResults.OutputPath
        $advisories = New-ABFRLAssessmentAdvisory `
            -CanonicalPath $canonical.OutputPath `
            -RuleResultsPath $ruleResults.OutputPath `
            -RulesPath $RulesPath
        $reports = Publish-ABFRLHealthReport -PackageRoot $PackageRoot
    }
    catch {
        $originalError = $_
        try {
            Write-ABFRLAssessmentLog -PackageRoot $PackageRoot -RunId $import.RunId -EventName BaselineFailed -Status Failed
        }
        catch {
            throw [System.AggregateException]::new('Baseline and failure logging both failed.', [Exception[]]@($originalError.Exception, $_.Exception))
        }
        throw
    }
    $status = if ($completeness.Status -eq 'Complete') { 'Succeeded' } else { 'Partial' }
    Write-ABFRLAssessmentLog -PackageRoot $PackageRoot -RunId $import.RunId -EventName BaselineCompleted -Status $status

    [pscustomobject]@{
        Status             = $status
        RunId              = $import.RunId
        PackageStatus      = $import.Status
        Completeness       = $completeness.Status
        CanonicalEvidence  = $canonical
        RuleResults        = $ruleResults
        Triage             = $triage
        Findings           = $advisories
        Reports            = $reports
    }
}
