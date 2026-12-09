function Get-SsasHealthCanonicalEntityIdentity {
    [CmdletBinding()]
    param([string] $Seed, [string] $Type)
    $bytes = [Text.Encoding]::UTF8.GetBytes("$Type`n$Seed")
    "$Type-" + [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($bytes)).ToLowerInvariant().Substring(0, 24)
}

function ConvertTo-SsasHealthCanonicalEntityRecord {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $EntityType,
        [Parameter(Mandatory)] [object] $Evidence,
        [Parameter(Mandatory)] [string] $Seed,
        [AllowNull()] [object] $Attributes,
        [AllowNull()] [string] $ObservedAtUtc,
        [Parameter(Mandatory)] [object] $ManifestArtifact
    )

    [ordered]@{
        EntityId = Get-SsasHealthCanonicalEntityIdentity -Seed "$($Evidence.EvidenceId)`n$Seed" -Type $EntityType
        EntityType = $EntityType
        RunId = [string]$Evidence.RunId
        ServerId = $Evidence.ServerId
        InstanceId = $Evidence.InstanceId
        EvidenceIds = @([string]$Evidence.EvidenceId)
        SourceIdentity = [ordered]@{
            RelativePath = [string]$Evidence.RelativePath
            CollectorName = $Evidence.CollectorName
            CollectionMode = [string]$Evidence.CollectionMode
        }
        CollectionStatus = [string]$Evidence.Status
        ObservedAtUtc = if ([string]::IsNullOrWhiteSpace($ObservedAtUtc)) { $null } else { $ObservedAtUtc }
        Provenance = [ordered]@{
            SourceSha256 = [string]$Evidence.SourceSha256
            SchemaVersion = if ([string]::IsNullOrWhiteSpace([string]$Evidence.Payload.SchemaVersion)) { 'Unspecified' } else { [string]$Evidence.Payload.SchemaVersion }
            TimestampStatus = [string]$Evidence.TimestampStatus
            PrivacyPolicyVersion = [string]$ManifestArtifact.PrivacyPolicyVersion
        }
        Attributes = $Attributes
    }
}

function ConvertTo-SsasHealthCanonicalEntitySet {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [object] $CanonicalEvidence,
        [Parameter(Mandatory)] [object] $Manifest
    )

    $collections = [ordered]@{}
    foreach ($type in @('Server', 'Platform', 'Instance', 'Database', 'Model', 'Configuration', 'Processing', 'Session', 'Command', 'LockAndWait', 'PerformanceSample', 'AzureMetric', 'XEvent', 'SqlAgentExecution', 'Finding', 'Recommendation')) {
        $collections[$type] = [Collections.Generic.List[object]]::new()
    }
    $artifactById = @{}
    foreach ($artifact in @($Manifest.Artifacts)) { $artifactById[[string]$artifact.EvidenceId] = $artifact }
    $add = {
        param($Type, $Evidence, $Seed, $Attributes, $ObservedAtUtc)
        $collections[$Type].Add((ConvertTo-SsasHealthCanonicalEntityRecord -EntityType $Type -Evidence $Evidence -Seed $Seed `
                    -Attributes $Attributes -ObservedAtUtc $ObservedAtUtc -ManifestArtifact $artifactById[[string]$Evidence.EvidenceId]))
    }

    foreach ($evidence in @($CanonicalEvidence.Evidence)) {
        $payload = $evidence.Payload
        $path = [string]$evidence.RelativePath
        $observed = [string]$evidence.CollectedAtUtc
        if (-not $observed -and $payload.CapturedAtUtc) { $observed = [string]$payload.CapturedAtUtc }

        if ($path -ceq 'inventory.csv') {
            foreach ($row in @($payload)) {
                & $add Server $evidence "server:$($row.ServerId)" $row $observed
                & $add Instance $evidence "instance:$($row.InstanceId)" ([ordered]@{ InstanceId = $row.InstanceId; ServerId = $row.ServerId }) $observed
                & $add Platform $evidence "platform:$($row.ServerId):$($row.Platform)" ([ordered]@{ Platform = $row.Platform; ServerId = $row.ServerId }) $observed
            }
            continue
        }
        if ($path -match '/host-config\.json$|/storage-config\.json$') {
            & $add Configuration $evidence "configuration:$path" $payload $observed
            continue
        }
        if ($path -match '/ssas/config/|/ssas-config') {
            & $add Configuration $evidence "configuration:$path" $payload $observed
            continue
        }
        if ($path -match '/sql-agent.*\.json$') {
            foreach ($history in @($payload.History)) {
                & $add SqlAgentExecution $evidence "sql-agent:$($history.JobAlias):$($history.StepId):$($history.RunDateLocal):$($history.RunTimeLocal)" $history `
                    $(if ($history.StartedAtUtc) { [string]$history.StartedAtUtc } else { $observed })
            }
            foreach ($processing in @($payload.History)) {
                & $add Processing $evidence "processing:$($processing.JobAlias):$($processing.RunDateLocal):$($processing.RunTimeLocal)" $processing $observed
            }
            continue
        }
        if ($path -match '/monitor-metrics\.json$') {
            foreach ($metric in @($payload.Metrics)) {
                foreach ($sample in @($metric.Samples)) {
                    $attributes = [ordered]@{
                        MetricName = $metric.MetricName; Aggregation = $metric.Aggregation; Unit = $metric.Unit
                        MetricStatus = $metric.Status; SeriesIndex = $sample.SeriesIndex; Value = $sample.Value
                    }
                    & $add AzureMetric $evidence "azure:$($metric.MetricName):$($sample.SeriesIndex):$($sample.TimestampUtc)" $attributes ([string]$sample.TimestampUtc)
                }
            }
            continue
        }
        if ($path -match '/performance-counters\.json$') {
            foreach ($sample in @($payload.Samples)) {
                & $add PerformanceSample $evidence "perf:$($sample.CounterId):$($sample.TimestampUtc)" $sample ([string]$sample.TimestampUtc)
            }
            continue
        }
        if ($path -match '/dmv-snapshots-[0-9a-f]{32}\.json$') {
            foreach ($snapshot in @($payload.Snapshots)) {
                foreach ($rowsetName in @($snapshot.Rowsets.PSObject.Properties.Name)) {
                    $rowset = $snapshot.Rowsets.$rowsetName
                    foreach ($row in @($rowset.Rows)) {
                        $type = switch ($rowsetName) {
                            DISCOVER_SESSIONS { 'Session' }
                            DISCOVER_COMMANDS { 'Command' }
                            DISCOVER_LOCKS { 'LockAndWait' }
                            DISCOVER_MEMORYGRANT { 'LockAndWait' }
                            DISCOVER_TRANSACTIONS { 'LockAndWait' }
                            default { 'Processing' }
                        }
                        $rowIdentity = $row.SPID ?? $row.SessionSPID ?? $row.SessionID ?? $row.JobID
                        if (-not $rowIdentity) { $rowIdentity = ConvertTo-Json -InputObject $row -Compress -Depth 100 }
                        $seed = "${rowsetName}:$($snapshot.SnapshotId):$rowIdentity"
                        & $add $type $evidence $seed $row ([string]$snapshot.CapturedAtUtc)
                    }
                }
            }
            continue
        }
        if ($path -match '/xevent.*\.json$') {
            foreach ($xevent in @($payload.Events)) {
                & $add XEvent $evidence "xevent:$($xevent.EventName):$($xevent.EventTimeUtc)" $xevent ([string]$xevent.EventTimeUtc)
            }
            continue
        }
        if ($path -match '/TMSCHEMA_(MODEL|TABLES|MEASURES|PARTITIONS|RELATIONSHIPS)\.xml$') {
            $entityType = if ($path -match '/TMSCHEMA_MODEL') { 'Model' }
                elseif ($path -match '/TMSCHEMA_TABLES') { 'Database' } else { 'Model' }
            foreach ($row in @($payload)) {
                $identifier = if ($row.ID) { $row.ID } elseif ($row.TableID) { $row.TableID } else { ConvertTo-Json -InputObject $row -Compress }
                & $add $entityType $evidence "$entityType`:$identifier" $row $observed
            }
            continue
        }
    }

    $document = [ordered]@{
        SchemaVersion = '2.0.0'
        RunId = [string]$CanonicalEvidence.RunId
        GeneratedAtUtc = [DateTime]::UtcNow.ToString('o')
    }
    foreach ($type in $collections.Keys) {
        $collectionName = switch ($type) {
            Database { 'DatabaseEntitySet' }
            Session { 'SessionEntitySet' }
            Command { 'CommandEntitySet' }
            default { $type }
        }
        $document[$collectionName] = @($collections[$type].ToArray())
    }
    [pscustomobject]$document
}
