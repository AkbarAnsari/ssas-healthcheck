function Get-SsasHealthCanonicalRuleFieldCatalog {
    [CmdletBinding()]
    param()

    $path = Join-Path $PSScriptRoot '../../../config/rules/canonical-fields-v1.json'
    $schema = Join-Path $PSScriptRoot '../../../schemas/config/canonical-rule-fields.schema.json'
    if (-not (Test-Json -LiteralPath $path -SchemaFile $schema -ErrorAction Stop)) {
        throw [IO.InvalidDataException]::new('Canonical rule field catalog does not match its schema.')
    }
    Read-SsasHealthJson -Path $path
}

function Get-SsasHealthPropertyPathValue {
    [CmdletBinding()]
    param([AllowNull()] [object] $InputObject, [Parameter(Mandatory)] [string] $Path)

    $value = $InputObject
    foreach ($token in ($Path -split '\.')) {
        if ($null -eq $value) { return $null }
        $index = $null
        if ($token -match '^(?<name>[A-Za-z0-9_]+)\[(?<index>\d+)\]$') {
            $name = $Matches.name
            $index = [int]$Matches.index
            $value = if ($value -is [System.Collections.IDictionary]) { $value[$name] } else { $value.PSObject.Properties[$name].Value }
            if ($null -eq $value -or $index -ge @($value).Count) { return $null }
            $value = @($value)[$index]
        }
        else {
            $property = if ($value -is [System.Collections.IDictionary]) {
                if (-not $value.Contains($token)) { $null } else { $value[$token] }
            } else { $value.PSObject.Properties[$token].Value }
            $value = $property
        }
    }
    $value
}

function Get-SsasHealthTypedRuleValue {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [object] $Rule,
        [Parameter(Mandatory)] [object] $EntitySet,
        [Parameter(Mandatory)] [string] $ServerId,
        [Parameter(Mandatory)] [object] $FieldCatalog,
        [switch] $Denominator
    )

    $fieldPath = if ($Denominator) { [string]$Rule.DenominatorField } else { [string]$Rule.Field }
    $entry = @($FieldCatalog.Fields | Where-Object { $_.Entity -ceq $Rule.Entity -and $_.Path -ceq $fieldPath })
    if ($entry.Count -ne 1) { throw [IO.InvalidDataException]::new("Rule '$($Rule.RuleId)' uses an unapproved canonical field '$fieldPath'.") }
    $collectionName = switch ([string]$Rule.Entity) {
        Database { 'DatabaseEntitySet' }
        Session { 'SessionEntitySet' }
        Command { 'CommandEntitySet' }
        default { [string]$Rule.Entity }
    }
    $entities = @($EntitySet.$collectionName | Where-Object {
        ($_.CollectionStatus -ceq 'Succeeded') -and ($_.ServerId -ceq $serverId -or $_.Attributes.ServerId -ceq $serverId)
    })
    if ($Rule.Filter) {
        $filterValues = @($entities | Where-Object {
            (Get-SsasHealthPropertyPathValue -InputObject $_ -Path $Rule.Filter.Field) -ceq $Rule.Filter.Value
        })
        $entities = $filterValues
    }
    @($entities | ForEach-Object { Get-SsasHealthPropertyPathValue -InputObject $_ -Path $fieldPath } | Where-Object { $null -ne $_ })
}

function Test-SsasHealthTypedComparison {
    [CmdletBinding()]
    param([string] $Operator, [AllowNull()] [object] $Observed, [AllowNull()] [object] $Expected)

    switch ($Operator) {
        Equals { [object]::Equals($Observed, $Expected) }
        NotEquals { -not [object]::Equals($Observed, $Expected) }
        { $_ -in @('GreaterThan', 'ThresholdGreaterThan', 'RatioGreaterThan') } { [decimal]$Observed -gt [decimal]$Expected }
        { $_ -in @('GreaterThanOrEqual', 'ThresholdGreaterThanOrEqual', 'RatioGreaterThanOrEqual') } { [decimal]$Observed -ge [decimal]$Expected }
        { $_ -in @('LessThan', 'ThresholdLessThan', 'RatioLessThan') } { [decimal]$Observed -lt [decimal]$Expected }
        { $_ -in @('LessThanOrEqual', 'ThresholdLessThanOrEqual', 'RatioLessThanOrEqual') } { [decimal]$Observed -le [decimal]$Expected }
        Between { $Observed -ge [decimal]@($Expected)[0] -and $Observed -le [decimal]@($Expected)[1] }
        In { $Observed -in @($Expected) }
        NotIn { $Observed -notin @($Expected) }
        Exists { $null -ne $Observed }
        Missing { $null -eq $Observed }
        default { throw [IO.InvalidDataException]::new("Typed operator '$Operator' is not implemented.") }
    }
}

function Invoke-SsasHealthTypedRule {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [object] $Rule,
        [Parameter(Mandatory)] [object] $EntitySet,
        [Parameter(Mandatory)] [object] $Server,
        [Parameter(Mandatory)] [object] $EntitySetsByServer,
        [Parameter(Mandatory)] [object] $FieldCatalog
    )

    $serverId = [string]$Server.ServerId
    $applicable = switch ([string]$Rule.Applicability) {
        Always { $true }
        Platform { @($Rule.Platforms) -contains [string]$Server.Platform }
        SupportedCapability { $null -ne $EntitySet.($Rule.RequiredEntity) }
        PeerGroup { $EntitySetsByServer.Count -ge [int]$Rule.MinimumPeers }
    }
    if (-not $applicable) {
        return [pscustomobject]@{
            Passed = $null; Applicability = 'NotApplicable'; AssessmentStatus = 'NotApplicable'
            Observed = $null; Expected = $Rule.Value; EvidenceIds = @(); ReasonCode = 'RuleNotApplicable'
        }
    }

    $values = @(Get-SsasHealthTypedRuleValue -Rule $Rule -EntitySet $EntitySet -ServerId $serverId -FieldCatalog $FieldCatalog)
    $allEntities = @($EntitySet.($Rule.Entity) | Where-Object {
        $_.CollectionStatus -ceq 'Succeeded' -and ($_.ServerId -ceq $serverId -or $_.Attributes.ServerId -ceq $serverId)
    })
    if ([string]$Rule.Entity -in @('Database', 'Session', 'Command')) {
        $collectionName = switch ($Rule.Entity) { Database {'DatabaseEntitySet'} Session {'SessionEntitySet'} Command {'CommandEntitySet'} }
        $allEntities = @($EntitySet.$collectionName | Where-Object {
            $_.CollectionStatus -ceq 'Succeeded' -and ($_.ServerId -ceq $serverId -or $_.Attributes.ServerId -ceq $serverId)
        })
    }
    $aggregate = if ($Rule.Aggregate) { [string]$Rule.Aggregate } else { 'All' }
    $observed = if ($values.Count -eq 0) {
        $null
    }
    elseif ($aggregate -eq 'Min') { ($values | Measure-Object -Minimum).Minimum }
    elseif ($aggregate -eq 'Max') { ($values | Measure-Object -Maximum).Maximum }
    elseif ($aggregate -eq 'Average') { ($values | Measure-Object -Average).Average }
    elseif ($aggregate -eq 'Sum') { ($values | Measure-Object -Sum).Sum }
    else { @($values) }
    if ($Rule.Operator -in @('Exists', 'Missing')) {
        $exists = $values.Count -gt 0
        $passed = if ($Rule.Operator -ceq 'Exists') { $exists } else { -not $exists }
        return [pscustomobject]@{
            Passed = $passed; Applicability = 'Applicable'; AssessmentStatus = 'Evaluated'
            Observed = [bool]$exists; Expected = $Rule.Value; EvidenceIds = @($allEntities.EvidenceIds | Sort-Object -Unique)
            ReasonCode = if ($passed) { 'RuleSatisfied' } else { 'RuleNotSatisfied' }
        }
    }
    if ($values.Count -eq 0) {
        return [pscustomobject]@{
            Passed = $null; Applicability = 'Applicable'; AssessmentStatus = 'MissingEvidence'
            Observed = $null; Expected = $Rule.Value; EvidenceIds = @(); ReasonCode = 'RuleEvidenceMissing'
        }
    }
    $comparisonValues = @($values)
    if ($Rule.Operator -match '^Ratio') {
        $denominators = @(Get-SsasHealthTypedRuleValue -Rule $Rule -EntitySet $EntitySet -ServerId $serverId -FieldCatalog $FieldCatalog -Denominator)
        if ($denominators.Count -ne $values.Count -or @($denominators | Where-Object { [decimal]$_ -eq 0 }).Count -gt 0) {
            return [pscustomobject]@{
                Passed = $null; Applicability = 'Applicable'; AssessmentStatus = 'MissingEvidence'
                Observed = $null; Expected = $Rule.Value; EvidenceIds = @($allEntities.EvidenceIds | Sort-Object -Unique)
                ReasonCode = 'RuleEvidenceMissing'
            }
        }
        $comparisonValues = for ($index = 0; $index -lt $values.Count; $index++) {
            [decimal]$values[$index] / [decimal]$denominators[$index]
        }
        $observed = @($comparisonValues)
    }
    if ($Rule.Operator -match '^Peer') {
        $peerValues = foreach ($peer in @($EntitySetsByServer.Keys)) {
            if ($peer -ceq $serverId) { continue }
            @(Get-SsasHealthTypedRuleValue -Rule $Rule -EntitySet $EntitySetsByServer[$peer] -ServerId $peer -FieldCatalog $FieldCatalog |
                ForEach-Object { [decimal]$_ })
        }
        if (@($peerValues).Count -lt [int]$Rule.MinimumPeers -or $values.Count -eq 0) {
            return [pscustomobject]@{
                Passed = $null; Applicability = 'NotApplicable'; AssessmentStatus = 'NotApplicable'
                Observed = $null; Expected = $Rule.Value; EvidenceIds = @()
                ReasonCode = 'PeerGroupInsufficient'
            }
        }
        $peerMedian = Get-SsasHealthPeerMedian -Values @($peerValues)
        $observed = [decimal]@($values)[0] / [decimal]$peerMedian
        $comparisonValues = @($observed)
    }
    $checks = @($comparisonValues | ForEach-Object {
        Test-SsasHealthTypedComparison -Operator ($Rule.Operator -replace '^Peer(Greater|Less)ThanRatio$', '$1Than') -Observed $_ -Expected $Rule.Value
    })
    $passed = @($checks | Where-Object { -not $_ }).Count -eq 0
    [pscustomobject]@{
        Passed = $passed; Applicability = 'Applicable'; AssessmentStatus = 'Evaluated'
        Observed = if ($aggregate -eq 'All') { @($comparisonValues) } else { $observed }
        Expected = $Rule.Value; EvidenceIds = @($allEntities.EvidenceIds | Sort-Object -Unique)
        ReasonCode = if ($passed) { 'RuleSatisfied' } else { 'RuleNotSatisfied' }
    }
}

function Get-SsasHealthPeerMedian {
    [CmdletBinding()]
    param([Parameter(Mandatory)] [object[]] $Values)
    $ordered = @($Values | ForEach-Object { [decimal]$_ } | Sort-Object)
    $middle = [int][Math]::Floor($ordered.Count / 2)
    if ($ordered.Count % 2 -eq 1) { $ordered[$middle] } else { ($ordered[$middle - 1] + $ordered[$middle]) / 2 }
}
