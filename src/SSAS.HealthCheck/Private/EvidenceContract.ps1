function Read-SsasHealthEvidenceRequirementCatalog {
    # Validate declarative capability requirements and prevent weakening mandatory baseline sources.
    [CmdletBinding()]
    param()

    $path = Join-Path $PSScriptRoot '../../../config/evidence-requirements.json'
    $schema = Join-Path $PSScriptRoot '../../../schemas/canonical/evidence-requirements.schema.json'
    if (-not (Test-Json -LiteralPath $path -SchemaFile $schema -ErrorAction Stop)) {
        throw [System.IO.InvalidDataException]::new('Evidence requirements do not match their schema.')
    }
    $requirements = Read-SsasHealthJson -Path $path
    $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $catalog = Read-SsasHealthJson -Path (Join-Path $PSScriptRoot '../../../queries/dmv/rowsets.json')
    Assert-SsasHealthDmvQueryCatalog -Catalog $catalog
    $allowedRowsets = @($catalog.Rowsets | ForEach-Object { [string]$_.Rowset })
    $allowedFiles = @(
        'host/host-config.json', 'host/storage-config.json',
        'azure/vm-inventory.json', 'azure/monitor-metrics.json',
        'azure/disks.json', 'azure/network.json', 'azure/extensions.json'
    )
    foreach ($capability in @($requirements.Capabilities)) {
        if (-not $seen.Add([string]$capability.Id)) {
            throw [System.IO.InvalidDataException]::new("Duplicate evidence capability '$($capability.Id)'.")
        }
        $optionalSources = if ($null -ne $capability.OptionalSources) { @($capability.OptionalSources) } else { @() }
        $sources = @($capability.Sources) + $optionalSources
        if (@($sources | Sort-Object -Unique).Count -ne $sources.Count) {
            throw [System.IO.InvalidDataException]::new("Evidence capability '$($capability.Id)' contains duplicate required or optional sources.")
        }
        foreach ($source in $sources) {
            if (($capability.SourceType -eq 'Rowset' -and [string]$source -notin $allowedRowsets) -or
                ($capability.SourceType -eq 'File' -and [string]$source -notin $allowedFiles)) {
                throw [System.IO.InvalidDataException]::new("Unsupported evidence source in capability '$($capability.Id)'.")
            }
        }
    }
    $minimum = @(
        @{ Id = 'ssas/dmv'; Platforms = @('OnPremises', 'AzureVM', 'AzureAnalysisServices'); SourceType = 'Rowset'; Sources = @('DBSCHEMA_CATALOGS', 'DISCOVER_PROPERTIES') },
        @{ Id = 'ssas/model'; Platforms = @('OnPremises', 'AzureVM', 'AzureAnalysisServices'); SourceType = 'Rowset'; Sources = @('TMSCHEMA_MODEL', 'TMSCHEMA_TABLES', 'TMSCHEMA_PARTITIONS') },
        @{ Id = 'host'; Platforms = @('OnPremises', 'AzureVM'); SourceType = 'File'; Sources = @('host/host-config.json', 'host/storage-config.json') },
        @{
            Id = 'azure'; Platforms = @('AzureVM'); SourceType = 'File'
            Sources = @('azure/vm-inventory.json', 'azure/monitor-metrics.json')
            OptionalSources = @('azure/disks.json', 'azure/network.json', 'azure/extensions.json')
        }
    )
    foreach ($required in $minimum) {
        $capability = @($requirements.Capabilities | Where-Object Id -eq $required.Id)
        if ($capability.Count -ne 1 -or $capability[0].SourceType -ne $required.SourceType -or
            @($required.Platforms | Where-Object { $_ -notin @($capability[0].Platforms) }).Count -gt 0) {
            throw [System.IO.InvalidDataException]::new("Missing or invalid required capability '$($required.Id)'.")
        }
        if ($required.Id -eq 'ssas/model') {
            if (@($capability[0].Sources | Where-Object { $_ -notin $required.Sources }).Count -gt 0) {
                throw [System.IO.InvalidDataException]::new('Model capability must use supported model rowsets.')
            }
        }
        elseif ($capability[0].Operator -ne 'All' -or
            @($required.Sources | Where-Object { $_ -notin @($capability[0].Sources) }).Count -gt 0) {
            throw [System.IO.InvalidDataException]::new("Required capability '$($required.Id)' cannot be weakened.")
        }
        if ($required.OptionalSources -and
            @($required.OptionalSources | Where-Object { $_ -notin @($capability[0].OptionalSources) }).Count -gt 0) {
            throw [System.IO.InvalidDataException]::new("Required optional sources for capability '$($required.Id)' cannot be removed.")
        }
    }
    $requirements
}

function Get-SsasHealthCapabilityResult {
    <#
    .SYNOPSIS
    Computes required capability eligibility from a single server's artifact partition.
    .DESCRIPTION
    Only successful sources can satisfy All/Any policies. An observed unsuccessful
    source keeps the capability incomplete; existence alone is never success.
    #>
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

    foreach ($capability in @($Requirements.Capabilities)) {
        if ([string]$Server.Platform -notin @($capability.Platforms)) {
            continue
        }
        $sourceResults = foreach ($source in @($capability.Sources)) {
            $matching = @($Artifacts | Where-Object {
                    $relative = [string]$_.RelativePath
                    if ($capability.SourceType -eq 'Rowset') {
                        $relative -match ('^runs/[^/]+/[^/]+/ssas/dmv/(?:catalog-[0-9]{4,6}/)?' +
                            [regex]::Escape([string]$source) + '\.xml$')
                    }
                    else {
                        $relative -match ('^runs/[^/]+/[^/]+/' + [regex]::Escape([string]$source) + '$')
                    }
                })
            [pscustomobject]@{
                Source = [string]$source
                Present = $matching.Count -gt 0
                Succeeded = $matching.Count -gt 0 -and
                    @($matching | Where-Object { [string]$_.Status -ne 'Succeeded' }).Count -eq 0
                EvidenceIds = @($matching | Where-Object Status -eq 'Succeeded' | ForEach-Object EvidenceId)
            }
        }
        $optionalSources = if ($null -ne $capability.OptionalSources) { @($capability.OptionalSources) } else { @() }
        $optionalSourceResults = foreach ($source in $optionalSources) {
            $matching = @($Artifacts | Where-Object {
                    $relative = [string]$_.RelativePath
                    $relative -match ('^runs/[^/]+/[^/]+/' + [regex]::Escape([string]$source) + '$')
                })
            [pscustomobject]@{
                Source = [string]$source
                Present = $matching.Count -gt 0
                Succeeded = $matching.Count -gt 0 -and
                    @($matching | Where-Object { [string]$_.Status -ne 'Succeeded' }).Count -eq 0
                EvidenceIds = @($matching | Where-Object Status -eq 'Succeeded' | ForEach-Object EvidenceId)
            }
        }
        $allSourceResults = @($sourceResults) + @($optionalSourceResults)
        $successful = @($sourceResults | Where-Object Succeeded).Count
        $failedPresent = @($allSourceResults | Where-Object { $_.Present -and -not $_.Succeeded }).Count -gt 0
        $complete = -not $failedPresent -and $(if ($capability.Operator -eq 'All') {
                $successful -eq $sourceResults.Count
            } else {
                $successful -gt 0
            })
        $status = if ($complete) { 'Complete' } else { 'Incomplete' }
        $evidenceIds = @($allSourceResults | ForEach-Object EvidenceIds | Sort-Object -Unique)
        $capabilityResult = [ordered]@{
            Id = [string]$capability.Id
            Status = $status
            EvidenceIds = $evidenceIds
        }
        if ([string]$capability.Id -ceq 'ssas/model' -and -not [string]::IsNullOrWhiteSpace($PackageRoot)) {
            $modelAssessment = Get-SsasHealthModelCapabilityAssessment `
                -PackageRoot $PackageRoot -Server $Server -Artifacts $Artifacts
            if ([string]$modelAssessment.Status -in @('NotApplicable', 'Incomplete')) {
                $capabilityResult.Status = [string]$modelAssessment.Status
                $capabilityResult.EvidenceIds = @($evidenceIds + @($modelAssessment.EvidenceIds) | Sort-Object -Unique)
            }
            if ($null -ne $modelAssessment.ServerMode) {
                $capabilityResult.ServerMode = [string]$modelAssessment.ServerMode
            }
            $capabilityResult.CompatibilityLevels = @($modelAssessment.CompatibilityLevels)
            if ($modelAssessment.ReasonCode) {
                $capabilityResult.ReasonCode = [string]$modelAssessment.ReasonCode
                $capabilityResult.Reason = [string]$modelAssessment.Reason
            }
        }
        [pscustomobject]$capabilityResult
    }
}

function Get-SsasHealthRuleObservedKind {
    # Derive rule-visible kinds from successful same-server artifacts and complete capabilities.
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

    $capabilityIds = @($Requirements.Capabilities | ForEach-Object Id)
    $kinds = @($Artifacts | Where-Object { $_.Status -eq 'Succeeded' -and $_.Kind -notin $capabilityIds } |
            ForEach-Object Kind)
    $kinds += @(Get-SsasHealthCapabilityResult -Server $Server -Artifacts $Artifacts `
            -Requirements $Requirements -PackageRoot $PackageRoot |
            Where-Object Status -eq 'Complete' | ForEach-Object Id)
    @($kinds | Sort-Object -Unique)
}

function Read-SsasHealthSourceStatusDocument {
    # Require schema-valid identity and non-contradictory outcomes; absent status is not success.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Path,
        [Parameter(Mandatory)]
        [string] $SchemaName,
        [Parameter(Mandatory)]
        [string] $RunId,
        [Parameter(Mandatory)]
        [string] $ServerId,
        [Parameter(Mandatory)]
        [string] $InstanceId
    )

    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        return $null
    }
    $schema = Join-Path $PSScriptRoot "../../../schemas/raw/$SchemaName"
    if (-not (Test-Json -LiteralPath $Path -SchemaFile $schema -ErrorAction Stop)) {
        throw [System.IO.InvalidDataException]::new('Source status document does not match its schema.')
    }
    $document = Read-SsasHealthJson -Path $Path
    if ([string]$document.RunId -cne $RunId -or [string]$document.ServerId -cne $ServerId -or
        [string]$document.InstanceId -cne $InstanceId) {
        throw [System.IO.InvalidDataException]::new('Source status identity does not match the inventory.')
    }
    if ($SchemaName -eq 'ssas-dmv-collector-status.schema.json') {
        $catalog = Read-SsasHealthJson -Path (Join-Path $PSScriptRoot '../../../queries/dmv/rowsets.json')
        Assert-SsasHealthDmvQueryCatalog -Catalog $catalog
        $rowsetDefinitions = @{}
        foreach ($entry in @($catalog.Rowsets)) {
            $rowsetDefinitions[[string]$entry.Rowset] = [bool]$entry.Required
        }
        $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
        foreach ($row in @($document.Rowsets)) {
            $name = [string]$row.Rowset
            $key = "$name`n$($row.CatalogId)"
            if (-not $rowsetDefinitions.ContainsKey($name) -or -not $seen.Add($key) -or
                [bool]$row.Required -ne $rowsetDefinitions[$name] -or
                [string]$row.SourceCommandId -cne "DMV-$name-v1") {
                throw [System.IO.InvalidDataException]::new('DMV collector outcome has an unknown, duplicate or incorrectly required rowset.')
            }
            if ([string]$row.Status -eq 'NotApplicable' -and [string]::IsNullOrWhiteSpace([string]$row.ErrorMessage)) {
                throw [System.IO.InvalidDataException]::new('An unsupported DMV rowset requires a reason.')
            }
            if ([string]$document.Status -eq 'Succeeded' -and
                ([string]$row.Status -eq 'Failed' -or ($row.Required -and [string]$row.Status -ne 'Succeeded'))) {
                throw [System.IO.InvalidDataException]::new('DMV collector success contradicts its rowset outcomes.')
            }
        }
    }
    $document
}

function Get-SsasHealthArtifactSourceStatus {
    <#
    .SYNOPSIS
    Derives artifact eligibility from validated source payloads and collector outcomes.
    .DESCRIPTION
    Reads evidence only. Identity, row counts, source hashes and state must agree;
    missing/unusable evidence remains non-successful or throws on invalid claims.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $PackageRoot,
        [Parameter(Mandatory)]
        [string] $RelativePath,
        [Parameter(Mandatory)]
        [string] $RunId,
        [Parameter(Mandatory)]
        [ValidateSet('Direct', 'OfflineExport')]
        [string] $CollectionMode,
        [AllowEmptyString()]
        [string] $ServerId,
        [AllowEmptyString()]
        [string] $InstanceId
    )

    if ($RelativePath -eq 'inventory.csv') {
        return 'Succeeded'
    }
    if ([string]::IsNullOrWhiteSpace($ServerId)) {
        return 'Partial'
    }
    $path = Join-Path $PackageRoot $RelativePath
    $serverRoot = Join-Path $PackageRoot "runs/$RunId/$ServerId"
    $localPath = $RelativePath.Substring("runs/$RunId/$ServerId/".Length)
    $status = 'Partial'
    $collectorName = $null
    if ($localPath -match '^deepdive/dmv-snapshots-[0-9a-f]{32}\.json$') {
        $source = Read-SsasHealthSourceStatusDocument -Path $path -SchemaName 'ssas-dmv-snapshots.schema.json' `
            -RunId $RunId -ServerId $ServerId -InstanceId $InstanceId
        if ($CollectionMode -cne $source.CollectionMode -or
            (Get-Item -LiteralPath $path -ErrorAction Stop).Length -gt $source.MaximumOutputBytes) {
            throw [System.IO.InvalidDataException]::new('DMV snapshot collection mode or byte limit does not match the package artifact.')
        }
        Assert-SsasHealthDmvSnapshotEvidence -Evidence $source -RelativePath $RelativePath `
            -RunId $RunId -ServerId $ServerId -InstanceId $InstanceId
        return [string]$source.Status
    }
    elseif ($localPath -match '^ssas/dmv/(?:catalog-[0-9]{4,6}/)?([^/]+)\.xml$') {
        $rowset = $Matches[1]
        $collectorName = 'SSASDmv'
        $statusPath = Join-Path $serverRoot 'ssas/dmv/collector-status.json'
        $source = Read-SsasHealthSourceStatusDocument -Path $statusPath -SchemaName 'ssas-dmv-collector-status.schema.json' `
            -RunId $RunId -ServerId $ServerId -InstanceId $InstanceId
        if ($source) {
            $rows = @($source.Rowsets | Where-Object {
                    [string]$_.Rowset -eq $rowset -and
                    $(if ($localPath -match '^ssas/dmv/(catalog-[0-9]{4,6})/') {
                            [string]$_.CatalogId -ceq $Matches[1]
                        } else {
                            [string]::IsNullOrWhiteSpace([string]$_.CatalogId)
                        })
                })
            if ($rows.Count -eq 1) {
                $row = $rows[0]
                if ([string]$row.Status -eq 'NotApplicable') {
                    throw [System.IO.InvalidDataException]::new("A not-applicable DMV rowset cannot have an output artifact: '$RelativePath'.")
                }
                if ([string]$row.Status -eq 'Succeeded') {
                    if ([string]::IsNullOrWhiteSpace([string]$row.Sha256) -or
                        [string]$row.Sha256 -cne (Get-SsasHealthSha256 -Path $path)) {
                        throw [System.IO.InvalidDataException]::new("DMV rowset status hash does not match '$RelativePath'.")
                    }
                    $settings = [System.Xml.XmlReaderSettings]::new()
                    $settings.DtdProcessing = [System.Xml.DtdProcessing]::Prohibit
                    $settings.XmlResolver = $null
                    $reader = [System.Xml.XmlReader]::Create($path, $settings)
                    try {
                        $xml = [System.Xml.XmlDocument]::new()
                        $xml.XmlResolver = $null
                        $xml.Load($reader)
                    }
                    finally {
                        $reader.Dispose()
                    }
                    $roots = @($xml.SelectNodes("//*[local-name()='root']"))
                    $xmlRows = @($xml.SelectNodes("//*[local-name()='row']"))
                    if ($roots.Count -eq 0 -or $xmlRows.Count -ne [int]$row.RowCount) {
                        throw [System.IO.InvalidDataException]::new("DMV rowset shape or row count does not match '$RelativePath'.")
                    }
                }
                $status = [string]$row.Status
                if ($status -eq 'Succeeded' -and [int]$row.RowCount -eq 0 -and
                    $rowset -in @('DBSCHEMA_CATALOGS', 'DISCOVER_PROPERTIES', 'TMSCHEMA_MODEL', 'TMSCHEMA_TABLES', 'TMSCHEMA_PARTITIONS')) {
                    $status = 'Partial'
                }
                if ($status -ne 'Failed' -and [string]$source.Status -ne 'Succeeded') {
                    $status = [string]$source.Status
                }
            }
            elseif ($rows.Count -gt 1) {
                throw [System.IO.InvalidDataException]::new("Duplicate DMV outcome for '$RelativePath'.")
            }
        }
    }
    elseif ($localPath -eq 'host/host-config.json') {
        $collectorName = 'WindowsHost'
        $source = Read-SsasHealthSourceStatusDocument -Path $path -SchemaName 'windows-host-config.schema.json' `
            -RunId $RunId -ServerId $ServerId -InstanceId $InstanceId
        $status = [string]$source.Status
        foreach ($name in @('operating-system', 'computer-system', 'processors', 'volumes')) {
            $components = @($source.Components | Where-Object { $_.Component -eq $name })
            if ($status -eq 'Succeeded' -and ($components.Count -ne 1 -or $components[0].Status -ne 'Succeeded' -or
                [int]$components[0].RecordCount -lt 1 -or -not $components[0].Required)) {
                $status = 'Partial'
            }
        }
        if ($status -eq 'Succeeded' -and (@($source.OperatingSystem).Count -eq 0 -or
                @($source.ComputerSystem).Count -eq 0 -or @($source.Processors).Count -eq 0)) {
            $status = 'Partial'
        }
        if ($status -eq 'Succeeded' -and @($source.Components | Where-Object Status -eq 'Failed').Count -gt 0) {
            $status = 'Partial'
        }
    }
    elseif ($localPath -eq 'host/storage-config.json') {
        $collectorName = 'WindowsHost'
        $source = Read-SsasHealthSourceStatusDocument -Path $path -SchemaName 'windows-storage-config.schema.json' `
            -RunId $RunId -ServerId $ServerId -InstanceId $InstanceId
        $status = [string]$source.Status
        if ($status -eq 'Succeeded' -and @($source.Volumes).Count -eq 0) {
            $status = 'Partial'
        }
    }
    elseif ($localPath -eq 'ssas/config/config-summary.json') {
        $collectorName = 'SSASConfig'
        $source = Read-SsasHealthSourceStatusDocument -Path $path -SchemaName 'ssas-config-evidence.schema.json' `
            -RunId $RunId -ServerId $ServerId -InstanceId $InstanceId
        $status = [string]$source.Status
    }
    else {
        $schema = Get-SsasHealthRawEvidenceSchemaPath -RelativePath $RelativePath
        if ($schema) {
            $source = Read-SsasHealthSourceStatusDocument -Path $path -SchemaName ([System.IO.Path]::GetFileName($schema)) `
                -RunId $RunId -ServerId $ServerId -InstanceId $InstanceId
            $status = [string]$source.Status
        }
        $collectorName = switch -Regex ($localPath) {
            '^ssas/dmv/' { 'SSASDmv'; break }
            '^host/' { 'WindowsHost'; break }
            '^azure/' { 'AzureEvidence'; break }
            '^jobs/' { 'SQLAgent'; break }
            '^perf/deep-dive/' { 'DeepDivePerfMon'; break }
            '^perf/' { 'PerfMon'; break }
            '^xevents/ssas-' { 'SSASXEvents'; break }
            '^xevents/sqlserver-' { 'SqlServerXEvents'; break }
        }
    }

    if ($collectorName) {
        if ($collectorName -eq 'WindowsHost' -and $localPath -in @('host/host-config.json', 'host/storage-config.json')) {
            $hostStatus = Read-SsasHealthSourceStatusDocument -Path (Join-Path $serverRoot 'host/collector-status.json') `
                -SchemaName 'windows-host-collector-status.schema.json' -RunId $RunId -ServerId $ServerId -InstanceId $InstanceId
            if (-not $hostStatus -and $status -eq 'Succeeded') {
                $status = 'Partial'
            }
            elseif ($hostStatus -and [string]$hostStatus.Status -ne 'Succeeded' -and $status -ne 'Failed') {
                $status = [string]$hostStatus.Status
            }
            elseif ($hostStatus -and $status -eq 'Succeeded') {
                foreach ($name in @('operating-system', 'computer-system', 'processors', 'volumes')) {
                    $components = @($hostStatus.Components | Where-Object { $_.Component -eq $name })
                    if ($components.Count -ne 1 -or $components[0].Status -ne 'Succeeded' -or
                        [int]$components[0].RecordCount -lt 1 -or -not $components[0].Required) {
                        $status = 'Partial'
                    }
                }
                if (@($hostStatus.Components | Where-Object Status -eq 'Failed').Count -gt 0) {
                    $status = 'Partial'
                }
            }
        }
        $runStatus = Read-SsasHealthSourceStatusDocument -Path (Join-Path $serverRoot 'collection-status.json') `
            -SchemaName 'direct-run-status.schema.json' -RunId $RunId -ServerId $ServerId -InstanceId $InstanceId
        if ($runStatus) {
            $outcomes = @($runStatus.Collectors | Where-Object Collector -eq $collectorName)
            if ($outcomes.Count -ne 1) {
                throw [System.IO.InvalidDataException]::new("Direct collection outcome is missing or duplicated for '$collectorName'.")
            }
            $outcome = [string]$outcomes[0].Status
            if ($outcome -ne 'Succeeded' -and $status -ne 'Failed') {
                $status = if ($outcome -eq 'Failed') { 'Failed' } else { 'Partial' }
            }
        }
    }
    if ($status -notin @('Succeeded', 'Partial', 'Failed', 'NotApplicable', 'Excluded')) {
        throw [System.IO.InvalidDataException]::new("Unsupported source status for '$RelativePath'.")
    }
    $status
}
