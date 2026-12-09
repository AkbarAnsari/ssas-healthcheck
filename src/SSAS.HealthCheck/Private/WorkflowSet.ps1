function Resolve-SsasHealthWorkflowSet {
    [CmdletBinding()]
    param([Parameter(Mandatory)] [object[]] $Plans)

    $byId = @{}
    foreach ($plan in @($Plans)) {
        if ($byId.ContainsKey($plan.WorkflowId)) {
            throw [IO.InvalidDataException]::new("Duplicate workflow ID '$($plan.WorkflowId)'.")
        }
        $byId[$plan.WorkflowId] = $plan
    }
    $active = [Collections.Generic.List[string]]::new()
    $visited = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $ordered = [Collections.Generic.List[object]]::new()
    $visit = {
        param([string] $Id)
        if ($visited.Contains($Id)) { return }
        if ($active.Contains($Id)) {
            throw [IO.InvalidDataException]::new("Workflow dependency cycle: $((@($active) + $Id) -join ' -> ').")
        }
        if (-not $byId.ContainsKey($Id)) {
            throw [IO.InvalidDataException]::new("Undefined workflow dependency: $Id.")
        }
        $active.Add($Id)
        foreach ($dependency in @($byId[$Id].Definition.Dependencies)) { & $visit $dependency }
        $active.RemoveAt($active.Count - 1)
        $null = $visited.Add($Id)
        $ordered.Add($byId[$Id])
    }
    foreach ($plan in @($Plans)) { & $visit $plan.WorkflowId }
    $ordered.ToArray()
}
