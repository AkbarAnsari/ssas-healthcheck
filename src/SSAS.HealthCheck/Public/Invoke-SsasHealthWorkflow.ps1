function Invoke-SsasHealthWorkflow {
    <#
    .SYNOPSIS
    Runs an installed baseline workflow as a tracked job.
    .DESCRIPTION
    BaselineAssessment collects an estate; BaselineAssessment.Offline assesses
    a sealed package. Both reuse existing commands. The output contains JobId,
    JobGuid, job State, and the unmodified baseline Result.
    .EXAMPLE
    Invoke-SsasHealthWorkflow -WorkflowName BaselineAssessment.Offline -PackageRoot .\Evidence -RulesPath .\config\rules\baseline.json -OperationalOutputRoot .\Operations
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)] [ValidateSet('BaselineAssessment', 'BaselineAssessment.Offline', IgnoreCase = $false)] [string] $WorkflowName,
        [Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string] $PackageRoot,
        [Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string] $RulesPath,
        [Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string] $OperationalOutputRoot,
        [string] $InventoryPath,
        [string] $RunId,
        [string] $AssessmentContextPath
    )

    $isEstate = $WorkflowName -ceq 'BaselineAssessment'
    if ($isEstate) {
        if (-not $InventoryPath -or -not $RunId -or $PSBoundParameters.ContainsKey('AssessmentContextPath')) {
            throw [ArgumentException]::new('Estate workflow requires InventoryPath and RunId, not AssessmentContextPath.')
        }
    }
    else {
        if ($PSBoundParameters.ContainsKey('InventoryPath') -or $PSBoundParameters.ContainsKey('RunId')) {
            throw [ArgumentException]::new('Offline workflow does not accept InventoryPath or RunId.')
        }
    }
    $root = Join-Path $PSScriptRoot '../../..'
    $plan = Read-SsasHealthWorkflowPlan -Path (Join-Path $root "workflows/$WorkflowName.workflow.json") -CatalogPath (Join-Path $root 'activities/catalog.json')
    $expected = if ($isEstate) { 'Activity.AssessEstate' } else { 'Activity.AssessOffline' }
    if ($plan.WorkflowName -cne $WorkflowName -or $plan.Activities.Count -ne 1 -or $plan.Activities[0].Uses -cne $expected) {
        throw [IO.InvalidDataException]::new('Installed baseline definition does not match its supported adapter.')
    }
    if (-not $PSCmdlet.ShouldProcess($PackageRoot, "Run $WorkflowName as a tracked job")) { return }

    $new = @{
        WorkflowName = $WorkflowName; PackageRoot = $PackageRoot; RulesPath = $RulesPath
        OperationalOutputRoot = $OperationalOutputRoot; Confirm = $false
    }
    if ($InventoryPath) { $new.InventoryPath = $InventoryPath }
    if ($RunId) { $new.RunId = $RunId }
    if ($AssessmentContextPath) { $new.AssessmentContextPath = $AssessmentContextPath }
    $job = New-SsasHealthJob @new
    Start-SsasHealthJob -OperationalOutputRoot $OperationalOutputRoot -JobId $job.JobId -Confirm:$false
}
