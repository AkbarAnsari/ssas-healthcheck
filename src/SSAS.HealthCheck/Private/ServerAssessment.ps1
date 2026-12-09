function Get-SsasHealthServerAssessmentPartition {
    # Build assessment scopes only from verified inventory and its same-server evidence index.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $VerifiedCanonical
    )

    $partitions = [System.Collections.Generic.Dictionary[string, object]]::new(
        [System.StringComparer]::OrdinalIgnoreCase
    )
    foreach ($server in @($VerifiedCanonical.Inventory | Sort-Object ServerId)) {
        $serverId = [string]$server.ServerId
        if (-not $partitions.TryAdd($serverId, [pscustomobject]@{
                    Server = $server
                    Evidence = @($VerifiedCanonical.EvidenceByServer[$serverId].ToArray())
                })) {
            throw [System.IO.InvalidDataException]::new("Verified canonical inventory contains a duplicate server: $serverId")
        }
    }
    $partitions
}

function Get-SsasHealthServerCompleteness {
    # Compute one server's eligibility; callers must supply only that server's verified artifacts.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Server,
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [object[]] $Artifacts,
        [Parameter(Mandatory)]
        [object] $Requirements,
        [string] $PackageRoot
    )

    $successfulArtifacts = @($Artifacts | Where-Object Status -eq 'Succeeded')
    $capabilities = @(Get-SsasHealthCapabilityResult -Server $Server -Artifacts $Artifacts `
            -Requirements $Requirements -PackageRoot $PackageRoot)
    $missing = @($capabilities | Where-Object Status -ne 'Complete' | ForEach-Object Id)
    [ordered]@{
        ServerId = [string]$Server.ServerId
        InstanceId = [string]$Server.InstanceId
        Platform = [string]$Server.Platform
        Status = if ($missing.Count -eq 0) { 'Complete' } else { 'Incomplete' }
        ArtifactCount = $successfulArtifacts.Count
        ExcludedKinds = @($Artifacts | Where-Object Status -eq 'Excluded' | ForEach-Object Kind | Sort-Object -Unique)
        PresentKinds = @($capabilities | Where-Object Status -eq 'Complete' | ForEach-Object Id)
        MissingKinds = $missing
        Capabilities = $capabilities
        EvidenceIds = @($successfulArtifacts | ForEach-Object EvidenceId | Sort-Object -Unique)
    }
}

function Read-SsasHealthVerifiedCompleteness {
    # Recompute and compare the entire document rather than trusting a persisted Complete claim.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $CompletenessPath,
        [Parameter(Mandatory)]
        [object] $VerifiedCanonical
    )

    $fullPath = Get-SsasHealthFullPath -Path $CompletenessPath
    $schemaPath = Join-Path $PSScriptRoot '../../../schemas/canonical/completeness.schema.json'
    if (-not (Test-Path -LiteralPath $fullPath -PathType Leaf) -or
        [System.IO.Path]::GetFileName($fullPath) -cne 'completeness.json' -or
        (Get-Item -LiteralPath $fullPath -ErrorAction Stop).Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
        throw [System.IO.InvalidDataException]::new('CompletenessPath must be a regular completeness.json file.')
    }
    try {
        $schemaValid = Test-Json -LiteralPath $fullPath -SchemaFile $schemaPath -ErrorAction Stop
    }
    catch {
        throw [System.IO.InvalidDataException]::new('Completeness document does not match its schema.', $_.Exception)
    }
    if (-not $schemaValid) {
        throw [System.IO.InvalidDataException]::new('Completeness document does not match its schema.')
    }

    $document = Read-SsasHealthJson -Path $fullPath
    $partitions = Get-SsasHealthServerAssessmentPartition -VerifiedCanonical $VerifiedCanonical
    $requirements = Read-SsasHealthEvidenceRequirementCatalog
    $expectedServers = foreach ($serverId in @($partitions.Keys | Sort-Object)) {
        Get-SsasHealthServerCompleteness `
            -Server $partitions[$serverId].Server `
            -Artifacts @($partitions[$serverId].Evidence) `
            -Requirements $requirements `
            -PackageRoot $VerifiedCanonical.PackageRoot
    }
    $expected = [ordered]@{
        CompletenessSchemaVersion = '1.2.0'
        RunId = [string]$VerifiedCanonical.Canonical.RunId
        Status = if (@($expectedServers | Where-Object Status -eq 'Incomplete').Count -gt 0) { 'Incomplete' } else { 'Complete' }
        ManifestVerified = $true
        VerifiedArtifactCount = @($VerifiedCanonical.Manifest.Artifacts).Count
        Servers = @($expectedServers)
    }
    if (-not (Test-SsasHealthCanonicalValueEqual -Expected $expected -Actual $document)) {
        throw [System.IO.InvalidDataException]::new('Completeness does not match the verified per-server evidence partitions.')
    }
    $document
}

function Read-SsasHealthVerifiedRuleResultSet {
    <#
    .SYNOPSIS
    Atomically validates rule outcomes and exact same-server evidence associations.
    .DESCRIPTION
    Unknown/mixed/duplicate IDs, altered observations and invalid empty-evidence
    semantics throw before triage. Empty EvidenceIds never select other servers.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $RuleResultsPath,
        [Parameter(Mandatory)]
        [object] $VerifiedCanonical
    )

    $fullPath = Get-SsasHealthFullPath -Path $RuleResultsPath
    $schemaPath = Join-Path $PSScriptRoot '../../../schemas/canonical/rule-results.schema.json'
    if (-not (Test-Path -LiteralPath $fullPath -PathType Leaf) -or
        [System.IO.Path]::GetFileName($fullPath) -cne 'rule-results.json' -or
        (Get-Item -LiteralPath $fullPath -ErrorAction Stop).Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
        throw [System.IO.InvalidDataException]::new('RuleResultsPath must be a regular rule-results.json file.')
    }
    try {
        $schemaValid = Test-Json -LiteralPath $fullPath -SchemaFile $schemaPath -ErrorAction Stop
    }
    catch {
        throw [System.IO.InvalidDataException]::new('Rule results do not match their schema.', $_.Exception)
    }
    if (-not $schemaValid) {
        throw [System.IO.InvalidDataException]::new('Rule results do not match their schema.')
    }

    $document = Read-SsasHealthJson -Path $fullPath
    if ([string]$document.RunId -cne [string]$VerifiedCanonical.Canonical.RunId) {
        throw [System.IO.InvalidDataException]::new('Rule results do not match the verified package RunId.')
    }
    $partitions = Get-SsasHealthServerAssessmentPartition -VerifiedCanonical $VerifiedCanonical
    $requirements = Read-SsasHealthEvidenceRequirementCatalog
    $pairs = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    $ruleIdsByServer = @{}
    $ruleDefinitions = @{}
    $fieldCatalog = Get-SsasHealthCanonicalRuleFieldCatalog
    $entityPath = Join-Path (Split-Path -Parent $fullPath | Split-Path -Parent) '2.0.0/canonical-entities.json'
    $entityDocument = if (Test-Path -LiteralPath $entityPath) {
        (Read-SsasHealthVerifiedCanonicalEntitySet -Path $entityPath).EntitySet
    } else { $null }
    $entitySetsByServer = @{}
    if ($null -ne $entityDocument) {
        foreach ($serverId in @($partitions.Keys)) {
            $entitySetsByServer[$serverId] = $entityDocument
        }
    }
    foreach ($result in @($document.Results)) {
        $serverId = [string]$result.ServerId
        if (-not $partitions.ContainsKey($serverId)) {
            throw [System.IO.InvalidDataException]::new("Rule result references an unknown server: $serverId")
        }
        $partition = $partitions[$serverId]
        if ([string]$result.InstanceId -cne [string]$partition.Server.InstanceId) {
            throw [System.IO.InvalidDataException]::new("Rule result instance does not match its server partition: $serverId")
        }
        $pairKey = "$($serverId.Length):$serverId$($result.RuleId)"
        if (-not $pairs.Add($pairKey)) {
            throw [System.IO.InvalidDataException]::new("Rule results contain a duplicate server/rule association: $serverId/$($result.RuleId)")
        }
        if (-not $ruleIdsByServer.ContainsKey($serverId)) {
            $ruleIdsByServer[$serverId] = [System.Collections.Generic.List[string]]::new()
        }
        $ruleIdsByServer[$serverId].Add([string]$result.RuleId)

        $allServerEvidence = @($partition.Evidence)
        $successfulEvidence = @($allServerEvidence | Where-Object Status -eq 'Succeeded')
        $expectedEvidenceIds = @($successfulEvidence | ForEach-Object EvidenceId | Sort-Object -Unique)
        $resultEvidenceIds = @($result.EvidenceIds | ForEach-Object { [string]$_ } | Sort-Object -Unique)
        if (@($result.EvidenceIds).Count -ne $resultEvidenceIds.Count -or
            @($resultEvidenceIds | Where-Object { $_ -cnotin $expectedEvidenceIds }).Count -gt 0 -or
            ($result.Operator -in @('EvidenceKindPresent', 'EvidenceCountAtLeast') -and
                (Test-SsasHealthCanonicalValueEqual -Expected $expectedEvidenceIds -Actual $resultEvidenceIds) -eq $false)) {
            throw [System.IO.InvalidDataException]::new("Rule result contains duplicate or fabricated EvidenceIds, including cross-server references, for its server partition: $serverId/$($result.RuleId)")
        }
        $expectedAssociation = if ($resultEvidenceIds.Count -eq 0) {
            'ServerBoundMissingEvidence'
        }
        else {
            'VerifiedSameServerEvidence'
        }
        if (        [string]$result.EvidenceAssociation -cne $expectedAssociation) {
            throw [System.IO.InvalidDataException]::new("Rule result has invalid empty-evidence semantics for its server partition: $serverId/$($result.RuleId)")
        }

        $observedKinds = @(Get-SsasHealthRuleObservedKind -Server $partition.Server -Artifacts $allServerEvidence `
                -Requirements $requirements -PackageRoot $VerifiedCanonical.PackageRoot)
        $observedCount = $successfulEvidence.Count
        $passed = $false
        $observedMatches = $false
        switch ([string]$result.Operator) {
            'EvidenceKindPresent' {
                $expectedKind = [string]$result.Expected
                $passed = $expectedKind -in $observedKinds
                $actualKinds = @($result.Observed | Where-Object { $null -ne $_ } | ForEach-Object { [string]$_ } | Sort-Object -Unique)
                $observedMatches = Test-SsasHealthCanonicalValueEqual -Expected @($observedKinds | Sort-Object -Unique) -Actual $actualKinds
            }
            'EvidenceCountAtLeast' {
                $passed = $observedCount -ge [int]$result.Expected
                $observedMatches = [int]$result.Observed -eq $observedCount
            }
            default {
                $rule = @{
                    RuleId = $result.RuleId; Operator = $result.Operator; Entity = $result.Entity
                    Field = $result.Field; DenominatorField = $result.DenominatorField; Value = $result.Expected
                    Applicability = if ($result.MinimumPeers) { 'PeerGroup' }
                        elseif ($result.RequiredEntity) { 'SupportedCapability' }
                        elseif (@($result.Platforms).Count -gt 0) { 'Platform' } else { 'Always' }
                    Platforms = $result.Platforms
                    RequiredEntity = $result.RequiredEntity; MinimumPeers = $result.MinimumPeers
                    Aggregate = $result.Aggregate; Filter = $result.Filter
                }
                if ($null -eq $entityDocument) {
                    throw [IO.InvalidDataException]::new('Typed rule validation requires canonical entity schema 2.0.0.')
                }
                $typed = Invoke-SsasHealthTypedRule -Rule $rule -EntitySet $entitySetsByServer[$serverId] `
                    -Server $partition.Server -EntitySetsByServer $entitySetsByServer -FieldCatalog $fieldCatalog
                $passed = $typed.Passed
                $observedMatches = Test-SsasHealthCanonicalValueEqual -Expected $typed.Observed -Actual $result.Observed
                if ([string]$result.AssessmentStatus -cne [string]$typed.AssessmentStatus -or
                    [string]$result.Applicability -cne [string]$typed.Applicability) {
                    $observedMatches = $false
                }
            }
        }
        if (-not $observedMatches -or
            ($null -ne $result.Passed -and [bool]$result.Passed -ne $passed) -or
            [string]$result.ReasonCode -cne $(if ($null -eq $passed) { if ($result.AssessmentStatus -eq 'NotApplicable') { 'RuleNotApplicable' } else { 'RuleEvidenceMissing' } } elseif ($passed) { 'RuleSatisfied' } else { 'RuleNotSatisfied' })) {
            throw [System.IO.InvalidDataException]::new("Rule result does not match its verified server evidence: $serverId/$($result.RuleId)")
        }
        if ($resultEvidenceIds.Count -eq 0 -and $result.AssessmentStatus -cne 'MissingEvidence') {
            $serverCompleteness = Get-SsasHealthServerCompleteness `
                -Server $partition.Server `
                -Artifacts $allServerEvidence `
                -Requirements $requirements `
                -PackageRoot $VerifiedCanonical.PackageRoot
            if ($passed -or [string]$serverCompleteness.Status -cne 'Incomplete') {
                throw [System.IO.InvalidDataException]::new("Rule result uses empty EvidenceIds without an explicit incomplete server-bound condition: $serverId/$($result.RuleId)")
            }
        }

        $definition = [ordered]@{
            Title = [string]$result.Title
            Severity = [string]$result.Severity
            RuleClass = [string]$result.RuleClass
            Category = [string]$result.Category
            Entity = $result.Entity
            Field = $result.Field
            DenominatorField = $result.DenominatorField
            Filter = $result.Filter
            Aggregate = $result.Aggregate
            Platforms = $result.Platforms
            RequiredEntity = $result.RequiredEntity
            MinimumPeers = $result.MinimumPeers
            HardTrigger = [bool]$result.HardTrigger
            Hypothesis = [bool]$result.Hypothesis
            EvidenceGap = [string]$result.EvidenceGap
            Operator = [string]$result.Operator
            Expected = $result.Expected
            FindingDescription = $result.FindingDescription
            Impact = [string]$result.Impact
            RecommendationText = $result.RecommendationText
            ValidationMethod = [string]$result.ValidationMethod
        }
        if ($ruleDefinitions.ContainsKey([string]$result.RuleId)) {
            if (-not (Test-SsasHealthCanonicalValueEqual -Expected $ruleDefinitions[[string]$result.RuleId] -Actual $definition)) {
                throw [System.IO.InvalidDataException]::new("Rule definition differs across server partitions: $($result.RuleId)")
            }
        }
        else {
            $ruleDefinitions[[string]$result.RuleId] = $definition
        }
    }

    $referenceRuleIds = $null
    foreach ($serverId in @($partitions.Keys | Sort-Object)) {
        $serverRuleIds = @($ruleIdsByServer[$serverId] | Sort-Object -Unique)
        if ($serverRuleIds.Count -eq 0) {
            throw [System.IO.InvalidDataException]::new("Rule results are missing for inventory server: $serverId")
        }
        if ($null -eq $referenceRuleIds) {
            $referenceRuleIds = $serverRuleIds
        }
        elseif (Compare-Object -ReferenceObject $referenceRuleIds -DifferenceObject $serverRuleIds) {
            throw [System.IO.InvalidDataException]::new('Rule result sets are not identical across server partitions.')
        }
    }
    $document
}

function Get-SsasHealthTriageDecision {
    # Consume validated same-server inputs only; completeness gates score and confidence first.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Completeness,
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [object[]] $RuleResults,
        [System.Collections.IDictionary] $CriticalityModifiers = @{}
    )

    $failedRules = @($RuleResults | Where-Object {
        ($null -eq $_.AssessmentStatus -or $_.AssessmentStatus -ceq 'Evaluated') -and -not $_.Passed
    })
    $missingRules = @($RuleResults | Where-Object { $_.AssessmentStatus -ceq 'MissingEvidence' })
    $severityPoints = @{
        Informational = [decimal]1
        Low = [decimal]3
        Medium = [decimal]5
        High = [decimal]8
        Critical = [decimal]8
    }
    $exceptionPoints = [decimal]0
    $evidenceGapPoints = [decimal]0
    foreach ($rule in $failedRules) {
        $points = $severityPoints[[string]$rule.Severity]
        if ([bool]$rule.Hypothesis) {
            $points *= [decimal]0.5
        }
        $exceptionPoints += $points
        switch ([string]$rule.EvidenceGap) {
            'Optional' { $evidenceGapPoints += [decimal]1 }
            'Required' { $evidenceGapPoints += [decimal]3 }
        }
    }
    $criticalityModifier = [decimal]0
    if ($Completeness.Status -eq 'Complete' -and $failedRules.Count -gt 0 -and
        $CriticalityModifiers.Contains([string]$Completeness.ServerId)) {
        $criticalityModifier = [decimal]$CriticalityModifiers[[string]$Completeness.ServerId]
    }
    $score = $exceptionPoints + $evidenceGapPoints + $criticalityModifier
    $hardTriggers = @($failedRules | Where-Object { [bool]$_.HardTrigger } | ForEach-Object RuleId | Sort-Object -Unique)
    $onlyEvidenceGaps = $failedRules.Count -gt 0 -and
        @($failedRules | Where-Object { [string]$_.EvidenceGap -eq 'None' }).Count -eq 0
    # Evidence-quality rules measure coverage only; Healthy requires evaluated technical rules (Phase 0, R16-03/TA-01).
    $evidenceComplete = [string]$Completeness.Status -eq 'Complete'
    $technicalClasses = @('Documented', 'CustomerSla', 'EstateRelative')
    $technicalRulesEvaluated = @($RuleResults | Where-Object {
        [string]$_.RuleClass -cin $technicalClasses -and
        ($null -eq $_.AssessmentStatus -or $_.AssessmentStatus -ceq 'Evaluated')
    }).Count
    $assessmentComplete = $evidenceComplete -and $technicalRulesEvaluated -gt 0 -and $missingRules.Count -eq 0
    $status = if (-not $evidenceComplete) {
        'Incomplete'
    }
    elseif ($hardTriggers.Count -gt 0 -or ($score -ge 12 -and -not $onlyEvidenceGaps)) {
        'DeepDive'
    }
    elseif ($score -ge 5 -or $onlyEvidenceGaps) {
        'Review'
    }
    elseif (-not $assessmentComplete) {
        'Incomplete'
    }
    else {
        'Healthy'
    }
    $publishedScore = if ($status -eq 'Incomplete') {
        $null
    }
    else {
        $score
    }
    $reasonCodes = @($failedRules | ForEach-Object ReasonCode | Sort-Object -Unique)
    if ($criticalityModifier -gt 0) {
        $reasonCodes += 'Tier1CriticalityModifierApplied'
    }
    if ($evidenceComplete -and $technicalRulesEvaluated -eq 0) {
        $reasonCodes += 'NoTechnicalRulesEvaluated'
    }
    if ($missingRules.Count -gt 0) {
        $reasonCodes += 'TechnicalRuleEvidenceMissing'
    }
    $reasonCodes = @($reasonCodes | Sort-Object -Unique)
    [ordered]@{
        ServerId = [string]$Completeness.ServerId
        InstanceId = [string]$Completeness.InstanceId
        Status = $status
        AssessmentOutcome = $status
        EvidenceComplete = $evidenceComplete
        TechnicalRulesEvaluated = $technicalRulesEvaluated
        AssessmentComplete = $assessmentComplete
        Score = $publishedScore
        HardTriggers = $hardTriggers
        RuleIds = @($failedRules | ForEach-Object RuleId | Sort-Object -Unique)
        EvidenceIds = @($Completeness.EvidenceIds)
        ReasonCodes = $reasonCodes
        Confidence = if ($status -eq 'Incomplete') { 'Low' } elseif ($failedRules.Count -gt 0) { 'Medium' } else { 'High' }
        Reviewer = $null
        Override = $null
        OverrideReason = $null
    }
}

function Read-SsasHealthVerifiedTriage {
    # Reject persisted score/status/ownership changes by deterministic recomputation.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $TriagePath,
        [Parameter(Mandatory)]
        [object] $Completeness,
        [Parameter(Mandatory)]
        [object] $RuleResults,
        [System.Collections.IDictionary] $CriticalityModifiers = @{}
    )

    $fullPath = Get-SsasHealthFullPath -Path $TriagePath
    $schemaPath = Join-Path $PSScriptRoot '../../../schemas/canonical/triage.schema.json'
    if (-not (Test-Path -LiteralPath $fullPath -PathType Leaf) -or
        [System.IO.Path]::GetFileName($fullPath) -cne 'triage.json' -or
        (Get-Item -LiteralPath $fullPath -ErrorAction Stop).Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
        throw [System.IO.InvalidDataException]::new('TriagePath must be a regular triage.json file.')
    }
    try {
        $schemaValid = Test-Json -LiteralPath $fullPath -SchemaFile $schemaPath -ErrorAction Stop
    }
    catch {
        throw [System.IO.InvalidDataException]::new('Triage document does not match its schema.', $_.Exception)
    }
    if (-not $schemaValid) {
        throw [System.IO.InvalidDataException]::new('Triage document does not match its schema.')
    }

    $document = Read-SsasHealthJson -Path $fullPath
    $expectedDecisions = foreach ($server in @($Completeness.Servers | Sort-Object ServerId)) {
        Get-SsasHealthTriageDecision `
            -Completeness $server `
            -RuleResults @($RuleResults.Results | Where-Object ServerId -eq $server.ServerId) `
            -CriticalityModifiers $CriticalityModifiers
    }
    $expected = [ordered]@{
        TriageSchemaVersion = '1.3.0'
        RunId = [string]$Completeness.RunId
        Decisions = @($expectedDecisions)
    }
    if (-not (Test-SsasHealthCanonicalValueEqual -Expected $expected -Actual $document)) {
        throw [System.IO.InvalidDataException]::new('Triage decisions do not match their verified server partitions.')
    }
    $document
}
