function New-SsasHealthJob {
    <#
    .SYNOPSIS
    Creates a queued, durable job without executing it.
    .DESCRIPTION
    Persists only reviewed, non-secret baseline configuration. Use Start-SsasHealthJob
    to run it. Secrets and credentials are deliberately absent from job input.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)] [ValidateSet('BaselineAssessment', 'BaselineAssessment.Offline', 'BaselineAssessment.Offline.Verify')] [string[]] $WorkflowName,
        [Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string] $PackageRoot,
        [Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string] $RulesPath,
        [Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string] $OperationalOutputRoot,
        [ValidateNotNullOrEmpty()] [string] $JobName,
        [ValidatePattern('^[A-Za-z0-9][A-Za-z0-9 ._@\\\\/-]{0,127}$')] [string] $RequestedBy,
        [string] $InventoryPath,
        [string] $RunId,
        [string] $AssessmentContextPath,
        [ValidatePattern('^SSASHC-[0-9]{8}-[0-9]{4,}$')] [string] $ParentJobId
    )

    $workflowNames = @($WorkflowName | Select-Object -Unique)
    $primaryWorkflow = $workflowNames[0]
    $estate = @($workflowNames | Where-Object { $_ -ceq 'BaselineAssessment' }).Count -gt 0
    $offline = @($workflowNames | Where-Object { $_ -ceq 'BaselineAssessment.Offline' }).Count -gt 0
    if ($estate -and $offline) { throw [ArgumentException]::new('A job cannot combine estate and offline workflows in one configuration request.') }
    foreach ($entry in @(
        @{ Field = 'JobName'; Text = $JobName }, @{ Field = 'RequestedBy'; Text = $RequestedBy },
        @{ Field = 'PackageRoot'; Text = $PackageRoot }, @{ Field = 'RulesPath'; Text = $RulesPath },
        @{ Field = 'InventoryPath'; Text = $InventoryPath }, @{ Field = 'AssessmentContextPath'; Text = $AssessmentContextPath }
    )) {
        if ($entry.Text) { Assert-SsasHealthJobSafeData -Text $entry.Text -Field $entry.Field }
    }
    if ($estate -and (-not $InventoryPath -or -not $RunId)) { throw [ArgumentException]::new('Estate jobs require InventoryPath and RunId.') }
    if (-not $estate -and ($InventoryPath -or $RunId)) { throw [ArgumentException]::new('Offline jobs cannot specify InventoryPath or RunId.') }
    if ($ParentJobId) { $null = Get-SsasHealthJob -OperationalOutputRoot $OperationalOutputRoot -JobId $ParentJobId }
    $planRoot = Join-Path $PSScriptRoot '../../..'
    $plans = @(foreach ($name in $workflowNames) {
        $plan = Read-SsasHealthWorkflowPlan -Path (Join-Path $planRoot "workflows/$name.workflow.json") `
            -CatalogPath (Join-Path $planRoot 'activities/catalog.json')
        if ($plan.WorkflowName -cne $name) { throw [IO.InvalidDataException]::new('Workflow definition identity is invalid.') }
        $plan
    })
    $plans = @(Resolve-SsasHealthWorkflowSet -Plans $plans)
    $workflowNames = @($plans | ForEach-Object WorkflowId)
    $primaryWorkflow = $workflowNames[0]
    if (-not $PSCmdlet.ShouldProcess($OperationalOutputRoot, "Create job '$WorkflowName'")) { return }

    $initialize = @{
        OperationalOutputRoot = $OperationalOutputRoot; WorkflowName = $primaryWorkflow
        WorkflowType = $(if ($estate) { 'Estate' } else { 'Offline' }); EvidenceRoot = @($PackageRoot)
        JobName = $(if ($JobName) { $JobName } else { $primaryWorkflow })
        RequestedBy = $(if ($RequestedBy) { $RequestedBy } else { "$env:USERDOMAIN\$env:USERNAME" })
        WorkflowNames = $workflowNames
    }
    if ($ParentJobId) { $initialize.ParentJobId = $ParentJobId }
    $context = Initialize-SsasHealthJob @initialize
    try {
        $request = [ordered]@{
            SchemaVersion = '1.0.0'; JobId = $context.State.Job.JobId; WorkflowName = $primaryWorkflow
            WorkflowNames = $workflowNames
            JobType = $context.State.Job.JobType; PackageRoot = $PackageRoot; RulesPath = $RulesPath
            InventoryPath = if ($InventoryPath) { $InventoryPath } else { $null }
            RunId = if ($RunId) { $RunId } else { $null }
            AssessmentContextPath = if ($AssessmentContextPath) { $AssessmentContextPath } else { $null }
            CorrelationId = $context.State.Job.CorrelationId
        }
        Write-SsasHealthJobRequest -Path (Join-Path $context.Paths.Root 'request.json') -Request $request
        Write-SsasHealthJobTransition -Context $context -State Validating
        Write-SsasHealthJobTransition -Context $context -State Queued
        $job = [pscustomobject]@{
            JobId = $context.State.Job.JobId; JobGuid = $context.State.Job.JobGuid
            JobName = $context.State.Job.JobName; JobType = $context.State.Job.JobType
            JobDefinitionVersion = $context.State.Job.JobDefinitionVersion; JobStatus = $context.State.Job.JobStatus
            CreatedAtUtc = $context.State.Job.CreatedAtUtc; RequestedBy = $context.State.Job.RequestedBy
            ExecutionContext = $context.State.Job.ExecutionContext; ConfigurationReference = $context.State.Job.ConfigurationReference
            WorkflowReferences = $context.State.Job.WorkflowReferences; CorrelationId = $context.State.Job.CorrelationId
            ParentJobId = $context.State.Job.ParentJobId
        }
        Complete-SsasHealthJobCreationAttempt -Context $context
        $job
    }
    catch {
        if (-not $context.Closed) {
            try {
                if ($context.State.Job.JobStatus -ceq 'Created') {
                    Write-SsasHealthJobTransition -Context $context -State Validating
                }
                if ($context.State.Job.JobStatus -cin @('Validating', 'Created')) {
                    Write-SsasHealthJobTransition -Context $context -State Failed
                }
                Complete-SsasHealthJobCreationAttempt -Context $context
            }
            catch { Close-SsasHealthExecutionContext -Context $context }
        }
        throw
    }
}
