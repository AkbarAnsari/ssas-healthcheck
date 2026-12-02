function Invoke-SsasHealthBaseline {
    <#
    .SYNOPSIS
    Runs offline evidence validation, normalization, triage, and reporting.

    .DESCRIPTION
    This initial release orchestrates an already-collected, approved offline
    package. It does not collect from live infrastructure or modify resources.

    .OUTPUTS
    PSCustomObject containing completeness, normalized output and report results.

    .NOTES
    Writes derived normalized/report/log files, not raw inputs. Invalid package
    or assessment associations throw; missing required evidence returns Partial.

    .PARAMETER PackageRoot
    Root directory of an evidence package containing package.json and manifest.json.

    .PARAMETER RulesPath
    Path to the reviewed declarative rule catalog.

    .EXAMPLE
    Invoke-SsasHealthBaseline -PackageRoot .\EvidencePack -RulesPath .\config\rules\baseline.json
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

    $import = Import-SsasHealthOfflineEvidence -PackageRoot $PackageRoot
    Write-SsasHealthAssessmentLog -PackageRoot $PackageRoot -RunId $import.RunId -EventName BaselineStarted -Status Started
    try {
        $completeness = Test-SsasHealthEvidenceCompleteness -PackageRoot $PackageRoot
        $canonical = ConvertTo-SsasHealthCanonicalEvidence -PackageRoot $PackageRoot
        $ruleResults = Invoke-SsasHealthRuleEvaluation -CanonicalPath $canonical.OutputPath -RulesPath $RulesPath
        $triage = Get-SsasHealthTriageStatus `
            -CompletenessPath (Join-Path $PackageRoot 'normalized/1.0.0/completeness.json') `
            -RuleResultsPath $ruleResults.OutputPath
        $advisories = New-SsasHealthAssessmentAdvisory `
            -CanonicalPath $canonical.OutputPath `
            -RuleResultsPath $ruleResults.OutputPath `
            -RulesPath $RulesPath
        $reports = Publish-SsasHealthHealthReport -PackageRoot $PackageRoot
        # A completion event is valid only after every generated output passes privacy validation.
        Assert-SsasHealthPrivacyOutputTree -PackageRoot $PackageRoot
    }
    catch {
        $originalError = $_
        try {
            Write-SsasHealthAssessmentLog -PackageRoot $PackageRoot -RunId $import.RunId -EventName BaselineFailed -Status Failed
        }
        catch {
            throw [System.AggregateException]::new('Baseline and failure logging both failed.', [Exception[]]@($originalError.Exception, $_.Exception))
        }
        throw
    }
    $status = if ($completeness.Status -eq 'Complete') { 'Succeeded' } else { 'Partial' }
    Write-SsasHealthAssessmentLog -PackageRoot $PackageRoot -RunId $import.RunId -EventName BaselineCompleted -Status $status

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
