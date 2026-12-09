function Get-SsasHealthModelRowField {
    # Read a selected DMV field from either dictionary or object row representations.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Row,
        [Parameter(Mandatory)]
        [string] $Name
    )

    if ($Row -is [System.Collections.IDictionary]) {
        if ($Row.Contains($Name)) {
            return $Row[$Name]
        }
        return $null
    }

    $property = $Row.PSObject.Properties[$Name]
    if ($property) {
        return $property.Value
    }
    $null
}

function ConvertTo-SsasHealthModelInventory {
    <#
    .SYNOPSIS
    Derives limited model entities from same-server catalog-scoped canonical rowsets.
    .DESCRIPTION
    Callers supply verified canonical evidence. Stable IDs use server/catalog
    aliases and engine references, not source names; malformed present rows throw.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $RunId,
        [Parameter(Mandatory)]
        [object[]] $Evidence
    )

    $groups = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($record in $Evidence) {
        if ([string]$record.RelativePath -notmatch '^runs/[^/]+/(?<server>[^/]+)/ssas/dmv/(?<catalog>catalog-[0-9]{4,6})/(?<rowset>TMSCHEMA_(MODEL|TABLES|MEASURES|PARTITIONS|RELATIONSHIPS))\.xml$') {
            continue
        }

        $serverId = [string]$record.ServerId
        if ([string]::IsNullOrWhiteSpace($serverId) -or $serverId -ne $Matches.server) {
            throw [System.IO.InvalidDataException]::new('Catalog-scoped DMV evidence has an invalid server association.')
        }
        if ($record.Status -ne 'Succeeded') {
            continue
        }
        if ($record.ParseStatus -ne 'Parsed') {
            throw [System.IO.InvalidDataException]::new("Catalog-scoped DMV evidence '$($record.RelativePath)' is not successfully parsed.")
        }

        $key = "$serverId/$($Matches.catalog)"
        if (-not $groups.ContainsKey($key)) {
            $groups.Add($key, [ordered]@{
                ServerId = $serverId
                CatalogDirectory = $Matches.catalog
                Rowsets = @{}
            })
        }
        $group = $groups[$key]
        $rowset = $Matches.rowset
        if ($group.Rowsets.ContainsKey($rowset)) {
            throw [System.IO.InvalidDataException]::new("Duplicate catalog-scoped DMV rowset '$rowset' for '$key'.")
        }

        $rows = @($record.Payload)
        foreach ($row in $rows) {
            if ($row -isnot [System.Collections.IDictionary] -and $row -isnot [System.Management.Automation.PSCustomObject]) {
                throw [System.IO.InvalidDataException]::new("DMV rowset '$rowset' contains a non-object row.")
            }
        }
        $group.Rowsets[$rowset] = [pscustomobject]@{
            EvidenceId = [string]$record.EvidenceId
            Rows = $rows
        }
    }

    $models = [System.Collections.Generic.List[object]]::new()
    $tables = [System.Collections.Generic.List[object]]::new()
    $measures = [System.Collections.Generic.List[object]]::new()
    $partitions = [System.Collections.Generic.List[object]]::new()
    $relationships = [System.Collections.Generic.List[object]]::new()

    foreach ($group in @($groups.Values | Sort-Object ServerId, CatalogDirectory)) {
        $modelIdBytes = [System.Security.Cryptography.SHA256]::HashData(
            [System.Text.Encoding]::UTF8.GetBytes("$($group.ServerId)/$($group.CatalogDirectory)")
        )
        $modelId = 'model-' + [Convert]::ToHexString($modelIdBytes).ToLowerInvariant().Substring(0, 20)
        $sourceEvidenceIds = @(
            foreach ($rowset in @($group.Rowsets.Keys | Sort-Object)) {
                [string]$group.Rowsets[$rowset].EvidenceId
            }
        )
        $modelRow = if ($group.Rowsets.ContainsKey('TMSCHEMA_MODEL')) {
            @($group.Rowsets.TMSCHEMA_MODEL.Rows) | Select-Object -First 1
        }
        else {
            $null
        }
        $modelName = if ($modelRow) { [string](Get-SsasHealthModelRowField -Row $modelRow -Name 'Name') } else { $null }
        $defaultMode = if ($modelRow) { Get-SsasHealthModelRowField -Row $modelRow -Name 'DefaultMode' } else { $null }
        $modelMode = if ($null -ne $defaultMode) {
            [string]$defaultMode
        }
        else {
            $null
        }
        $compatibilityLevel = $null
        $compatibilityValue = if ($modelRow) {
            Get-SsasHealthModelRowField -Row $modelRow -Name 'CompatibilityLevel'
        }
        if ($null -ne $compatibilityValue -and -not [string]::IsNullOrWhiteSpace([string]$compatibilityValue)) {
            $parsedCompatibilityLevel = 0
            if (-not [int]::TryParse(
                    [string]$compatibilityValue,
                    [System.Globalization.NumberStyles]::None,
                    [System.Globalization.CultureInfo]::InvariantCulture,
                    [ref]$parsedCompatibilityLevel
                ) -or $parsedCompatibilityLevel -lt 0) {
                throw [System.IO.InvalidDataException]::new('TMSCHEMA_MODEL contains an invalid compatibility level.')
            }
            $compatibilityLevel = $parsedCompatibilityLevel
        }
        $models.Add([ordered]@{
            ModelId = $modelId
            ServerId = [string]$group.ServerId
            ModelName = $modelName
            CompatibilityLevel = $compatibilityLevel
            ModelMode = $modelMode
            EvidenceIds = $sourceEvidenceIds
        })

        $tableIds = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
        if ($group.Rowsets.ContainsKey('TMSCHEMA_TABLES')) {
            $source = $group.Rowsets.TMSCHEMA_TABLES.EvidenceId
            foreach ($row in $group.Rowsets.TMSCHEMA_TABLES.Rows) {
                $id = [string](Get-SsasHealthModelRowField -Row $row -Name 'ID')
                if ([string]::IsNullOrWhiteSpace($id)) {
                    throw [System.IO.InvalidDataException]::new('TMSCHEMA_TABLES contains a row without an ID.')
                }
                if (-not $tableIds.Add($id)) {
                    throw [System.IO.InvalidDataException]::new("TMSCHEMA_TABLES contains duplicate ID '$id'.")
                }
                $tables.Add([ordered]@{
                    TableId = "$modelId/table/$id"
                    ModelId = $modelId
                    TableName = if ($null -ne (Get-SsasHealthModelRowField -Row $row -Name 'Name')) {
                        [string](Get-SsasHealthModelRowField -Row $row -Name 'Name')
                    }
                    else { $null }
                    EvidenceIds = @([string]$source)
                })
            }
        }

        if ($group.Rowsets.ContainsKey('TMSCHEMA_MEASURES')) {
            $source = $group.Rowsets.TMSCHEMA_MEASURES.EvidenceId
            foreach ($row in $group.Rowsets.TMSCHEMA_MEASURES.Rows) {
                $id = [string](Get-SsasHealthModelRowField -Row $row -Name 'ID')
                $tableId = [string](Get-SsasHealthModelRowField -Row $row -Name 'TableID')
                if ([string]::IsNullOrWhiteSpace($id) -or [string]::IsNullOrWhiteSpace($tableId)) {
                    throw [System.IO.InvalidDataException]::new('TMSCHEMA_MEASURES contains a row without ID or TableID.')
                }
                $measures.Add([ordered]@{
                    MeasureId = "$modelId/measure/$id"
                    TableId = "$modelId/table/$tableId"
                    MeasureName = if ($null -ne (Get-SsasHealthModelRowField -Row $row -Name 'Name')) {
                        [string](Get-SsasHealthModelRowField -Row $row -Name 'Name')
                    }
                    else { $null }
                    EvidenceIds = @([string]$source)
                })
            }
        }

        if ($group.Rowsets.ContainsKey('TMSCHEMA_PARTITIONS')) {
            $source = $group.Rowsets.TMSCHEMA_PARTITIONS.EvidenceId
            foreach ($row in $group.Rowsets.TMSCHEMA_PARTITIONS.Rows) {
                $id = [string](Get-SsasHealthModelRowField -Row $row -Name 'ID')
                $tableId = [string](Get-SsasHealthModelRowField -Row $row -Name 'TableID')
                if ([string]::IsNullOrWhiteSpace($id) -or [string]::IsNullOrWhiteSpace($tableId)) {
                    throw [System.IO.InvalidDataException]::new('TMSCHEMA_PARTITIONS contains a row without ID or TableID.')
                }
                $partitions.Add([ordered]@{
                    PartitionId = "$modelId/partition/$id"
                    TableId = "$modelId/table/$tableId"
                    StorageMode = if ($null -ne (Get-SsasHealthModelRowField -Row $row -Name 'Mode')) {
                        [string](Get-SsasHealthModelRowField -Row $row -Name 'Mode')
                    }
                    else { $null }
                    State = if ($null -ne (Get-SsasHealthModelRowField -Row $row -Name 'State')) {
                        [string](Get-SsasHealthModelRowField -Row $row -Name 'State')
                    }
                    else { $null }
                    EvidenceIds = @([string]$source)
                })
            }
        }

        if ($group.Rowsets.ContainsKey('TMSCHEMA_RELATIONSHIPS')) {
            $source = $group.Rowsets.TMSCHEMA_RELATIONSHIPS.EvidenceId
            foreach ($row in $group.Rowsets.TMSCHEMA_RELATIONSHIPS.Rows) {
                $id = [string](Get-SsasHealthModelRowField -Row $row -Name 'ID')
                if ([string]::IsNullOrWhiteSpace($id)) {
                    throw [System.IO.InvalidDataException]::new('TMSCHEMA_RELATIONSHIPS contains a row without an ID.')
                }
                $isActive = $null
                $isActiveValue = Get-SsasHealthModelRowField -Row $row -Name 'IsActive'
                if ($null -ne $isActiveValue) {
                    $value = [string]$isActiveValue
                    if ($value -match '^(?i:true|1)$') {
                        $isActive = $true
                    }
                    elseif ($value -match '^(?i:false|0)$') {
                        $isActive = $false
                    }
                    else {
                        throw [System.IO.InvalidDataException]::new('TMSCHEMA_RELATIONSHIPS contains an invalid IsActive value.')
                    }
                }
                $relationships.Add([ordered]@{
                    RelationshipId = "$modelId/relationship/$id"
                    ModelId = $modelId
                    IsActive = $isActive
                    EvidenceIds = @([string]$source)
                })
            }
        }
    }

    [ordered]@{
        SchemaVersion = '1.0.0'
        RunId = $RunId
        Models = @($models.ToArray())
        Tables = @($tables.ToArray())
        Measures = @($measures.ToArray())
        Partitions = @($partitions.ToArray())
        Relationships = @($relationships.ToArray())
    }
}
