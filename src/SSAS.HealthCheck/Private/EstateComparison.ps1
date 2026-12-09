function Get-SsasHealthComparisonField {
    # Preserve missing fields as null rather than inventing a comparison measurement.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $InputObject,
        [Parameter(Mandatory)]
        [string] $Name
    )

    if ($InputObject -is [System.Collections.IDictionary]) {
        return $InputObject[$Name]
    }
    $property = $InputObject.PSObject.Properties[$Name]
    if ($property) {
        return $property.Value
    }
    $null
}

function ConvertTo-SsasHealthComparisonCount {
    # Validate a present count; null stays unavailable, and invalid values throw.
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Value,
        [Parameter(Mandatory)]
        [string] $FieldName,
        [long] $Minimum = 0
    )

    if ($null -eq $Value -or [string]::IsNullOrWhiteSpace([string]$Value)) {
        return $null
    }
    $parsed = [long]0
    if (-not [long]::TryParse(
            [string]$Value,
            [System.Globalization.NumberStyles]::Integer,
            [System.Globalization.CultureInfo]::InvariantCulture,
            [ref]$parsed
        ) -or $parsed -lt $Minimum) {
        throw [System.IO.InvalidDataException]::new("Comparison field '$FieldName' is not a valid integer.")
    }
    $parsed
}

function ConvertTo-SsasHealthSafeComparisonCsvText {
    # Neutralize spreadsheet-formula prefixes in display text; never evaluate the value.
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Value
    )

    if ($null -eq $Value) {
        return ''
    }
    $text = [string]$Value
    if ($text -match '^[=+\-@\t\r]') {
        return "'$text"
    }
    $text
}

function Get-SsasHealthComparisonPercentile {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [decimal[]] $SortedValues,
        [Parameter(Mandatory)]
        [ValidateRange(0, 1)]
        [decimal] $Percentile
    )

    $position = [decimal]($SortedValues.Count - 1) * $Percentile
    $lowerIndex = [int][Math]::Floor($position)
    $upperIndex = [int][Math]::Ceiling($position)
    if ($lowerIndex -eq $upperIndex) {
        return $SortedValues[$lowerIndex]
    }
    $fraction = $position - $lowerIndex
    $SortedValues[$lowerIndex] + (($SortedValues[$upperIndex] - $SortedValues[$lowerIndex]) * $fraction)
}

function Get-SsasHealthEstatePeerComparison {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object[]] $Profiles
    )

    $metricDefinitions = @(
        [pscustomobject]@{ Name = 'LogicalProcessorCount'; Selector = { param($serverProfile) $serverProfile.HostMetrics.LogicalProcessorCount } },
        [pscustomobject]@{ Name = 'MemoryBytes'; Selector = { param($serverProfile) $serverProfile.HostMetrics.MemoryBytes } },
        [pscustomobject]@{ Name = 'ModelCount'; Selector = { param($serverProfile) $serverProfile.ModelMetrics.ModelCount } },
        [pscustomobject]@{ Name = 'TableCount'; Selector = { param($serverProfile) $serverProfile.ModelMetrics.TableCount } },
        [pscustomobject]@{ Name = 'MeasureCount'; Selector = { param($serverProfile) $serverProfile.ModelMetrics.MeasureCount } },
        [pscustomobject]@{ Name = 'PartitionCount'; Selector = { param($serverProfile) $serverProfile.ModelMetrics.PartitionCount } },
        [pscustomobject]@{ Name = 'RelationshipCount'; Selector = { param($serverProfile) $serverProfile.ModelMetrics.RelationshipCount } }
    )
    $groups = [System.Collections.Generic.Dictionary[string, System.Collections.Generic.List[object]]]::new(
        [System.StringComparer]::Ordinal
    )
    foreach ($serverProfile in $Profiles) {
        $dimensions = $serverProfile.PeerGroupDimensions
        $dimensionValues = @(
            $dimensions.Platform,
            $dimensions.OperatingSystemVersion,
            $dimensions.ModelModeFamily,
            $dimensions.CompatibilityFamily,
            $dimensions.ModelScale
        )
        if (@($dimensionValues | Where-Object { [string]::IsNullOrWhiteSpace([string]$_) }).Count -gt 0) {
            $serverProfile.PeerGroupId = $null
            $serverProfile.PeerGroupStatus = 'NotComparable'
            continue
        }

        $groupKey = ConvertTo-Json -InputObject @(
            $dimensionValues | ForEach-Object { ([string]$_).Trim().ToLowerInvariant() }
        ) -Compress
        $groupHash = [System.Security.Cryptography.SHA256]::HashData(
            [System.Text.Encoding]::UTF8.GetBytes($groupKey)
        )
        $serverProfile.PeerGroupId = 'peer-' + [Convert]::ToHexString($groupHash).ToLowerInvariant().Substring(0, 16)
        $serverProfile.PeerGroupStatus = 'Comparable'
        if (-not $groups.ContainsKey($serverProfile.PeerGroupId)) {
            $groups.Add($serverProfile.PeerGroupId, [System.Collections.Generic.List[object]]::new())
        }
        $groups[$serverProfile.PeerGroupId].Add($serverProfile)
    }

    foreach ($serverProfile in $Profiles) {
        $peerProfiles = if ($serverProfile.PeerGroupStatus -eq 'Comparable') {
            $groups[$serverProfile.PeerGroupId]
        }
        else {
            [System.Collections.Generic.List[object]]::new()
        }
        $checks = foreach ($definition in $metricDefinitions) {
            $value = & $definition.Selector $serverProfile
            $peerValues = @(
                $peerProfiles |
                    ForEach-Object { & $definition.Selector $_ } |
                    Where-Object { $null -ne $_ } |
                    ForEach-Object { [decimal]$_ } |
                    Sort-Object
            )
            $status = 'NotEvaluated'
            $reasonCode = $null
            $lowerFence = $null
            $upperFence = $null
            if ($serverProfile.PeerGroupStatus -ne 'Comparable') {
                $reasonCode = 'MissingPeerGroupDimension'
            }
            elseif ($null -eq $value) {
                $reasonCode = 'MetricUnavailable'
            }
            elseif ($peerValues.Count -lt 4) {
                $reasonCode = 'InsufficientPeerCount'
            }
            else {
                $firstQuartile = Get-SsasHealthComparisonPercentile -SortedValues $peerValues -Percentile 0.25
                $thirdQuartile = Get-SsasHealthComparisonPercentile -SortedValues $peerValues -Percentile 0.75
                $interquartileRange = $thirdQuartile - $firstQuartile
                $lowerFence = $firstQuartile - ([decimal]1.5 * $interquartileRange)
                $upperFence = $thirdQuartile + ([decimal]1.5 * $interquartileRange)
                if ([decimal]$value -lt $lowerFence -or [decimal]$value -gt $upperFence) {
                    $status = 'Outlier'
                    $reasonCode = 'OutsidePeerFences'
                }
                else {
                    $status = 'WithinRange'
                }
            }
            [ordered]@{
                Metric = $definition.Name
                Status = $status
                Value = if ($null -ne $value) { [decimal]$value } else { $null }
                PeerCount = $peerValues.Count
                LowerFence = $lowerFence
                UpperFence = $upperFence
                Method = 'TukeyIqr1.5'
                ReasonCode = $reasonCode
            }
        }
        $serverProfile.OutlierChecks = @($checks)
    }
    @($Profiles)
}

function New-SsasHealthEstateComparisonReport {
    <#
    .SYNOPSIS
    Aggregates verified per-server outputs without estate-relative rescoring.
    .DESCRIPTION
    Revalidates canonical, completeness, rules, triage, and model projections.
    Missing metrics remain null; dynamic HTML/CSV is escaped before publication.
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Low')]
    param(
        [Parameter(Mandatory)]
        [string] $PackageRoot,
        [System.Collections.IDictionary] $CriticalityModifiers = @{}
    )

    $root = Get-SsasHealthFullPath -Path $PackageRoot
    $inventoryPath = Join-Path $root 'inventory.csv'
    $inventory = @(Read-SsasHealthInventory -Path $inventoryPath | Sort-Object ServerId)
    if ($inventory.Count -lt 2) {
        return [pscustomobject]@{
            Status = 'NotApplicable'
            ServerCount = $inventory.Count
            ReportPaths = @()
        }
    }
    if (-not $PSCmdlet.ShouldProcess($root, 'Write descriptive estate comparison reports')) {
        return [pscustomobject]@{
            Status = 'NotStarted'
            ServerCount = $inventory.Count
            ReportPaths = @()
        }
    }

    $normalizedRoot = Join-Path $root 'normalized/1.0.0'
    $inputFiles = [ordered]@{
        Canonical = Join-Path $normalizedRoot 'canonical-evidence.json'
        Completeness = Join-Path $normalizedRoot 'completeness.json'
        RuleResults = Join-Path $normalizedRoot 'rule-results.json'
        ModelInventory = Join-Path $normalizedRoot 'model-inventory.json'
        Triage = Join-Path $normalizedRoot 'triage.json'
    }
    foreach ($inputFile in $inputFiles.GetEnumerator()) {
        if (-not (Test-Path -LiteralPath $inputFile.Value -PathType Leaf)) {
            throw [System.IO.FileNotFoundException]::new("Required estate comparison input is missing: $($inputFile.Value)")
        }
        if ((Get-Item -LiteralPath $inputFile.Value -ErrorAction Stop).Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
            throw [System.IO.InvalidDataException]::new("Estate comparison input cannot be a symbolic link or reparse point: $($inputFile.Key)")
        }
    }

    $schemaRoot = Join-Path $PSScriptRoot '../../../schemas/canonical'
    $schemaChecks = @(
        @{ Path = $inputFiles.Canonical; Schema = (Join-Path $schemaRoot 'canonical-evidence.schema.json'); Name = 'canonical evidence' },
        @{ Path = $inputFiles.Completeness; Schema = (Join-Path $schemaRoot 'completeness.schema.json'); Name = 'completeness' },
        @{ Path = $inputFiles.RuleResults; Schema = (Join-Path $schemaRoot 'rule-results.schema.json'); Name = 'rule results' },
        @{ Path = $inputFiles.ModelInventory; Schema = (Join-Path $schemaRoot 'model-inventory.schema.json'); Name = 'model inventory' },
        @{ Path = $inputFiles.Triage; Schema = (Join-Path $schemaRoot 'triage.schema.json'); Name = 'triage' }
    )
    foreach ($check in $schemaChecks) {
        $schemaValid = $false
        try {
            $schemaValid = Test-Json -LiteralPath $check.Path -SchemaFile $check.Schema -ErrorAction Stop
        }
        catch {
            throw [System.IO.InvalidDataException]::new("Estate comparison $($check.Name) does not match its schema.", $_.Exception)
        }
        if (-not $schemaValid) {
            throw [System.IO.InvalidDataException]::new("Estate comparison $($check.Name) does not match its schema.")
        }
    }

    $verifiedCanonical = Read-SsasHealthVerifiedCanonicalEvidence -CanonicalPath $inputFiles.Canonical
    $canonical = $verifiedCanonical.Canonical
    $completeness = Read-SsasHealthVerifiedCompleteness `
        -CompletenessPath $inputFiles.Completeness `
        -VerifiedCanonical $verifiedCanonical
    $ruleResults = Read-SsasHealthVerifiedRuleResultSet `
        -RuleResultsPath $inputFiles.RuleResults `
        -VerifiedCanonical $verifiedCanonical
    $modelInventory = Read-SsasHealthJson -Path $inputFiles.ModelInventory
    $triage = Read-SsasHealthVerifiedTriage `
        -TriagePath $inputFiles.Triage `
        -Completeness $completeness `
        -RuleResults $ruleResults `
        -CriticalityModifiers $CriticalityModifiers
    $manifest = Read-SsasHealthJson -Path (Join-Path $root 'manifest.json')
    $expectedModelInventory = ConvertTo-SsasHealthModelInventory `
        -RunId ([string]$manifest.RunId) `
        -Evidence @($canonical.Evidence)
    if (-not (Test-SsasHealthCanonicalValueEqual -Expected $expectedModelInventory -Actual $modelInventory)) {
        throw [System.IO.InvalidDataException]::new('Estate comparison model inventory does not match the verified canonical evidence.')
    }
    $modelInventory = $expectedModelInventory
    if ([string]$canonical.RunId -cne [string]$manifest.RunId -or
        [string]$completeness.RunId -cne [string]$manifest.RunId -or
        [string]$modelInventory.RunId -cne [string]$manifest.RunId -or
        [string]$triage.RunId -cne [string]$manifest.RunId) {
        throw [System.IO.InvalidDataException]::new('Estate comparison inputs do not share the verified package RunId and supported triage version.')
    }

    $inventoryByServer = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($server in $inventory) {
        $inventoryByServer.Add([string]$server.ServerId, $server)
    }
    $manifestByEvidenceId = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::Ordinal)
    foreach ($artifact in @($manifest.Artifacts)) {
        $manifestByEvidenceId.Add([string]$artifact.EvidenceId, $artifact)
    }
    if (@($canonical.Evidence).Count -ne $manifestByEvidenceId.Count) {
        throw [System.IO.InvalidDataException]::new('Canonical evidence count differs from the verified manifest.')
    }
    foreach ($record in @($canonical.Evidence)) {
        $artifact = $null
        if (-not $manifestByEvidenceId.TryGetValue([string]$record.EvidenceId, [ref]$artifact) -or
            [string]$record.SourceSha256 -cne [string]$artifact.Sha256 -or
            [string]$record.RelativePath -cne [string]$artifact.RelativePath -or
            [string]$record.ServerId -cne [string]$artifact.ServerId -or
            [string]$record.InstanceId -cne [string]$artifact.InstanceId) {
            throw [System.IO.InvalidDataException]::new("Canonical evidence source does not match its verified manifest entry: $($record.EvidenceId)")
        }
        if (-not [string]::IsNullOrWhiteSpace([string]$record.ServerId) -and
            -not $inventoryByServer.ContainsKey([string]$record.ServerId)) {
            throw [System.IO.InvalidDataException]::new("Canonical evidence references an unknown inventory server: $($record.ServerId)")
        }
    }

    $completenessByServer = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($server in @($completeness.Servers)) {
        if (-not $inventoryByServer.ContainsKey([string]$server.ServerId) -or
            -not $completenessByServer.TryAdd([string]$server.ServerId, $server)) {
            throw [System.IO.InvalidDataException]::new('Completeness contains an unknown or duplicate server.')
        }
    }
    $triageByServer = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($decision in @($triage.Decisions)) {
        if (-not $inventoryByServer.ContainsKey([string]$decision.ServerId) -or
            [string]$decision.Status -notin @('Healthy', 'Review', 'DeepDive', 'Incomplete') -or
            -not $triageByServer.TryAdd([string]$decision.ServerId, $decision)) {
            throw [System.IO.InvalidDataException]::new('Triage contains an unknown, duplicate, or invalid server decision.')
        }
    }
    if ($completenessByServer.Count -ne $inventoryByServer.Count -or $triageByServer.Count -ne $inventoryByServer.Count) {
        throw [System.IO.InvalidDataException]::new('Every inventory server requires completeness and triage entries.')
    }
    foreach ($serverId in $inventoryByServer.Keys) {
        $isComplete = [string]$completenessByServer[$serverId].Status -eq 'Complete'
        if ($isComplete -ne [bool]$triageByServer[$serverId].EvidenceComplete) {
            throw [System.IO.InvalidDataException]::new("Triage status conflicts with verified completeness for server '$serverId'.")
        }
    }

    $modelIds = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    $modelById = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::Ordinal)
    foreach ($model in @($modelInventory.Models)) {
        if (-not $inventoryByServer.ContainsKey([string]$model.ServerId) -or
            -not $modelIds.Add([string]$model.ModelId)) {
            throw [System.IO.InvalidDataException]::new('Model inventory contains an unknown server or duplicate model ID.')
        }
        $modelById.Add([string]$model.ModelId, $model)
    }
    $tableIds = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    $tableById = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::Ordinal)
    foreach ($table in @($modelInventory.Tables)) {
        if (-not $modelById.ContainsKey([string]$table.ModelId) -or
            -not $tableIds.Add([string]$table.TableId)) {
            throw [System.IO.InvalidDataException]::new('Model inventory contains a table with an unknown model or duplicate table ID.')
        }
        $tableById.Add([string]$table.TableId, $table)
    }
    foreach ($entity in @($modelInventory.Measures) + @($modelInventory.Partitions)) {
        if (-not $tableById.ContainsKey([string]$entity.TableId)) {
            throw [System.IO.InvalidDataException]::new('Model inventory contains a measure or partition with an unknown table.')
        }
    }
    foreach ($relationship in @($modelInventory.Relationships)) {
        if (-not $modelById.ContainsKey([string]$relationship.ModelId)) {
            throw [System.IO.InvalidDataException]::new('Model inventory contains a relationship with an unknown model.')
        }
    }

    $rowsetAvailableByServer = @{}
    foreach ($server in $inventory) {
        $rowsetAvailableByServer[[string]$server.ServerId] = @{}
    }
    foreach ($record in @($canonical.Evidence)) {
        if ($record.ServerId -and
            [string]$record.Status -eq 'Succeeded' -and
            [string]$record.ParseStatus -eq 'Parsed' -and
            [string]$record.RelativePath -match '^runs/[^/]+/[^/]+/ssas/dmv/[^/]+/(?<rowset>TMSCHEMA_(MODEL|TABLES|MEASURES|PARTITIONS|RELATIONSHIPS))\.xml$') {
            $rowsetAvailableByServer[[string]$record.ServerId][$Matches.rowset] = $true
        }
    }

    $profiles = foreach ($server in $inventory) {
        $serverId = [string]$server.ServerId
        $serverEvidence = @($canonical.Evidence | Where-Object { [string]$_.ServerId -ceq $serverId })
        $hostRecords = @($serverEvidence | Where-Object {
                [string]$_.RelativePath -match '^runs/[^/]+/[^/]+/host/host-config\.json$' -and
                [string]$_.ParseStatus -eq 'Parsed' -and
                [string]$_.Status -in @('Succeeded', 'Partial')
            })
        if ($hostRecords.Count -gt 1) {
            throw [System.IO.InvalidDataException]::new("Multiple host configuration artifacts exist for server '$serverId'.")
        }
        $osName = $null
        $osVersion = $null
        $osBuild = $null
        $logicalProcessors = $null
        $memoryBytes = $null
        if ($hostRecords.Count -eq 1) {
            $payload = $hostRecords[0].Payload
            $os = @((Get-SsasHealthComparisonField -InputObject $payload -Name 'OperatingSystem')) | Select-Object -First 1
            $computer = @((Get-SsasHealthComparisonField -InputObject $payload -Name 'ComputerSystem')) | Select-Object -First 1
            if ($os) {
                $osName = Get-SsasHealthComparisonField -InputObject $os -Name 'Caption'
                $osVersion = Get-SsasHealthComparisonField -InputObject $os -Name 'Version'
                $osBuild = Get-SsasHealthComparisonField -InputObject $os -Name 'BuildNumber'
            }
            if ($computer) {
                $logicalProcessors = ConvertTo-SsasHealthComparisonCount `
                    -Value (Get-SsasHealthComparisonField -InputObject $computer -Name 'NumberOfLogicalProcessors') `
                    -FieldName 'NumberOfLogicalProcessors' -Minimum 1
                $memoryBytes = ConvertTo-SsasHealthComparisonCount `
                    -Value (Get-SsasHealthComparisonField -InputObject $computer -Name 'TotalPhysicalMemory') `
                    -FieldName 'TotalPhysicalMemory'
            }
        }

        $completenessEntry = $completenessByServer[$serverId]
        $decision = $triageByServer[$serverId]
        $score = if ($null -ne $decision.Score) { [decimal]$decision.Score } else { $null }
        $availableRowsets = $rowsetAvailableByServer[$serverId]
        $serverModels = @($modelInventory.Models | Where-Object { [string]$_.ServerId -ceq $serverId })
        $serverModelIds = @($serverModels | ForEach-Object ModelId)
        $serverTableIds = @($modelInventory.Tables | Where-Object { $_.ModelId -in $serverModelIds } | ForEach-Object TableId)
        $metricValues = [ordered]@{
            LogicalProcessorCount = $logicalProcessors
            MemoryBytes = $memoryBytes
            ModelCount = if ($availableRowsets.ContainsKey('TMSCHEMA_MODEL')) { [long]$serverModels.Count } else { $null }
            TableCount = if ($availableRowsets.ContainsKey('TMSCHEMA_TABLES')) {
                [long]@($modelInventory.Tables | Where-Object { $_.ModelId -in $serverModelIds }).Count
            } else { $null }
            MeasureCount = if ($availableRowsets.ContainsKey('TMSCHEMA_MEASURES')) {
                [long]@($modelInventory.Measures | Where-Object { $_.TableId -in $serverTableIds }).Count
            } else { $null }
            PartitionCount = if ($availableRowsets.ContainsKey('TMSCHEMA_PARTITIONS')) {
                [long]@($modelInventory.Partitions | Where-Object { $_.TableId -in $serverTableIds }).Count
            } else { $null }
            RelationshipCount = if ($availableRowsets.ContainsKey('TMSCHEMA_RELATIONSHIPS')) {
                [long]@($modelInventory.Relationships | Where-Object { $_.ModelId -in $serverModelIds }).Count
            } else { $null }
        }
        $modelAvailability = if ($availableRowsets.Count -eq 0) {
            'Unknown'
        }
        elseif ($availableRowsets.Count -eq 5) {
            'Available'
        }
        else {
            'Partial'
        }
        $modelModeValues = @($serverModels | ForEach-Object ModelMode)
        $modelModeFamily = if ($serverModels.Count -gt 0 -and
            @($modelModeValues | Where-Object { [string]::IsNullOrWhiteSpace([string]$_) }).Count -eq 0) {
            ($modelModeValues | Sort-Object -Unique) -join ','
        }
        else {
            $null
        }
        $compatibilityLevels = @($serverModels | ForEach-Object CompatibilityLevel)
        $compatibilityFamily = if ($serverModels.Count -gt 0 -and
            @($compatibilityLevels | Where-Object { $null -eq $_ }).Count -eq 0) {
            @($compatibilityLevels |
                ForEach-Object { [int][Math]::Floor([decimal]$_ / 100) * 100 } |
                Sort-Object -Unique |
                ForEach-Object { "$_-$(($_ + 99))" }) -join ','
        }
        else {
            $null
        }
        $osVersionFamily = $null
        if ($null -ne $osVersion -and
            [string]$osVersion -match '^(?<family>\d+(?:\.\d+){1,2})(?:\.|$)') {
            $osVersionFamily = $Matches.family
        }
        $modelScale = if ($null -eq $metricValues.TableCount) {
            $null
        }
        elseif ($metricValues.TableCount -eq 0) {
            '0'
        }
        elseif ($metricValues.TableCount -lt 10) {
            '1-9'
        }
        elseif ($metricValues.TableCount -lt 100) {
            '10-99'
        }
        elseif ($metricValues.TableCount -lt 1000) {
            '100-999'
        }
        else {
            '1000+'
        }
        [ordered]@{
            ServerId = $serverId
            InstanceId = [string]$server.InstanceId
            Platform = [string]$server.Platform
            CompletenessStatus = [string]$completenessEntry.Status
            MissingKinds = @($completenessEntry.MissingKinds | Sort-Object -Unique)
            TriageStatus = [string]$decision.Status
            Score = $score
            EvidenceCount = $serverEvidence.Count
            EvidenceIds = @($serverEvidence | ForEach-Object EvidenceId | Sort-Object -Unique)
            HostMetrics = [ordered]@{
                OsName = if ($null -ne $osName) { [string]$osName } else { $null }
                OsVersion = if ($null -ne $osVersion) { [string]$osVersion } else { $null }
                OsBuild = if ($null -ne $osBuild) { [string]$osBuild } else { $null }
                LogicalProcessorCount = $metricValues.LogicalProcessorCount
                MemoryBytes = $metricValues.MemoryBytes
            }
            PeerGroupDimensions = [ordered]@{
                Platform = [string]$server.Platform
                OperatingSystemVersion = $osVersionFamily
                ModelModeFamily = $modelModeFamily
                CompatibilityFamily = $compatibilityFamily
                ModelScale = $modelScale
            }
            ModelInventoryStatus = $modelAvailability
            ModelMetrics = [ordered]@{
                ModelCount = $metricValues.ModelCount
                TableCount = $metricValues.TableCount
                MeasureCount = $metricValues.MeasureCount
                PartitionCount = $metricValues.PartitionCount
                RelationshipCount = $metricValues.RelationshipCount
            }
        }
    }
    $profiles = @(Get-SsasHealthEstatePeerComparison -Profiles @($profiles))

    $metricDefinitions = @(
        [pscustomobject]@{ Name = 'LogicalProcessorCount'; Unit = 'cores'; Selector = { $_.HostMetrics.LogicalProcessorCount } },
        [pscustomobject]@{ Name = 'MemoryBytes'; Unit = 'bytes'; Selector = { $_.HostMetrics.MemoryBytes } },
        [pscustomobject]@{ Name = 'ModelCount'; Unit = 'count'; Selector = { $_.ModelMetrics.ModelCount } },
        [pscustomobject]@{ Name = 'TableCount'; Unit = 'count'; Selector = { $_.ModelMetrics.TableCount } },
        [pscustomobject]@{ Name = 'MeasureCount'; Unit = 'count'; Selector = { $_.ModelMetrics.MeasureCount } },
        [pscustomobject]@{ Name = 'PartitionCount'; Unit = 'count'; Selector = { $_.ModelMetrics.PartitionCount } },
        [pscustomobject]@{ Name = 'RelationshipCount'; Unit = 'count'; Selector = { $_.ModelMetrics.RelationshipCount } }
    )
    $metricSummaries = foreach ($definition in $metricDefinitions) {
        $values = @($profiles | ForEach-Object { & $definition.Selector $_ } | Where-Object { $null -ne $_ } | ForEach-Object { [decimal]$_ } | Sort-Object)
        $observedCount = $values.Count
        $median = $null
        $minimum = $null
        $maximum = $null
        if ($observedCount -gt 0) {
            $minimum = $values[0]
            $maximum = $values[-1]
            $middle = [int][Math]::Floor($observedCount / 2)
            $median = if ($observedCount % 2 -eq 1) {
                $values[$middle]
            }
            else {
                ($values[$middle - 1] + $values[$middle]) / 2
            }
        }
        [ordered]@{
            Metric = $definition.Name
            Unit = $definition.Unit
            ObservedCount = $observedCount
            MissingCount = $profiles.Count - $observedCount
            Minimum = $minimum
            Median = $median
            Maximum = $maximum
        }
    }

    $report = [ordered]@{
        ReportSchemaVersion = '1.1.0'
        RunId = [string]$manifest.RunId
        Scope = 'DescriptiveOnly'
        ServerCount = $profiles.Count
        Profiles = @($profiles)
        MetricSummaries = @($metricSummaries)
    }
    $reportPath = Join-Path $root 'reports/estate-comparison.json'
    $csvPath = Join-Path $root 'reports/estate-comparison.csv'
    $htmlPath = Join-Path $root 'reports/estate-comparison.html'
    $schemaPath = Join-Path $PSScriptRoot '../../../schemas/reports/estate-comparison.schema.json'
    Write-SsasHealthJson -InputObject $report -Path $reportPath
    if (-not (Test-Json -LiteralPath $reportPath -SchemaFile $schemaPath -ErrorAction Stop)) {
        throw [System.IO.InvalidDataException]::new('Generated estate comparison report does not match its schema.')
    }

    @($profiles | ForEach-Object {
            [pscustomobject]@{
                ServerId = $_.ServerId
                InstanceId = ConvertTo-SsasHealthSafeComparisonCsvText -Value $_.InstanceId
                Platform = $_.Platform
                CompletenessStatus = $_.CompletenessStatus
                MissingKinds = $_.MissingKinds -join ';'
                TriageStatus = $_.TriageStatus
                Score = $_.Score
                EvidenceCount = $_.EvidenceCount
                OsName = ConvertTo-SsasHealthSafeComparisonCsvText -Value $_.HostMetrics.OsName
                OsVersion = ConvertTo-SsasHealthSafeComparisonCsvText -Value $_.HostMetrics.OsVersion
                OsBuild = ConvertTo-SsasHealthSafeComparisonCsvText -Value $_.HostMetrics.OsBuild
                LogicalProcessorCount = $_.HostMetrics.LogicalProcessorCount
                MemoryBytes = $_.HostMetrics.MemoryBytes
                PeerGroupId = $_.PeerGroupId
                PeerGroupStatus = $_.PeerGroupStatus
                PeerGroupDimensions = @(
                    $_.PeerGroupDimensions.Platform,
                    $_.PeerGroupDimensions.OperatingSystemVersion,
                    $_.PeerGroupDimensions.ModelModeFamily,
                    $_.PeerGroupDimensions.CompatibilityFamily,
                    $_.PeerGroupDimensions.ModelScale
                ) -join ';'
                OutlierFlags = @($_.OutlierChecks | Where-Object Status -eq 'Outlier' | ForEach-Object Metric) -join ';'
                PeerMetricChecks = @($_.OutlierChecks | ForEach-Object {
                        "$($_.Metric):$($_.Status)" + $(if ($_.ReasonCode) { "($($_.ReasonCode))" })
                    }) -join ';'
                ModelInventoryStatus = $_.ModelInventoryStatus
                ModelCount = $_.ModelMetrics.ModelCount
                TableCount = $_.ModelMetrics.TableCount
                MeasureCount = $_.ModelMetrics.MeasureCount
                PartitionCount = $_.ModelMetrics.PartitionCount
                RelationshipCount = $_.ModelMetrics.RelationshipCount
                EvidenceIds = $_.EvidenceIds -join ';'
            }
        }) | Export-Csv -LiteralPath $csvPath -Encoding utf8 -ErrorAction Stop

    $encodedRunId = [System.Net.WebUtility]::HtmlEncode([string]$report.RunId)
    $profileRows = foreach ($serverProfile in $profiles) {
        $peerGroupText = if ($serverProfile.PeerGroupStatus -eq 'Comparable') {
            "$($serverProfile.PeerGroupId): $($serverProfile.PeerGroupDimensions.OperatingSystemVersion), $($serverProfile.PeerGroupDimensions.ModelModeFamily), $($serverProfile.PeerGroupDimensions.CompatibilityFamily), $($serverProfile.PeerGroupDimensions.ModelScale)"
        }
        else {
            'Not comparable: required peer metadata is unavailable'
        }
        $peerMetricChecks = @(
            foreach ($check in $serverProfile.OutlierChecks) {
                if ($check.Status -eq 'Outlier') {
                    "$($check.Metric): OUTLIER"
                }
                elseif ($check.Status -eq 'NotEvaluated') {
                    "$($check.Metric): not evaluated ($($check.ReasonCode))"
                }
            }
        )
        if ($peerMetricChecks.Count -eq 0) {
            $peerMetricChecks = @('No outliers among evaluated metrics')
        }
        $cells = @(
            $serverProfile.ServerId, $serverProfile.InstanceId, $serverProfile.Platform, $serverProfile.CompletenessStatus,
            $peerGroupText, ($peerMetricChecks -join '; '),
            ($serverProfile.MissingKinds -join ', '), $serverProfile.TriageStatus, $serverProfile.Score,
            $serverProfile.HostMetrics.LogicalProcessorCount, $serverProfile.HostMetrics.MemoryBytes,
            $serverProfile.ModelInventoryStatus, $serverProfile.ModelMetrics.ModelCount, $serverProfile.ModelMetrics.TableCount,
            $serverProfile.ModelMetrics.MeasureCount, $serverProfile.ModelMetrics.PartitionCount, $serverProfile.ModelMetrics.RelationshipCount
        ) | ForEach-Object { [System.Net.WebUtility]::HtmlEncode([string]$_) }
        "<tr><td>$($cells -join '</td><td>')</td></tr>"
    }
    $summaryRows = foreach ($summary in $metricSummaries) {
        $cells = @(
            $summary.Metric, $summary.Unit, $summary.ObservedCount, $summary.MissingCount,
            $summary.Minimum, $summary.Median, $summary.Maximum
        ) | ForEach-Object { [System.Net.WebUtility]::HtmlEncode([string]$_) }
        "<tr><td>$($cells -join '</td><td>')</td></tr>"
    }
    $html = @"
<!doctype html>
<html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
<title>Estate comparison $encodedRunId</title>
<style>body{font:15px system-ui,sans-serif;max-width:1400px;margin:2rem auto;padding:0 1rem;color:#17212b}table{border-collapse:collapse;width:100%;margin:1rem 0}th,td{border:1px solid #ccd4dc;padding:.45rem;text-align:left}th{background:#edf2f7}.notice{padding:1rem;background:#fff4d6}</style></head>
<body><h1>Estate comparison</h1><p>Run: $encodedRunId; servers: $($profiles.Count)</p>
<p class="notice">Descriptive comparison only. Outlier checks use Tukey fences at 1.5 times the IQR and require at least four available peer values. Flags are review signals, not faults or health verdicts. Missing values and unavailable peer metadata remain unknown; they are not zero.</p>
<h2>Server profiles</h2><table><thead><tr><th>Server</th><th>Instance</th><th>Platform</th><th>Completeness</th><th>Peer group</th><th>Outlier checks</th><th>Missing evidence</th><th>Triage</th><th>Score</th><th>Logical processors</th><th>Memory bytes</th><th>Model inventory</th><th>Models</th><th>Tables</th><th>Measures</th><th>Partitions</th><th>Relationships</th></tr></thead><tbody>$($profileRows -join "`n")</tbody></table>
<h2>Observed metric ranges</h2><table><thead><tr><th>Metric</th><th>Unit</th><th>Observed</th><th>Missing</th><th>Minimum</th><th>Median</th><th>Maximum</th></tr></thead><tbody>$($summaryRows -join "`n")</tbody></table>
</body></html>
"@
    [System.IO.File]::WriteAllText($htmlPath, $html, [System.Text.UTF8Encoding]::new($false))

    [pscustomobject]@{
        Status = 'Succeeded'
        ServerCount = $profiles.Count
        ReportPaths = @($reportPath, $csvPath, $htmlPath)
    }
}
