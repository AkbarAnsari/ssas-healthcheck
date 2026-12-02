function Get-SsasHealthAdvisoryIdentifier {
    # Hash run/server/rule identity into a stable advisory reference, not a remediation command.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateSet('finding', 'recommendation')]
        [string] $Kind,
        [Parameter(Mandatory)]
        [string] $Identity
    )

    $hash = [System.Security.Cryptography.SHA256]::HashData(
        [System.Text.Encoding]::UTF8.GetBytes($Identity)
    )
    "$Kind-$([Convert]::ToHexString($hash).ToLowerInvariant().Substring(0, 24))"
}

function New-SsasHealthAssessmentAdvisory {
    <#
    .SYNOPSIS
    Projects verified failed server rules into review-only findings and recommendations.
    .DESCRIPTION
    Rechecks catalog/result associations before writing normalized data.
    Missing-evidence findings retain explicit ownership without fabricated links.
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Low')]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string] $CanonicalPath,
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string] $RuleResultsPath,
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string] $RulesPath
    )

    $verified = Read-SsasHealthVerifiedCanonicalEvidence -CanonicalPath $CanonicalPath
    $canonical = $verified.Canonical
    $rulesFullPath = Get-SsasHealthFullPath -Path $RulesPath
    if (-not (Test-Path -LiteralPath $rulesFullPath -PathType Leaf)) {
        throw [System.IO.FileNotFoundException]::new("Reviewed rule catalog is missing: $rulesFullPath")
    }
    if ((Get-Item -LiteralPath $rulesFullPath -ErrorAction Stop).Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
        throw [System.IO.InvalidDataException]::new('Reviewed rule catalog cannot be a symbolic link or reparse point.')
    }
    $ruleResultsFullPath = Get-SsasHealthFullPath -Path $RuleResultsPath
    if (-not (Test-Path -LiteralPath $ruleResultsFullPath -PathType Leaf)) {
        throw [System.IO.FileNotFoundException]::new("Rule results file is missing: $ruleResultsFullPath")
    }
    if ((Get-Item -LiteralPath $ruleResultsFullPath -ErrorAction Stop).Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
        throw [System.IO.InvalidDataException]::new('Rule results cannot be a symbolic link or reparse point.')
    }
    if ([System.IO.Path]::GetDirectoryName($ruleResultsFullPath) -cne [System.IO.Path]::GetDirectoryName((Get-SsasHealthFullPath -Path $CanonicalPath)) -or
        [System.IO.Path]::GetFileName($ruleResultsFullPath) -cne 'rule-results.json') {
        throw [System.IO.InvalidDataException]::new('RuleResultsPath must be rule-results.json beside canonical-evidence.json.')
    }

    $rulesSchemaPath = Join-Path $PSScriptRoot '../../../schemas/rules/rules.schema.json'
    $resultsSchemaPath = Join-Path $PSScriptRoot '../../../schemas/canonical/rule-results.schema.json'
    $rulesValid = $false
    $resultsValid = $false
    try {
        $rulesValid = Test-Json -LiteralPath $rulesFullPath -SchemaFile $rulesSchemaPath -ErrorAction Stop
        $resultsValid = Test-Json -LiteralPath $ruleResultsFullPath -SchemaFile $resultsSchemaPath -ErrorAction Stop
    }
    catch {
        throw [System.IO.InvalidDataException]::new('Rule catalog or rule results do not match their schema.', $_.Exception)
    }
    if (-not $rulesValid -or -not $resultsValid) {
        throw [System.IO.InvalidDataException]::new('Rule catalog or rule results do not match their schema.')
    }

    $ruleDocument = Read-SsasHealthJson -Path $rulesFullPath
    $ruleResults = Read-SsasHealthVerifiedRuleResultSet `
        -RuleResultsPath $ruleResultsFullPath `
        -VerifiedCanonical $verified
    if ([string]$ruleResults.RunId -cne [string]$canonical.RunId -or
        [string]$ruleDocument.SchemaVersion -cne '1.0.0' -or
        [string]$ruleResults.RuleResultSchemaVersion -cne '1.1.0') {
        throw [System.IO.InvalidDataException]::new('Findings inputs do not share the verified RunId or supported schema versions.')
    }

    $rulesById = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($rule in @($ruleDocument.Rules)) {
        if (-not $rulesById.TryAdd([string]$rule.RuleId, $rule)) {
            throw [System.IO.InvalidDataException]::new("Duplicate rule identifier: $($rule.RuleId)")
        }
    }
    $resultPairs = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $requirements = Read-SsasHealthEvidenceRequirementCatalog
    $findings = [System.Collections.Generic.List[object]]::new()
    $recommendations = [System.Collections.Generic.List[object]]::new()
    $priorityBySeverity = @{
        Critical = 'P1'
        High = 'P1'
        Medium = 'P2'
        Low = 'P3'
        Informational = 'P4'
    }
    foreach ($result in @($ruleResults.Results)) {
        $serverEvidence = $null
        $rule = $null
        if (-not $verified.EvidenceByServer.TryGetValue([string]$result.ServerId, [ref]$serverEvidence) -or
            -not $rulesById.TryGetValue([string]$result.RuleId, [ref]$rule)) {
            throw [System.IO.InvalidDataException]::new("Rule result references an unknown server or rule: $($result.ServerId)/$($result.RuleId)")
        }
        $allServerEvidence = @($serverEvidence)
        $serverEvidence = @($allServerEvidence | Where-Object Status -eq 'Succeeded')
        $server = @($verified.Inventory | Where-Object ServerId -eq $result.ServerId)[0]
        $pairKey = "$($result.ServerId.Length):$($result.ServerId)$($result.RuleId)"
        if (-not $resultPairs.Add($pairKey) -or
            [string]$result.Title -cne [string]$rule.Title -or
            [string]$result.Severity -cne [string]$rule.Severity -or
            [string]$result.Operator -cne [string]$rule.Operator -or
            [string]$result.Expected -cne [string]$rule.Value) {
            throw [System.IO.InvalidDataException]::new("Rule result conflicts with its catalog entry or is duplicated: $pairKey")
        }

        $knownEvidenceIds = [System.Collections.Generic.HashSet[string]]::new(
            [string[]]@($serverEvidence | ForEach-Object EvidenceId),
            [System.StringComparer]::Ordinal
        )
        $resultEvidenceIds = @($result.EvidenceIds | ForEach-Object { [string]$_ } | Sort-Object -Unique)
        if (@($result.EvidenceIds).Count -ne $resultEvidenceIds.Count -or
            @($resultEvidenceIds | Where-Object { -not $knownEvidenceIds.Contains($_) }).Count -gt 0) {
            throw [System.IO.InvalidDataException]::new("Rule result contains duplicate or fabricated EvidenceIds: $pairKey")
        }
        $expectedEvidenceIds = @($serverEvidence | ForEach-Object EvidenceId | Sort-Object -Unique)
        if (Compare-Object -ReferenceObject $expectedEvidenceIds -DifferenceObject $resultEvidenceIds) {
            throw [System.IO.InvalidDataException]::new("Rule result EvidenceIds do not match its server evidence: $pairKey")
        }

        $observedKinds = @(Get-SsasHealthRuleObservedKind -Server $server -Artifacts $allServerEvidence -Requirements $requirements)
        $observedCount = $serverEvidence.Count
        $observedMismatch = $false
        if ([string]$rule.Operator -eq 'EvidenceKindPresent') {
            $resultObservedKinds = @($result.Observed | ForEach-Object { [string]$_ } | Sort-Object -Unique)
            $observedMismatch = [bool](Compare-Object -ReferenceObject $observedKinds -DifferenceObject $resultObservedKinds)
        }
        else {
            $observedMismatch = [int]$result.Observed -ne $observedCount
        }
        $recomputedPassed = switch ([string]$rule.Operator) {
            'EvidenceKindPresent' { [string]$rule.Value -in $observedKinds }
            'EvidenceCountAtLeast' { $observedCount -ge [int]$rule.Value }
            default { throw [System.IO.InvalidDataException]::new("Unsupported rule operator '$($rule.Operator)'.") }
        }
        if ([bool]$result.Passed -ne [bool]$recomputedPassed -or
            [string]$result.ReasonCode -cne $(if ($recomputedPassed) { 'RuleSatisfied' } else { 'RuleNotSatisfied' }) -or
            $observedMismatch) {
            throw [System.IO.InvalidDataException]::new("Rule result does not match verified server evidence: $pairKey")
        }
        if ($recomputedPassed) {
            continue
        }

        $identity = "$($canonical.RunId)`n$($result.ServerId)`n$($result.RuleId)"
        $findingId = Get-SsasHealthAdvisoryIdentifier -Kind finding -Identity $identity
        $recommendationId = Get-SsasHealthAdvisoryIdentifier -Kind recommendation -Identity $findingId
        $description = if ($rule.ContainsKey('FindingDescription')) {
            [string]$rule.FindingDescription
        }
        else {
            "The reviewed rule '$($rule.RuleId)' was not satisfied. Review collection coverage and cited evidence."
        }
        $recommendationText = if ($rule.ContainsKey('RecommendationText')) {
            [string]$rule.RecommendationText
        }
        else {
            'Have a qualified reviewer validate the cited evidence and collection context before considering remediation.'
        }
        $finding = [ordered]@{
            FindingId = $findingId
            ServerId = [string]$result.ServerId
            InstanceId = [string]$server.InstanceId
            RuleId = [string]$result.RuleId
            Title = [string]$rule.Title
            Description = $description
            Severity = [string]$rule.Severity
            Confidence = 'Low'
            Status = 'ReviewRequired'
            EvidenceIds = $resultEvidenceIds
        }
        $findings.Add($finding)
        $recommendations.Add([ordered]@{
                RecommendationId = $recommendationId
                FindingId = $findingId
                ServerId = [string]$result.ServerId
                InstanceId = [string]$server.InstanceId
                RuleId = [string]$result.RuleId
                Priority = [string]$priorityBySeverity[[string]$rule.Severity]
                Text = $recommendationText
                ReviewStatus = 'HumanReviewRequired'
                EvidenceIds = $resultEvidenceIds
            })
    }

    $expectedPairCount = $verified.Inventory.Count * $rulesById.Count
    if ($resultPairs.Count -ne $expectedPairCount) {
        throw [System.IO.InvalidDataException]::new('Rule result set does not include exactly one result per inventory server and rule.')
    }
    $findingDocument = [ordered]@{
        FindingSchemaVersion = '1.1.0'
        RunId = [string]$canonical.RunId
        Findings = @($findings.ToArray())
    }
    $recommendationDocument = [ordered]@{
        RecommendationSchemaVersion = '1.1.0'
        RunId = [string]$canonical.RunId
        Recommendations = @($recommendations.ToArray())
    }
    $findingJson = ConvertTo-Json -InputObject $findingDocument -Depth 100
    $recommendationJson = ConvertTo-Json -InputObject $recommendationDocument -Depth 100
    $findingsSchemaPath = Join-Path $PSScriptRoot '../../../schemas/canonical/findings.schema.json'
    $recommendationsSchemaPath = Join-Path $PSScriptRoot '../../../schemas/canonical/recommendations.schema.json'
    try {
        $findingsValid = Test-Json -Json $findingJson -SchemaFile $findingsSchemaPath -ErrorAction Stop
        $recommendationsValid = Test-Json -Json $recommendationJson -SchemaFile $recommendationsSchemaPath -ErrorAction Stop
    }
    catch {
        throw [System.IO.InvalidDataException]::new('Generated findings or recommendations do not match their schema.', $_.Exception)
    }
    if (-not $findingsValid -or -not $recommendationsValid) {
        throw [System.IO.InvalidDataException]::new('Generated findings or recommendations do not match their schema.')
    }

    if (-not $PSCmdlet.ShouldProcess($verified.PackageRoot, 'Write normalized findings and recommendations')) {
        return [pscustomobject]@{
            Status = 'NotStarted'
            RunId = [string]$canonical.RunId
            FindingCount = $findings.Count
            RecommendationCount = $recommendations.Count
            FindingsPath = $null
            RecommendationsPath = $null
        }
    }

    $normalizedRoot = Split-Path -Parent (Get-SsasHealthFullPath -Path $CanonicalPath)
    $findingsPath = Join-Path $normalizedRoot 'findings.json'
    $recommendationsPath = Join-Path $normalizedRoot 'recommendations.json'
    Write-SsasHealthJson -InputObject $findingDocument -Path $findingsPath
    Write-SsasHealthJson -InputObject $recommendationDocument -Path $recommendationsPath
    [pscustomobject]@{
        Status = 'Succeeded'
        RunId = [string]$canonical.RunId
        FindingCount = $findings.Count
        RecommendationCount = $recommendations.Count
        FindingsPath = $findingsPath
        RecommendationsPath = $recommendationsPath
    }
}
