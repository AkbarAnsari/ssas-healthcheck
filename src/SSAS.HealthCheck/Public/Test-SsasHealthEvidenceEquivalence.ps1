function Test-SsasHealthEvidenceEquivalence {
    <#
    .SYNOPSIS
    Compares direct and offline canonical evidence for semantic equivalence.
    .DESCRIPTION
    Excludes volatile package metadata, evidence IDs, hashes, package paths,
    collection mode and generated timestamps. Source identities, UTC observations,
    collection status and privacy-filtered analytical attributes remain.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string] $CanonicalPath,
        [Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string] $ComparisonCanonicalPath
    )

    $left = (Read-SsasHealthVerifiedCanonicalEntitySet -Path $CanonicalPath).EntitySet
    $right = (Read-SsasHealthVerifiedCanonicalEntitySet -Path $ComparisonCanonicalPath).EntitySet
    if ([string]$left.SchemaVersion -cne '2.0.0' -or [string]$right.SchemaVersion -cne '2.0.0') {
        throw [IO.InvalidDataException]::new('Semantic equivalence requires canonical entity schema 2.0.0.')
    }
    $project = {
        param($Document)
        $result = [ordered]@{}
        foreach ($type in @($Document.PSObject.Properties.Name | Where-Object { $_ -notin @('SchemaVersion', 'RunId', 'GeneratedAtUtc') })) {
            $result[$type] = @($Document.$type | ForEach-Object {
                    [ordered]@{
                        EntityType = $_.EntityType
                        ServerId = $_.ServerId
                        InstanceId = $_.InstanceId
                        CollectionStatus = $_.CollectionStatus
                        ObservedAtUtc = $_.ObservedAtUtc
                        Attributes = $_.Attributes
                    }
                } | Sort-Object { ConvertTo-Json -InputObject $_ -Compress -Depth 100 })
        }
        $result
    }
    $leftProjection = & $project $left
    $rightProjection = & $project $right
    $equal = Test-SsasHealthCanonicalValueEqual -Expected $leftProjection -Actual $rightProjection
    [pscustomobject]@{
        Equivalent = $equal
        SchemaVersion = '2.0.0'
        ComparedEntityCount = @($leftProjection.Values | ForEach-Object { @($_).Count } | Measure-Object -Sum).Sum
        ComparisonEntityCount = @($rightProjection.Values | ForEach-Object { @($_).Count } | Measure-Object -Sum).Sum
        Differences = if ($equal) { @() } else { @((ConvertTo-Json -InputObject @{ Left = $leftProjection; Right = $rightProjection } -Depth 100 -Compress)) }
    }
}
