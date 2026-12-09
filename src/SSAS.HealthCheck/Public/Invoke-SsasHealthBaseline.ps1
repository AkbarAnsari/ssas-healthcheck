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
    Execution tracking, when requested, is written outside the package. Its status
    describes execution only, so incomplete evidence is a Succeeded run whose
    EvidenceCompleteness is Incomplete.

    .PARAMETER PackageRoot
    Root directory of an evidence package containing package.json and manifest.json.

    .PARAMETER RulesPath
    Path to the reviewed declarative rule catalog.

    .PARAMETER AssessmentContextPath
    Original operator inventory used to verify scoring context for this package.

    .PARAMETER OperationalOutputRoot
    Optional access-controlled directory outside the package that receives execution tracking.

    .PARAMETER TrackingScope
    Execution scope supplied by a parent workflow; omit when invoking the command directly.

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
        [string] $RulesPath,
        [string] $AssessmentContextPath,
        [string] $OperationalOutputRoot,
        [object] $TrackingScope
    )

    $tracked = Invoke-SsasHealthTrackedCommand -Command $MyInvocation.MyCommand -BoundParameters $PSBoundParameters -Specification @{
        OperationCode = 'Assess.Package'
        Name = 'Assess combined package'
        NodeType = 'Action'
        WorkflowType = 'Offline'
        AggregationMode = 'Sequential'
        IgnoreResultStatus = $true
        EvidenceRootParameter = 'PackageRoot'
        RunIdFromPackageParameter = 'PackageRoot'
    }
    if ($tracked.Handled) { return $tracked.Output }
    $operation = Get-SsasHealthExecutionSelf -Scope $TrackingScope -Command $MyInvocation.MyCommand
    $nested = if ($operation) { @{ TrackingScope = $operation } } else { @{} }
    $contextParameter = if (-not [string]::IsNullOrWhiteSpace($AssessmentContextPath)) {
        @{ AssessmentContextPath = $AssessmentContextPath }
    }
    else {
        @{}
    }

    $import = Import-SsasHealthOfflineEvidence -PackageRoot $PackageRoot @nested
    Write-SsasHealthAssessmentLog -PackageRoot $PackageRoot -RunId $import.RunId -EventName BaselineStarted -Status Started
    try {
        $completeness = Test-SsasHealthEvidenceCompleteness -PackageRoot $PackageRoot @nested
        $canonical = ConvertTo-SsasHealthCanonicalEvidence -PackageRoot $PackageRoot @nested
        # Unfinished tracked steps are closed with the same failure by the owning tracked invocation.
        $ruleStage = Enter-SsasHealthExecutionOperation -TrackingScope $operation -OperationCode 'Assess.RulesAndTriage' -Name 'Evaluate rules and determine triage'
        $stage = if ($ruleStage) { @{ TrackingScope = $ruleStage } } else { @{} }
        $ruleResults = Invoke-SsasHealthRuleEvaluation -CanonicalPath $canonical.OutputPath -RulesPath $RulesPath @stage
        $triage = Get-SsasHealthTriageStatus `
            -CompletenessPath (Join-Path $PackageRoot 'normalized/1.0.0/completeness.json') `
            -RuleResultsPath $ruleResults.OutputPath @stage @contextParameter
        $advisoryStep = Enter-SsasHealthExecutionOperation -TrackingScope $ruleStage -OperationCode 'Assess.Advisories' -Name 'Build findings and recommendations'
        $advisories = New-SsasHealthAssessmentAdvisory `
            -CanonicalPath $canonical.OutputPath `
            -RuleResultsPath $ruleResults.OutputPath `
            -RulesPath $RulesPath
        Complete-SsasHealthExecutionOperation -Operation $advisoryStep -Status Succeeded
        Complete-SsasHealthExecutionOperation -Operation $ruleStage -Status Succeeded
        $reports = Publish-SsasHealthHealthReport -PackageRoot $PackageRoot @nested @contextParameter
        # A completion event is valid only after every generated output passes privacy validation.
        $validation = Enter-SsasHealthExecutionOperation -TrackingScope $operation -OperationCode 'Assess.ValidateOutputs' -Name 'Validate generated outputs'
        Assert-SsasHealthPrivacyOutputTree -PackageRoot $PackageRoot
        Complete-SsasHealthExecutionOperation -Operation $validation -Status Succeeded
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
