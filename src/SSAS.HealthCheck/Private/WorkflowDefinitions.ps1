$script:SsasHealthWorkflowHandlers = @{
    'Activity.AssessEstate' = 'Invoke-SsasHealthEstateBaseline'
    'Activity.AssessOffline' = 'Invoke-SsasHealthBaseline'
    'Activity.WaitForPath' = 'Invoke-SsasHealthWaitForPathActivity'
    'Activity.Delay' = 'Invoke-SsasHealthDelayActivity'
}
$script:SsasHealthActivityRegistry = @{}

function Read-SsasHealthWorkflowPlan {
    <#
    .SYNOPSIS
    Validates a declarative workflow and returns its activities in dependency order.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $Path,
        [Parameter(Mandatory)] [string] $CatalogPath
    )

    $schemaRoot = Join-Path $PSScriptRoot '../../../schemas/workflows'
    $documents = foreach ($inputFile in @(@{ Path = $Path; Schema = 'workflow.schema.json' }, @{ Path = $CatalogPath; Schema = 'activity-catalog.schema.json' })) {
        Assert-SsasHealthJobPath -Path $inputFile.Path
        $json = [IO.File]::ReadAllText($inputFile.Path)
        $schemaName = $inputFile.Schema
        if ($schemaName -ceq 'workflow.schema.json') {
            $header = ConvertFrom-Json -InputObject $json -AsHashtable -ErrorAction Stop
            if ([string]$header.SchemaVersion -ceq '1.0.0') { $schemaName = 'workflow-v1.schema.json' }
        }

        $schemaPath = Join-Path $schemaRoot $schemaName
        if (-not (Test-Json -Json $json -SchemaFile $schemaPath -ErrorAction Stop)) {
            throw [IO.InvalidDataException]::new("Workflow data does not match '$($inputFile.Schema)'.")
        }
        ConvertFrom-Json -InputObject $json -AsHashtable -ErrorAction Stop
    }
    $definition, $catalog = $documents
    if ($definition.SchemaVersion -ceq '1.0.0') {
        foreach ($activity in @($definition.Activities)) {
            if (-not $activity.DependsOn) { $activity.DependsOn = @() }
            $activity.DependencyMode = 'AllSucceeded'
            $activity.Parameters = @{}
            $activity.Mandatory = $true
            $activity.MaxAttempts = 1
        }
        $definition.WorkflowId = $definition.WorkflowName
        $definition.WorkflowVersion = '1.0.0'
        $definition.ExecutionPolicy = @{ Mode = 'Sequential'; MaxParallelism = 1 }
        $definition.TimeoutPolicy = @{ DefaultSeconds = 1800; OnTimeout = 'CooperativeStop' }
        $definition.RetryPolicy = @{ MaxAttempts = 1; BackoffSeconds = 0; RetryOn = @('Transient') }
        $definition.FailurePolicy = @{ Mode = 'Stop' }
        $definition.RequiredCapabilities = @()
    }
    $registry = @{}
    foreach ($entry in @($catalog.Activities)) {
        $activityType = if ($entry -is [System.Collections.IDictionary]) { [string]$entry.ActivityType } else { [string]$entry }
        if ($activityType -cnotin $script:SsasHealthWorkflowHandlers.Keys) {
            throw [IO.InvalidDataException]::new("Activity catalog entry '$activityType' has no installed handler.")
        }
        if ($registry.ContainsKey($activityType)) {
            throw [IO.InvalidDataException]::new("Duplicate activity catalog entry '$activityType'.")
        }
        $registry[$activityType] = $entry
    }
    $byId = [System.Collections.Generic.Dictionary[string, object]]::new([StringComparer]::Ordinal)
    foreach ($activity in $definition.Activities) {
        if (-not $registry.ContainsKey($activity.Uses)) {
            throw [IO.InvalidDataException]::new("Activity '$($activity.Id)' references unknown catalog entry '$($activity.Uses)'.")
        }
        if ($definition.SchemaVersion -ceq '2.0.0') {
            $required = @($definition.RequiredCapabilities) + @($activity.RequiredCapabilities) + @($registry[$activity.Uses].RequiredCapabilities)
            if (@($required | Where-Object { $_ -notin @('FileSystem', 'WorkflowEngine') }).Count -gt 0) {
                throw [IO.InvalidDataException]::new("Activity '$($activity.Id)' requires an unavailable capability.")
            }
        }

        if (-not $byId.TryAdd($activity.Id, $activity)) {
            throw [IO.InvalidDataException]::new("Duplicate activity ID '$($activity.Id)'.")
        }
    }

    $active = [System.Collections.Generic.List[string]]::new()
    $visited = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $ordered = [System.Collections.Generic.List[object]]::new()
    $visit = {
        param([string] $Id)
        if ($visited.Contains($Id)) { return }
        if ($active.Contains($Id)) {
            throw [IO.InvalidDataException]::new("Workflow dependency cycle: $((@($active) + $Id) -join ' -> ').")
        }
        if (-not $byId.ContainsKey($Id)) {
            throw [IO.InvalidDataException]::new("Undefined workflow dependency: $((@($active) + $Id) -join ' -> ').")
        }
        $active.Add($Id)
        $activity = $byId[$Id]
        foreach ($dependency in $activity.DependsOn) { & $visit $dependency }
        $active.RemoveAt($active.Count - 1)
        $null = $visited.Add($Id)
        $ordered.Add($activity)
    }
    foreach ($activity in $definition.Activities) { & $visit $activity.Id }
    [pscustomobject]@{
        WorkflowId = if ($definition.WorkflowId) { $definition.WorkflowId } else { $definition.WorkflowName }
        WorkflowName = $definition.WorkflowName
        WorkflowVersion = if ($definition.WorkflowVersion) { $definition.WorkflowVersion } else { '1.0.0' }
        Description = $definition.Description
        Parameters = $definition.Parameters
        ExecutionPolicy = $definition.ExecutionPolicy
        TimeoutPolicy = $definition.TimeoutPolicy
        RetryPolicy = $definition.RetryPolicy
        FailurePolicy = $definition.FailurePolicy
        RequiredCapabilities = $definition.RequiredCapabilities
        Activities = $ordered.ToArray()
        Registry = $registry
        Definition = $definition
    }
}
