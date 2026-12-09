function Get-SsasHealthSSASDmvEvidence {
    <#
    .SYNOPSIS
    Collects a fixed allowlist of read-only SSAS DMV rowsets.

    .DESCRIPTION
    Discovers supported schema rowsets before querying them. Unsupported
    optional rowsets are recorded as NotApplicable. Each query is generated
    from validated policy columns and rowset names. XML is privacy-minimized
    in memory before raw XML and JSON/CSV projections are persisted.

    .OUTPUTS
    PSCustomObject containing per-rowset outcomes and aggregate collection status.

    .NOTES
    Requires approved SqlServer module/permissions. Sensitive catalog names stay
    in memory; failures are sanitized and cannot become successful evidence.

    .PARAMETER Server
    Explicit SSAS server or named instance passed to Invoke-ASCmd.

    .PARAMETER ServerId
    Stable inventory identifier used only in the output path and evidence metadata.

    .PARAMETER InstanceId
    Stable instance identifier associated with the evidence.

    .PARAMETER RunId
    Run identifier used only in the output path and evidence metadata.

    .PARAMETER OutputRoot
    Evidence package root. The function writes under runs/<RunId>/<ServerId>/ssas/dmv.

    .PARAMETER Credential
    Optional in-memory PSCredential passed to Invoke-ASCmd. Credentials are never serialized.

    .PARAMETER OperationalOutputRoot
    Optional access-controlled directory outside the evidence package that receives execution tracking.

    .PARAMETER TrackingScope
    Execution scope supplied by a parent operation; omit when invoking the command directly.

    .EXAMPLE
    Get-SsasHealthSSASDmvEvidence -Server localhost -ServerId SYN-01 -InstanceId SYN-01\TABULAR -RunId pilot-001 -OutputRoot .\EvidencePack -WhatIf
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Low')]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string] $Server,
        [Parameter(Mandatory)]
        [ValidatePattern('^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$')]
        [string] $ServerId,
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string] $InstanceId,
        [Parameter(Mandatory)]
        [ValidatePattern('^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$')]
        [string] $RunId,
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string] $OutputRoot,
        [System.Management.Automation.PSCredential] $Credential,
        [string] $OperationalOutputRoot,
        [object] $TrackingScope
    )

    $tracked = Invoke-SsasHealthTrackedCommand -Command $MyInvocation.MyCommand -BoundParameters $PSBoundParameters -Specification @{
        OperationCode = 'Collect.SsasDmv'
        Name = 'SSAS DMV collection'
        Placement = 'ServerCollection'
        ServerIdParameter = 'ServerId'
        InstanceIdParameter = 'InstanceId'
        RunIdParameter = 'RunId'
        EvidenceRootParameter = 'OutputRoot'
        TargetParameters = @{ SsasInstance = 'Server' }
    }
    if ($tracked.Handled) { return $tracked.Output }
    $operation = Get-SsasHealthExecutionSelf -Scope $TrackingScope -Command $MyInvocation.MyCommand

    $InstanceId = ConvertTo-SsasHealthOpaqueInstanceId -InstanceId $InstanceId
    $queryCatalogPath = Join-Path $PSScriptRoot '../../../queries/dmv/rowsets.json'
    if (-not (Test-Path -LiteralPath $queryCatalogPath -PathType Leaf)) {
        throw [System.IO.FileNotFoundException]::new("Reviewed DMV rowset catalog is missing: $queryCatalogPath")
    }
    $catalog = Read-SsasHealthJson -Path $queryCatalogPath
    Assert-SsasHealthDmvQueryCatalog -Catalog $catalog
    $privacy = Get-SsasHealthPrivacyPolicy

    $outputRootFull = Get-SsasHealthFullPath -Path $OutputRoot
    $evidencePath = Join-Path $outputRootFull "runs/$RunId/$ServerId/ssas/dmv"
    if (-not $PSCmdlet.ShouldProcess($Server, "Run read-only SSAS DMV baseline for $ServerId")) {
        return [pscustomobject]@{
            Status = 'NotCollected'
            RunId = $RunId
            ServerId = $ServerId
            InstanceId = $InstanceId
            CollectionMode = 'Direct'
            Rowsets = @()
            OutputPath = $evidencePath
        }
    }

    $moduleCommand = Get-Command -Name Invoke-ASCmd -ErrorAction SilentlyContinue
    if (-not $moduleCommand) {
        throw [System.InvalidOperationException]::new('Invoke-ASCmd is unavailable. Install an approved Microsoft SqlServer module version before collection.')
    }

    $null = New-Item -ItemType Directory -Path $evidencePath -Force -ErrorAction Stop
    $invokeParameters = @{ Server = $Server; ErrorAction = 'Stop' }
    if ($PSBoundParameters.ContainsKey('Credential')) {
        $invokeParameters.Credential = $Credential
    }

    $discoverXmla = @'
<Discover xmlns="urn:schemas-microsoft-com:xml-analysis">
  <RequestType>DISCOVER_SCHEMA_ROWSETS</RequestType>
  <Restrictions />
  <Properties>
    <PropertyList>
      <Format>Tabular</Format>
    </PropertyList>
  </Properties>
</Discover>
'@
    try {
        $discovery = Enter-SsasHealthExecutionOperation -TrackingScope $operation -OperationCode 'Collect.SsasDmv.DiscoverRowsets' -Name 'Discover supported rowsets'
        $discoveryResponse = Invoke-ASCmd @invokeParameters -Query $discoverXmla
        if ($discoveryResponse -isnot [string]) {
            $discoveryResponse = @($discoveryResponse) -join [Environment]::NewLine
        }
        $discoveredRows = @(ConvertFrom-SsasHealthXmlRow -Xml ([string]$discoveryResponse))
    }
    catch {
        Write-SsasHealthExecutionFailure -Operation $discovery -ErrorRecord $_
        $exceptionType = $_.Exception.GetType().FullName
        $errorRecord = [System.Management.Automation.ErrorRecord]::new(
            [System.InvalidOperationException]::new("SSAS rowset discovery failed ($exceptionType)."),
            'SsasHealth.SSAS.DmvDiscoveryFailed',
            [System.Management.Automation.ErrorCategory]::ResourceUnavailable,
            $ServerId
        )
        $PSCmdlet.WriteError($errorRecord)
        throw $errorRecord.Exception
    }

    $supported = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($row in $discoveredRows) {
        $schemaName = [string]$row.SchemaName
        $schemaName = $schemaName -replace '^\$SYSTEM\.', ''
        if (-not [string]::IsNullOrWhiteSpace($schemaName)) {
            $null = $supported.Add($schemaName)
        }
    }
    Write-SsasHealthExecutionProgress -Operation $discovery -Completed $supported.Count -Total $supported.Count -Unit Rowsets -Force
    Complete-SsasHealthExecutionOperation -Operation $discovery -Status Succeeded

    $results = [System.Collections.Generic.List[object]]::new()
    $processedRowsets = 0
    $catalogNames = @()
    # Catalog names are query selectors kept in memory; evidence paths and provenance use only opaque aliases.
    $catalogAliases = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $catalogIds = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($entry in @($catalog.Rowsets)) {
        $rowset = [string]$entry.Rowset
        Write-SsasHealthExecutionProgress -Operation $operation -Completed $processedRowsets -Total @($catalog.Rowsets).Count -Unit Rowsets
        $processedRowsets++
        $privacyRowset = Get-SsasHealthAllowedDmvField -Rowset $rowset -Allowlists $privacy.Allowlists
        if (@($privacyRowset.AllowedFields).Count -eq 0) {
            Register-SsasHealthExecutionSkippedOperation -TrackingScope $operation -OperationCode 'Collect.SsasDmv.Rowset' `
                -Name "Collect rowset $rowset" -StatusReasonCode ExcludedByPrivacyPolicy -Mandatory ([bool]$entry.Required)
            $results.Add([pscustomobject]@{
                    Rowset = $rowset
                    CatalogId = $null
                    Required = [bool]$entry.Required
                    Status = 'Excluded'
                    RowCount = 0
                    EvidenceId = $null
                    Sha256 = $null
                    RedactionState = 'Applied'
                    ExcludedFieldCount = 0
                    RedactedFieldCount = 0
                    ErrorCode = 'ExcludedByPrivacyPolicy'
                    ErrorMessage = 'Rowset excluded by the privacy policy.'
                    SourceCommandId = "DMV-$rowset-v1"
                })
            continue
        }
        if (-not $supported.Contains($rowset)) {
            Register-SsasHealthExecutionSkippedOperation -TrackingScope $operation -OperationCode 'Collect.SsasDmv.Rowset' `
                -Name "Collect rowset $rowset" -Status NotApplicable -StatusReasonCode RowsetNotAdvertised -Mandatory ([bool]$entry.Required)
            $results.Add([pscustomobject]@{
                    Rowset = $rowset
                    CatalogId = $null
                    Required = [bool]$entry.Required
                    Status = 'NotApplicable'
                    RowCount = 0
                    EvidenceId = $null
                    ErrorCode = $null
                    ErrorMessage = 'Schema rowset not advertised by this SSAS instance.'
                    SourceCommandId = "DMV-$rowset-v1"
                })
            continue
        }

        $isCatalogScoped = $rowset.StartsWith('TMSCHEMA_', [System.StringComparison]::OrdinalIgnoreCase) -or
            $rowset -eq 'DISCOVER_CALC_DEPENDENCY'
        $targets = if ($isCatalogScoped) { @($catalogNames) } else { @('') }
        if ($isCatalogScoped -and $targets.Count -eq 0) {
            Register-SsasHealthExecutionSkippedOperation -TrackingScope $operation -OperationCode 'Collect.SsasDmv.Rowset' `
                -Name "Collect rowset $rowset" -Status NotApplicable -StatusReasonCode NoCatalogsReturned -Mandatory ([bool]$entry.Required)
            $results.Add([pscustomobject]@{
                    Rowset = $rowset
                    CatalogId = $null
                    Required = [bool]$entry.Required
                    Status = 'NotApplicable'
                    RowCount = 0
                    EvidenceId = $null
                    ErrorCode = $null
                    ErrorMessage = 'No catalogs were returned by DBSCHEMA_CATALOGS.'
                    SourceCommandId = "DMV-$rowset-v1"
                })
            continue
        }

        # Build projections only from schema-validated policy fields, never from response or caller input.
        $queryColumns = @($privacyRowset.AllowedFields | ForEach-Object { [string]$_ })
        $query = "SELECT $($queryColumns -join ', ') FROM `$SYSTEM.$rowset"
        if ($rowset -eq 'DISCOVER_PROPERTIES') {
            $propertyNames = @($privacyRowset.AllowedPropertyNames | ForEach-Object {
                    "'" + ([string]$_).Replace("'", "''") + "'"
                })
            $query += " WHERE PropertyName IN ($($propertyNames -join ', '))"
        }
        $rowsetStep = Enter-SsasHealthExecutionOperation -TrackingScope $operation -OperationCode 'Collect.SsasDmv.Rowset' `
            -Name "Collect rowset $rowset" -Mandatory ([bool]$entry.Required)
        $rowsetSucceeded = 0
        $rowsetFailed = 0
        $rowsetError = $null
        foreach ($targetCatalog in $targets) {
            $catalogName = if (-not [string]::IsNullOrWhiteSpace([string]$targetCatalog)) { [string]$targetCatalog } else { $null }
            $catalogId = if ($catalogName) { [string]$catalogIds[$catalogName] } else { $null }
            $rowsetOutputPath = if ($catalogId) {
                Join-Path $evidencePath $catalogId
            }
            else {
                $evidencePath
            }
            if ($catalogId) {
                $null = New-Item -ItemType Directory -Path $rowsetOutputPath -Force -ErrorAction Stop
            }
            $queryParameters = @{} + $invokeParameters
            if ($catalogName) {
                $queryParameters.Database = $catalogName
            }
            $rawPath = Join-Path $rowsetOutputPath "$rowset.xml"
            $rawWritten = $false
            $redactionState = 'Failed'

            try {
                $response = Invoke-ASCmd @queryParameters -Query $query
                if ($response -isnot [string]) {
                    $response = @($response) -join [Environment]::NewLine
                }
                if ($rowset -eq 'DBSCHEMA_CATALOGS') {
                    $catalogRows = @(ConvertFrom-SsasHealthXmlRow -Xml ([string]$response))
                    $catalogNames = @($catalogRows |
                        ForEach-Object { [string]$_.CATALOG_NAME } |
                        Where-Object { -not [string]::IsNullOrWhiteSpace($_) } |
                        Sort-Object -Unique)
                    for ($index = 0; $index -lt $catalogNames.Count; $index++) {
                        $alias = 'catalog-{0:d4}' -f ($index + 1)
                        $catalogAliases[$catalogNames[$index]] = $alias
                        $catalogIds[$catalogNames[$index]] = $alias
                    }
                }
                $redactedResponse = Protect-SsasHealthDmvXml -Xml ([string]$response) -Rowset $rowset `
                    -Allowlists $privacy.Allowlists -Policy $privacy.Policy -CatalogAliases $catalogAliases
                $rawXml = $redactedResponse.Xml
                [System.IO.File]::WriteAllText($rawPath, $rawXml, [System.Text.UTF8Encoding]::new($false))
                $rawWritten = $true
                $redactionState = if ($redactedResponse.RedactionApplied) { 'Applied' } else { 'Checked' }
                $hash = Get-SsasHealthSha256 -Path $rawPath
                $normalizedRows = @(ConvertFrom-SsasHealthXmlRow -Xml $rawXml)
                $jsonPath = Join-Path $rowsetOutputPath "$rowset.json"
                $csvPath = Join-Path $rowsetOutputPath "$rowset.csv"
                Write-SsasHealthJson -InputObject @($normalizedRows) -Path $jsonPath
                if ($normalizedRows.Count -gt 0) {
                    $normalizedRows | Export-Csv -LiteralPath $csvPath -Encoding utf8
                }
                else {
                    [System.IO.File]::WriteAllText($csvPath, '', [System.Text.UTF8Encoding]::new($false))
                }

                $relativeRawPath = Get-SsasHealthRelativePath -Root $outputRootFull -Path $rawPath
                $idBytes = [System.Security.Cryptography.SHA256]::HashData(
                    [System.Text.Encoding]::UTF8.GetBytes("$relativeRawPath`n$hash")
                )
                $evidenceId = 'ev-' + [Convert]::ToHexString($idBytes).ToLowerInvariant().Substring(0, 20)
                $results.Add([pscustomobject]@{
                        Rowset = $rowset
                        CatalogId = $catalogId
                        RedactionState = $redactionState
                        ExcludedFieldCount = $redactedResponse.ExcludedFieldCount
                        RedactedFieldCount = $redactedResponse.RedactedFieldCount
                        Required = [bool]$entry.Required
                        Status = 'Succeeded'
                        RowCount = $normalizedRows.Count
                        EvidenceId = $evidenceId
                        Sha256 = $hash
                        ErrorCode = $null
                        ErrorMessage = $null
                        SourceCommandId = "DMV-$rowset-v1"
                    })
                $rowsetSucceeded++
            }
            catch {
                $exceptionType = $_.Exception.GetType().FullName
                $rowsetFailed++
                $rowsetError = $_
                $results.Add([pscustomobject]@{
                        Rowset = $rowset
                        CatalogId = $catalogId
                        RedactionState = $redactionState
                        ExcludedFieldCount = 0
                        RedactedFieldCount = 0
                        Required = [bool]$entry.Required
                        Status = 'Failed'
                        RowCount = 0
                        EvidenceId = $null
                        ErrorCode = $exceptionType
                        ErrorMessage = 'Read-only rowset query or normalization failed; details were not serialized.'
                        Sha256 = if ($rawWritten) { Get-SsasHealthSha256 -Path $rawPath } else { $null }
                        SourceCommandId = "DMV-$rowset-v1"
                    })
                $PSCmdlet.WriteError([System.Management.Automation.ErrorRecord]::new(
                        [System.InvalidOperationException]::new("DMV rowset $rowset failed ($exceptionType)."),
                        "SsasHealth.SSAS.DmvRowsetFailed.$rowset",
                        [System.Management.Automation.ErrorCategory]::ReadError,
                        $rowset
                    ))
            }
        }
        if ($rowsetFailed -gt 0 -and $rowsetSucceeded -eq 0) {
            Complete-SsasHealthExecutionOperation -Operation $rowsetStep -ErrorRecord $rowsetError
        }
        else {
            Complete-SsasHealthExecutionOperation -Operation $rowsetStep -Status $(if ($rowsetFailed -gt 0) { 'Partial' } else { 'Succeeded' })
        }
    }
    Write-SsasHealthExecutionProgress -Operation $operation -Completed $processedRowsets -Total @($catalog.Rowsets).Count -Unit Rowsets -Force

    $failedCount = @($results | Where-Object Status -eq 'Failed').Count
    $requiredFailure = @($results | Where-Object { $_.Required -and $_.Status -ne 'Succeeded' }).Count -gt 0
    $overallStatus = if ($failedCount -eq 0 -and -not $requiredFailure) {
        'Succeeded'
    }
    elseif (@($results | Where-Object Status -eq 'Succeeded').Count -gt 0) {
        'Partial'
    }
    else {
        'Failed'
    }
    $collection = [pscustomobject]@{
        CollectorName = 'Get-SsasHealthSSASDmvEvidence'
        CollectorVersion = '0.1.0'
        SchemaVersion = '1.1.0'
        RunId = $RunId
        ServerId = $ServerId
        InstanceId = $InstanceId
        CollectionMode = 'Direct'
        Status = $overallStatus
        CollectedAtUtc = [DateTime]::UtcNow.ToString('o')
        Rowsets = @($results.ToArray())
    }
    Write-SsasHealthJson -InputObject $collection -Path (Join-Path $evidencePath 'collector-status.json')
    $collection
}
