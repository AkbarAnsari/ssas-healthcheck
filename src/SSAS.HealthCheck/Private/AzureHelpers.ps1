function Test-SsasHealthAzureVmResourceId {
    # Accept only a Compute VM ARM path before constructing fixed read-only request URLs.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string] $ResourceId
    )

    $match = [regex]::Match(
        $ResourceId,
        '^/subscriptions/(?<SubscriptionId>[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12})/resourceGroups/(?<ResourceGroup>[A-Za-z0-9._()\-]{1,90})/providers/Microsoft\.Compute/virtualMachines/(?<VmName>[A-Za-z0-9._-]{1,64})$',
        [System.Text.RegularExpressions.RegexOptions]::IgnoreCase
    )
    $subscriptionGuid = [guid]::Empty
    $match.Success -and [guid]::TryParse($match.Groups['SubscriptionId'].Value, [ref]$subscriptionGuid)
}

function Test-SsasHealthAzureNetworkInterfaceResourceId {
    # Accept only same-subscription NIC references returned by the selected VM.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string] $ResourceId,
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string] $ParentVmResourceId
    )

    $vmMatch = [regex]::Match(
        $ParentVmResourceId,
        '^/subscriptions/(?<SubscriptionId>[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12})/',
        [System.Text.RegularExpressions.RegexOptions]::IgnoreCase
    )
    $nicMatch = [regex]::Match(
        $ResourceId,
        '^/subscriptions/(?<SubscriptionId>[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12})/resourceGroups/(?<ResourceGroup>[A-Za-z0-9._()\-]{1,90})/providers/Microsoft\.Network/networkInterfaces/(?<Name>[A-Za-z0-9._-]{1,80})$',
        [System.Text.RegularExpressions.RegexOptions]::IgnoreCase
    )
    $subscriptionGuid = [guid]::Empty
    $vmMatch.Success -and $nicMatch.Success -and
    [guid]::TryParse($vmMatch.Groups['SubscriptionId'].Value, [ref]$subscriptionGuid) -and
    $nicMatch.Groups['SubscriptionId'].Value -ieq $vmMatch.Groups['SubscriptionId'].Value
}

function Test-SsasHealthAzureMetricsWindow {
    # Reject reversed, future-skewed, or overlong windows; callers decide how to surface false.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [DateTimeOffset] $StartUtc,
        [Parameter(Mandatory)]
        [DateTimeOffset] $EndUtc
    )

    $start = $StartUtc.ToUniversalTime()
    $end = $EndUtc.ToUniversalTime()
    $end -gt $start -and
    $end -le [DateTimeOffset]::UtcNow.AddMinutes(5) -and
    ($end - $start).TotalHours -le 24
}

function Assert-SsasHealthAzureEvidencePayload {
    <#
    .SYNOPSIS
    Rejects Azure status claims that contradict the allowlisted values and samples.
    .DESCRIPTION
    Consumes schema-checked data, never API commands. Throws on inconsistent
    VM values, metric identity, aggregation, failure records, or capture window.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [System.Collections.IDictionary] $Evidence,
        [Parameter(Mandatory)]
        [ValidateSet('vm-inventory.json', 'monitor-metrics.json', 'disks.json', 'network.json', 'extensions.json')]
        [string] $FileName
    )

    if ($FileName -eq 'vm-inventory.json') {
        $requiredValues = @(
            $Evidence.Region
            $Evidence.VmSize
            $Evidence.OsType
            $Evidence.PowerState
            $Evidence.ProvisioningState
        )
        $hasMissingValue = @($requiredValues | Where-Object { [string]::IsNullOrWhiteSpace([string]$_) }).Count -gt 0
        if (($Evidence.Status -eq 'Succeeded' -and ($hasMissingValue -or $null -ne $Evidence.ErrorCode)) -or
            ($Evidence.Status -eq 'Partial' -and (-not $hasMissingValue -or $null -ne $Evidence.ErrorCode)) -or
            ($Evidence.Status -eq 'Failed' -and [string]::IsNullOrWhiteSpace([string]$Evidence.ErrorCode))) {
            throw [System.IO.InvalidDataException]::new('Azure VM evidence status does not match its required values and error state.')
        }
        return
    }

    if ($FileName -eq 'disks.json') {
        $disks = @($Evidence.Disks)
        $diskAliases = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
        $osDiskCount = 0
        foreach ($disk in $disks) {
            if (-not $diskAliases.Add([string]$disk.DiskAlias)) {
                throw [System.IO.InvalidDataException]::new('Azure disk evidence contains duplicate aliases.')
            }
            if ([string]$disk.Role -eq 'OperatingSystem') {
                $osDiskCount++
                if ($null -ne $disk.Lun) {
                    throw [System.IO.InvalidDataException]::new('Azure OS disk evidence must not contain a LUN.')
                }
            }
            elseif ($null -eq $disk.Lun) {
                throw [System.IO.InvalidDataException]::new('Azure data disk evidence requires a LUN.')
            }
        }
        if (($Evidence.Status -eq 'Succeeded' -and ($disks.Count -eq 0 -or $osDiskCount -ne 1 -or $null -ne $Evidence.ErrorCode)) -or
            ($Evidence.Status -eq 'Failed' -and ($disks.Count -gt 0 -or [string]::IsNullOrWhiteSpace([string]$Evidence.ErrorCode)))) {
            throw [System.IO.InvalidDataException]::new('Azure disk evidence status does not match its projected disk set and error state.')
        }
        return
    }

    if ($FileName -eq 'network.json') {
        $interfaces = @($Evidence.Interfaces)
        $failures = @($Evidence.Failures)
        $aliases = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
        foreach ($interface in $interfaces) {
            if (-not $aliases.Add([string]$interface.InterfaceAlias) -or [string]$interface.Status -cne 'Succeeded') {
                throw [System.IO.InvalidDataException]::new('Azure network evidence contains duplicate aliases or an invalid interface status.')
            }
        }
        foreach ($failure in $failures) {
            if (-not $aliases.Add([string]$failure.InterfaceAlias)) {
                throw [System.IO.InvalidDataException]::new('Azure network evidence contains duplicate interface outcomes.')
            }
        }
        if (($Evidence.Status -eq 'Succeeded' -and ($interfaces.Count -eq 0 -or $failures.Count -gt 0 -or $null -ne $Evidence.ErrorCode)) -or
            ($Evidence.Status -eq 'Partial' -and ($interfaces.Count -eq 0 -or $failures.Count -eq 0 -or $null -ne $Evidence.ErrorCode)) -or
            ($Evidence.Status -eq 'Failed' -and
                ([string]::IsNullOrWhiteSpace([string]$Evidence.ErrorCode) -or
                    ($interfaces.Count -gt 0 -and $failures.Count -eq 0)))) {
            throw [System.IO.InvalidDataException]::new('Azure network evidence status does not match its interface outcomes and error state.')
        }
        return
    }

    if ($FileName -eq 'extensions.json') {
        $extensions = @($Evidence.Extensions)
        $extensionAliases = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
        foreach ($extension in $extensions) {
            if (-not $extensionAliases.Add([string]$extension.ExtensionAlias)) {
                throw [System.IO.InvalidDataException]::new('Azure extension evidence contains duplicate aliases.')
            }
        }
        if (($Evidence.Status -eq 'Succeeded' -and $null -ne $Evidence.ErrorCode) -or
            ($Evidence.Status -eq 'Failed' -and ($extensions.Count -gt 0 -or [string]::IsNullOrWhiteSpace([string]$Evidence.ErrorCode)))) {
            throw [System.IO.InvalidDataException]::new('Azure extension evidence status does not match its extension set and error state.')
        }
        return
    }

    $metricCatalog = [ordered]@{
        'Percentage CPU' = 'Average'
        'Network In Total' = 'Total'
        'Network Out Total' = 'Total'
        'Disk Read Bytes' = 'Total'
        'Disk Write Bytes' = 'Total'
        'Disk Read Operations/Sec' = 'Average'
        'Disk Write Operations/Sec' = 'Average'
    }
    $metrics = @($Evidence.Metrics)
    if ($metrics.Count -ne $metricCatalog.Count) {
        throw [System.IO.InvalidDataException]::new('Azure Monitor evidence must contain exactly the fixed metric allowlist.')
    }
    $seenMetricNames = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $failedMetricNames = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $succeededCount = 0
    foreach ($metric in $metrics) {
        $metricName = [string]$metric.MetricName
        if (-not $metricCatalog.Contains($metricName) -or
            -not $seenMetricNames.Add($metricName) -or
            [string]$metric.Aggregation -cne [string]$metricCatalog[$metricName]) {
            throw [System.IO.InvalidDataException]::new('Azure Monitor evidence contains an unknown, duplicate, or incorrectly aggregated metric.')
        }
        $samples = @($metric.Samples)
        $valueCount = @($samples | Where-Object { $null -ne $_.Value }).Count
        switch ([string]$metric.Status) {
            'Succeeded' {
                if ($valueCount -eq 0 -or $valueCount -ne $samples.Count) {
                    throw [System.IO.InvalidDataException]::new("Azure metric '$metricName' is marked successful without complete numeric samples.")
                }
                $succeededCount++
            }
            'Partial' {
                if ($valueCount -eq 0 -or $valueCount -eq $samples.Count) {
                    throw [System.IO.InvalidDataException]::new("Azure metric '$metricName' partial status does not match its samples.")
                }
            }
            'NotAvailable' {
                if ($valueCount -gt 0) {
                    throw [System.IO.InvalidDataException]::new("Azure metric '$metricName' is unavailable but contains numeric samples.")
                }
            }
            'Failed' {
                if ($samples.Count -gt 0) {
                    throw [System.IO.InvalidDataException]::new("Failed Azure metric '$metricName' must not include samples.")
                }
                $null = $failedMetricNames.Add($metricName)
            }
        }
    }
    if ($seenMetricNames.Count -ne $metricCatalog.Count) {
        throw [System.IO.InvalidDataException]::new('Azure Monitor evidence does not cover the complete fixed metric allowlist.')
    }
    $failureNames = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($failure in @($Evidence.Failures)) {
        if (-not $failureNames.Add([string]$failure.MetricName)) {
            throw [System.IO.InvalidDataException]::new('Azure Monitor evidence contains duplicate metric failure records.')
        }
    }
    if ($failureNames.Count -ne $failedMetricNames.Count -or
        @($failedMetricNames | Where-Object { -not $failureNames.Contains($_) }).Count -gt 0) {
        throw [System.IO.InvalidDataException]::new('Azure Monitor failure records do not match failed metric statuses.')
    }

    $windowStart = [DateTimeOffset]::MinValue
    $windowEnd = [DateTimeOffset]::MinValue
    if (-not [DateTimeOffset]::TryParse(
            [string]$Evidence.WindowStartUtc,
            [System.Globalization.CultureInfo]::InvariantCulture,
            [System.Globalization.DateTimeStyles]::RoundtripKind,
            [ref]$windowStart
        ) -or
        -not [DateTimeOffset]::TryParse(
            [string]$Evidence.WindowEndUtc,
            [System.Globalization.CultureInfo]::InvariantCulture,
            [System.Globalization.DateTimeStyles]::RoundtripKind,
            [ref]$windowEnd
        ) -or
        $windowStart -ge $windowEnd -or
        ($windowEnd - $windowStart).TotalHours -gt 24) {
        throw [System.IO.InvalidDataException]::new('Azure Monitor evidence contains an invalid or overlong metrics window.')
    }
    $expectedStatus = if ($succeededCount -eq $metricCatalog.Count) {
        'Succeeded'
    }
    elseif ($failedMetricNames.Count -eq $metricCatalog.Count) {
        'Failed'
    }
    else {
        'Partial'
    }
    if ([string]$Evidence.Status -cne $expectedStatus) {
        throw [System.IO.InvalidDataException]::new('Azure Monitor overall status does not match per-metric statuses.')
    }
}
