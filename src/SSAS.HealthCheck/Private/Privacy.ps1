$script:SsasHealthPrivacyPolicyBundle = $null

function Get-SsasHealthPrivacyPolicy {
    # Load and cache only schema-validated policy/allowlists with complete reviewed rowset coverage.
    [CmdletBinding()]
    param()

    if ($null -ne $script:SsasHealthPrivacyPolicyBundle) {
        return $script:SsasHealthPrivacyPolicyBundle
    }

    $policyPath = Join-Path $PSScriptRoot '../../../config/privacy/privacy-policy-v1.json'
    $policySchema = Join-Path $PSScriptRoot '../../../schemas/config/privacy-policy.schema.json'
    if (-not (Test-Json -LiteralPath $policyPath -SchemaFile $policySchema -ErrorAction Stop)) {
        throw [System.IO.InvalidDataException]::new('Privacy policy does not match its schema.')
    }
    $policy = Read-SsasHealthJson -Path $policyPath
    if ([string]$policy.PolicyVersion -cne '1.2.0') {
        throw [System.IO.InvalidDataException]::new('Unsupported privacy policy version.')
    }
    if (@($policy.ContentDetectors | Group-Object Id | Where-Object Count -ne 1).Count -gt 0) {
        throw [System.IO.InvalidDataException]::new('Privacy detector identifiers must be unique.')
    }
    foreach ($detector in @($policy.ContentDetectors)) {
        try {
            $null = [regex]::new([string]$detector.Pattern)
        }
        catch {
            throw [System.IO.InvalidDataException]::new('Privacy policy contains an invalid detector pattern.')
        }
    }
    $allowlistPath = Join-Path (Split-Path -Parent $policyPath) $policy.RowsetFieldAllowlist
    $allowlistSchema = Join-Path $PSScriptRoot '../../../schemas/config/rowset-field-allowlists.schema.json'
    if (-not (Test-Json -LiteralPath $allowlistPath -SchemaFile $allowlistSchema -ErrorAction Stop)) {
        throw [System.IO.InvalidDataException]::new('DMV privacy allowlists do not match their schema.')
    }
    $allowlists = Read-SsasHealthJson -Path $allowlistPath
    if ([string]$allowlists.PolicyVersion -cne [string]$policy.PolicyVersion) {
        throw [System.IO.InvalidDataException]::new('Privacy policy and DMV allowlist versions do not match.')
    }

    $queryCatalog = Read-SsasHealthJson -Path (Join-Path $PSScriptRoot '../../../queries/dmv/rowsets.json')
    Assert-SsasHealthDmvQueryCatalog -Catalog $queryCatalog
    $configured = @($allowlists.Rowsets | ForEach-Object Name | Sort-Object -Unique)
    $expected = @($queryCatalog.Rowsets | ForEach-Object Rowset | Sort-Object -Unique)
    if (Compare-Object -ReferenceObject $expected -DifferenceObject $configured) {
        throw [System.IO.InvalidDataException]::new('Privacy allowlists must explicitly cover every reviewed DMV rowset.')
    }
    if (@($allowlists.Rowsets | Group-Object Name | Where-Object Count -ne 1).Count -gt 0) {
        throw [System.IO.InvalidDataException]::new('Privacy allowlists cannot define a DMV rowset more than once.')
    }
    if (@($policy.SsasConfigSettings | Group-Object Name | Where-Object Count -ne 1).Count -gt 0 -or
        @($policy.SsasConfigPathProperties | Sort-Object -Unique).Count -ne @($policy.SsasConfigPathProperties).Count) {
        throw [System.IO.InvalidDataException]::new('SSAS configuration privacy allowlists contain duplicate entries.')
    }
    foreach ($rowset in @($allowlists.Rowsets)) {
        $allowedFields = @($rowset.AllowedFields | ForEach-Object { [string]$_ })
        $justifiedFields = if ($rowset.FieldJustifications -is [System.Collections.IDictionary]) {
            @($rowset.FieldJustifications.Keys | ForEach-Object { [string]$_ })
        }
        else {
            @($rowset.FieldJustifications.PSObject.Properties.Name)
        }
        $fieldJustificationMismatch = $allowedFields.Count -ne $justifiedFields.Count
        if (-not $fieldJustificationMismatch -and $allowedFields.Count -gt 0) {
            $fieldJustificationMismatch = @(
                Compare-Object -ReferenceObject $allowedFields -DifferenceObject $justifiedFields -CaseSensitive
            ).Count -gt 0
        }
        if ($fieldJustificationMismatch -or
            @($rowset.ReportFields | Where-Object { $_ -notin $allowedFields }).Count -gt 0 -or
            @($rowset.LogFields | Where-Object { $_ -notin $allowedFields }).Count -gt 0 -or
            @($allowedFields | Where-Object { $_ -notmatch '^[A-Za-z_][A-Za-z0-9_]*$' }).Count -gt 0 -or
            ($allowedFields.Count -eq 0 -and [string]::IsNullOrWhiteSpace([string]$rowset.ExclusionReason)) -or
            ($allowedFields.Count -gt 0 -and -not [string]::IsNullOrWhiteSpace([string]$rowset.ExclusionReason))) {
            throw [System.IO.InvalidDataException]::new('Every allowed DMV field needs a justification and valid report/log permissions.')
        }
        if ($rowset.Name -eq 'DISCOVER_PROPERTIES' -and
            (@($allowedFields) -notcontains 'PropertyName' -or
                @($allowedFields) -notcontains 'Value' -or
                @($rowset.AllowedPropertyNames).Count -eq 0)) {
            throw [System.IO.InvalidDataException]::new('DISCOVER_PROPERTIES requires the reviewed PropertyName and Value fields.')
        }
    }
    $script:SsasHealthPrivacyPolicyBundle = [pscustomobject]@{
        Policy = $policy
        Allowlists = $allowlists
        SsasConfigSettings = @($policy.SsasConfigSettings)
        SsasConfigPathProperties = @($policy.SsasConfigPathProperties)
    }
    $script:SsasHealthPrivacyPolicyBundle
}

function ConvertTo-SsasHealthOpaqueInstanceId {
    # Preserve an explicit alias; single-server collectors otherwise use the local instance-0001 alias.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string] $InstanceId
    )

    if ($InstanceId -match '^instance-[0-9]{4,6}$') {
        return $InstanceId
    }
    'instance-0001'
}

function Get-SsasHealthPrivacyDetection {
    # Emit detector identities, never matched sensitive text, for policy-defined content patterns.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [string] $Text,
        [Parameter(Mandatory)]
        [object] $Policy
    )

    foreach ($detector in @($Policy.ContentDetectors)) {
        $options = [System.Text.RegularExpressions.RegexOptions]::CultureInvariant -bor
            [System.Text.RegularExpressions.RegexOptions]::IgnoreCase
        # A broad IPv6 pattern can also match ISO timestamps; accept only compressed or full eight-group addresses.
        $matched = if ([string]$detector.Id -ceq 'Ipv6Address') {
            $ipv6Candidates = [regex]::Matches($Text, [string]$detector.Pattern, $options)
            @($ipv6Candidates | Where-Object {
                    $_.Value.Contains('::') -or
                    ([regex]::Matches($_.Value, ':').Count -eq 7)
                }).Count -gt 0
        }
        else {
            [regex]::IsMatch($Text, [string]$detector.Pattern, $options)
        }
        if ($matched) {
            [pscustomobject]@{
                DetectorId = [string]$detector.Id
                Severity = [string]$detector.Severity
                Action = 'Reject'
                PolicyVersion = [string]$Policy.PolicyVersion
            }
        }
    }
}

function Assert-SsasHealthPrivacyText {
    # Reject detected content using safe field context; callers must sanitize artifact/field labels.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [string] $Text,
        [Parameter(Mandatory)]
        [object] $Policy,
        [Parameter(Mandatory)]
        [string] $ArtifactPath,
        [Parameter(Mandatory)]
        [string] $FieldPath
    )

    $detections = @(Get-SsasHealthPrivacyDetection -Text $Text -Policy $Policy)
    if ($detections.Count -gt 0) {
        $ids = @($detections | ForEach-Object DetectorId | Sort-Object -Unique) -join ','
        throw [System.IO.InvalidDataException]::new(
            "Privacy validation rejected content in '$ArtifactPath' at '$FieldPath' (detectors: $ids; policy $($Policy.PolicyVersion))."
        )
    }
    $detections.Count
}

function Assert-SsasHealthPrivacyObject {
    # Walk data values and keys recursively so nested sensitive fields cannot evade scanning.
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Value,
        [Parameter(Mandatory)]
        [object] $Policy,
        [Parameter(Mandatory)]
        [string] $ArtifactPath,
        [Parameter(Mandatory)]
        [string] $FieldPath
    )

    if ($null -eq $Value) {
        return
    }
    if ($Value -is [System.Collections.IDictionary]) {
        foreach ($key in $Value.Keys) {
            $fieldName = [string]$key
            $fieldValue = $Value[$key]
            if ($fieldName -match '(?i)(^|_)(host(name)?|computer(name)?|endpoint|connection(string)?|credential|password|secret|token|query(text)?|command(text)?|expression|sql(text)?|resourceid|catalog(name)?|database(name)?|modelname|tablename|columnname|measurename|partitionname|jobname|schedulename|ownername|username|login|domain|account(name)?|client(id|secret)|tenant(id)?|subscription(id)?|tag(s)?|application(name)?|report(name)?|session(id)?|email|outputpath|rawpath|jsonpath|csvpath|ipaddress|networkaddress)(_|$)' -and
                $null -ne $fieldValue -and [string]$fieldValue -ne '') {
                throw [System.IO.InvalidDataException]::new(
                    "Privacy validation rejected an identifying or sensitive field in '$ArtifactPath' at '$FieldPath.$fieldName'."
                )
            }
            Assert-SsasHealthPrivacyObject -Value $fieldValue -Policy $Policy -ArtifactPath $ArtifactPath `
                -FieldPath "$FieldPath.$fieldName"
        }
        return
    }
    if ($Value -is [System.Collections.IEnumerable] -and $Value -isnot [string]) {
        $index = 0
        foreach ($item in $Value) {
            Assert-SsasHealthPrivacyObject -Value $item -Policy $Policy -ArtifactPath $ArtifactPath `
                -FieldPath "$FieldPath[$index]"
            $index++
        }
        return
    }
    if ($Value -is [string]) {
        $null = Assert-SsasHealthPrivacyText -Text $Value -Policy $Policy -ArtifactPath $ArtifactPath -FieldPath $FieldPath
    }
}

function Assert-SsasHealthPrivacyOutputTree {
    # Validate generated normalized/report/log data before declaring baseline completion.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $PackageRoot
    )

    $root = Get-SsasHealthFullPath -Path $PackageRoot
    foreach ($directoryName in @('normalized', 'reports', 'logs')) {
        $directory = Join-Path $root $directoryName
        if (-not (Test-Path -LiteralPath $directory -PathType Container)) {
            continue
        }
        $files = Get-ChildItem -LiteralPath $directory -File -Recurse -Force -ErrorAction Stop |
            Where-Object { -not ($directoryName -eq 'logs' -and $_.Name -eq 'estate-run.lock') }
        foreach ($file in $files) {
            if ($file.Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
                throw [System.IO.InvalidDataException]::new("Privacy validation rejected a linked output file in '$directoryName'.")
            }
            $relativePath = Get-SsasHealthRelativePath -Root $root -Path $file.FullName
            $null = Assert-SsasHealthPrivacyEvidence -Path $file.FullName -RelativePath $relativePath
        }
    }
}

function Get-SsasHealthAllowedDmvField {
    # An unknown or ambiguous rowset has no permissive fallback; require exactly one policy entry.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Rowset,
        [Parameter(Mandatory)]
        [object] $Allowlists
    )

    $allowlistEntries = @($Allowlists.Rowsets | Where-Object { [string]$_.Name -ceq $Rowset })
    if ($allowlistEntries.Count -ne 1) {
        throw [System.IO.InvalidDataException]::new("No unique privacy allowlist exists for DMV rowset '$Rowset'.")
    }
    $allowlistEntries[0]
}

function Protect-SsasHealthDmvXml {
    <#
    .SYNOPSIS
    Minimizes XMLA responses in memory before any evidence is written.
    .DESCRIPTION
    Removes unapproved fields/structure, aliases catalog names, and redacts
    detected values. Returns safe XML and accounting; malformed input throws.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Xml,
        [Parameter(Mandatory)]
        [string] $Rowset,
        [Parameter(Mandatory)]
        [object] $Allowlists,
        [Parameter(Mandatory)]
        [object] $Policy,
        [System.Collections.IDictionary] $CatalogAliases = @{}
    )

    $settings = [System.Xml.XmlReaderSettings]::new()
    $settings.DtdProcessing = [System.Xml.DtdProcessing]::Prohibit
    $settings.XmlResolver = $null
    $textReader = [System.IO.StringReader]::new($Xml)
    $reader = [System.Xml.XmlReader]::Create($textReader, $settings)
    $document = [System.Xml.XmlDocument]::new()
    $document.XmlResolver = $null
    try {
        $document.Load($reader)
    }
    catch {
        throw [System.IO.InvalidDataException]::new('Source response was rejected as malformed or unsafe XML.', $_.Exception)
    }
    finally {
        $reader.Dispose()
        $textReader.Dispose()
    }

    $definition = Get-SsasHealthAllowedDmvField -Rowset $Rowset -Allowlists $Allowlists
    $allowed = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($field in @($definition.AllowedFields)) {
        $null = $allowed.Add([string]$field)
    }
    $excluded = 0
    $redacted = 0
    foreach ($node in @($document.SelectNodes('//comment() | //processing-instruction()'))) {
        $null = $node.ParentNode.RemoveChild($node)
        $excluded++
    }
    $propertyNames = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($name in @($definition.AllowedPropertyNames)) {
        $null = $propertyNames.Add([string]$name)
    }

    # Accept only flat XMLA root/row documents; nested structure could bypass field-level projection.
    $roots = @($document.SelectNodes("/*[local-name()='root']"))
    $invalidRootChildren = if ($roots.Count -eq 1) {
        @($roots[0].ChildNodes | Where-Object {
                if ($_.NodeType -eq [System.Xml.XmlNodeType]::Element) {
                    $_.LocalName -ne 'row'
                }
                elseif ($_.NodeType -eq [System.Xml.XmlNodeType]::Text -or
                    $_.NodeType -eq [System.Xml.XmlNodeType]::Whitespace -or
                    $_.NodeType -eq [System.Xml.XmlNodeType]::SignificantWhitespace) {
                    -not [string]::IsNullOrWhiteSpace([string]$_.Value)
                }
                else {
                    $true
                }
            })
    }
    else {
        @()
    }
    $invalidRows = @($document.SelectNodes("//*[local-name()='row' and not(parent::*[local-name()='root'])]"))
    if ($roots.Count -ne 1 -or $invalidRootChildren.Count -gt 0 -or $invalidRows.Count -gt 0) {
        throw [System.IO.InvalidDataException]::new('Source response contains unapproved XML structure.')
    }
    foreach ($attribute in @($roots[0].Attributes)) {
        if ($attribute.Prefix -ne 'xmlns' -and $attribute.Name -ne 'xmlns') {
            $null = $roots[0].RemoveAttributeNode($attribute)
            $excluded++
        }
    }
    foreach ($row in @($document.SelectNodes("//*[local-name()='row']"))) {
        foreach ($attribute in @($row.Attributes)) {
            $null = $row.RemoveAttributeNode($attribute)
            $excluded++
        }
        foreach ($child in @($row.ChildNodes | Where-Object {
                    if ($_.NodeType -eq [System.Xml.XmlNodeType]::Element) {
                        $false
                    }
                    elseif ($_.NodeType -eq [System.Xml.XmlNodeType]::Text -or
                        $_.NodeType -eq [System.Xml.XmlNodeType]::Whitespace -or
                        $_.NodeType -eq [System.Xml.XmlNodeType]::SignificantWhitespace) {
                        -not [string]::IsNullOrWhiteSpace([string]$_.Value)
                    }
                    else {
                        $true
                    }
                })) {
            $null = $row.RemoveChild($child)
            $excluded++
        }
        if ($Rowset -eq 'DISCOVER_PROPERTIES') {
            $propertyNameNode = @($row.ChildNodes | Where-Object {
                    $_.NodeType -eq [System.Xml.XmlNodeType]::Element -and $_.LocalName -eq 'PropertyName'
                } | Select-Object -First 1)
            if ($propertyNameNode.Count -eq 0 -or -not $propertyNames.Contains([string]$propertyNameNode[0].InnerText)) {
                $excluded += $row.ChildNodes.Count
                $null = $row.ParentNode.RemoveChild($row)
                continue
            }
        }

        foreach ($field in @($row.ChildNodes | Where-Object NodeType -eq ([System.Xml.XmlNodeType]::Element))) {
            if (@($field.SelectNodes(".//*")).Count -gt 0) {
                $excluded++
                $null = $row.RemoveChild($field)
                continue
            }
            foreach ($attribute in @($field.Attributes)) {
                $null = $field.RemoveAttributeNode($attribute)
                $excluded++
            }
            if (-not $allowed.Contains([string]$field.LocalName)) {
                $excluded++
                $null = $row.RemoveChild($field)
                continue
            }
            if ($Rowset -eq 'DBSCHEMA_CATALOGS' -and $field.LocalName -eq 'CATALOG_NAME') {
                $catalogName = [string]$field.InnerText
                if ($catalogName -notin $CatalogAliases.Keys) {
                    throw [System.IO.InvalidDataException]::new('Catalog privacy alias is unavailable.')
                }
                $alias = [string]$CatalogAliases[$catalogName]
                $replacement = $document.CreateElement('CATALOG_ID')
                $replacement.InnerText = $alias
                $null = $row.ReplaceChild($replacement, $field)
                continue
            }
            $detections = @(Get-SsasHealthPrivacyDetection -Text ([string]$field.InnerText) -Policy $Policy)
            if ($detections.Count -gt 0) {
                $field.InnerText = '[REDACTED]'
                $redacted++
            }
        }
        if ($row.ChildNodes.Count -eq 0) {
            $null = $row.ParentNode.RemoveChild($row)
        }
    }
    [pscustomobject]@{
        Xml = $document.OuterXml
        RowCount = @($document.SelectNodes("//*[local-name()='row']")).Count
        ExcludedFieldCount = $excluded
        RedactedFieldCount = $redacted
        RedactionApplied = ($excluded + $redacted) -gt 0
    }
}

function Assert-SsasHealthPrivacyEvidence {
    <#
    .SYNOPSIS
    Rejects unsupported offline evidence paths, shapes, or sensitive content.
    .DESCRIPTION
    Validates by known artifact role, policy and schema; raw files are read-only.
    Unknown fields/paths cannot be silently stripped from imported evidence.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Path,
        [Parameter(Mandatory)]
        [string] $RelativePath
    )

    $bundle = Get-SsasHealthPrivacyPolicy
    $policy = $bundle.Policy
    $normalized = $RelativePath.Replace('\', '/')
    $pathDetections = @(Get-SsasHealthPrivacyDetection -Text $normalized -Policy $policy)
    if ($pathDetections.Count -gt 0) {
        $detectorIds = @($pathDetections | ForEach-Object DetectorId | Sort-Object -Unique) -join ','
        throw [System.IO.InvalidDataException]::new(
            "Privacy validation rejected an identifying artifact path (detectors: $detectorIds; policy $($policy.PolicyVersion))."
        )
    }
    $item = Get-Item -LiteralPath $Path -ErrorAction Stop
    $redactionApplied = $false
    $redactedFieldCount = 0
    $excludedFieldCount = 0
    $pseudonymizationApplied = $false
    $privacyReasonCodes = [System.Collections.Generic.List[string]]::new()
    $rawEvidenceSchema = Get-SsasHealthRawEvidenceSchemaPath -RelativePath $normalized
    $isDmvRowsetArtifact = $normalized -match '^runs/[^/]+/[^/]+/ssas/dmv/(?:(?:catalog-[0-9]{4,6})/)?[A-Z0-9_]+\.(?:xml|json|csv)$'
    if ($normalized -match '^runs/' -and -not $isDmvRowsetArtifact -and -not $rawEvidenceSchema) {
        throw [System.IO.InvalidDataException]::new("Privacy validation rejected an unsupported evidence type at '$normalized'.")
    }
    $maximumArtifactBytes = if ($rawEvidenceSchema -and
        [System.IO.Path]::GetFileName($rawEvidenceSchema) -eq 'ssas-dmv-snapshots.schema.json') { 8MB } else { 16MB }
    if ($item.Length -gt $maximumArtifactBytes) {
        throw [System.IO.InvalidDataException]::new("Privacy validation rejected an oversized artifact: '$normalized'.")
    }
    if ($rawEvidenceSchema -and [System.IO.Path]::GetExtension($Path) -ieq '.json' -and
        -not (Test-Json -LiteralPath $Path -SchemaFile $rawEvidenceSchema -ErrorAction Stop)) {
        throw [System.IO.InvalidDataException]::new("Privacy validation rejected schema-invalid evidence at '$normalized'.")
    }

    if ($normalized -eq 'inventory.csv') {
        $rows = @(Import-Csv -LiteralPath $Path -ErrorAction Stop)
        if ($rows.Count -eq 0) {
            throw [System.IO.InvalidDataException]::new('Privacy validation rejected an empty inventory.')
        }
        $columns = @($rows[0].PSObject.Properties.Name)
        if (@($columns | Where-Object { $_ -notin @($policy.AllowedInventoryFields) }).Count -gt 0 -or
            @($policy.AllowedInventoryFields | Where-Object { $_ -notin $columns }).Count -gt 0) {
            throw [System.IO.InvalidDataException]::new('Inventory contains fields outside the privacy allowlist.')
        }
        foreach ($row in $rows) {
            if ([string]$row.InstanceId -notmatch '^instance-[0-9]{4,6}$') {
                throw [System.IO.InvalidDataException]::new('Inventory InstanceId must be an opaque instance alias.')
            }
            foreach ($column in $columns) {
                $null = Assert-SsasHealthPrivacyText -Text ([string]$row.$column) -Policy $policy `
                    -ArtifactPath $normalized -FieldPath $column
            }
        }
        $pseudonymizationApplied = $true
        $privacyReasonCodes.Add('OpaqueInstanceAliases')
    }
    elseif ($normalized -match '^runs/[^/]+/[^/]+/ssas/dmv/(?:(?<CatalogId>catalog-[0-9]{4,6})/)?(?<Rowset>[A-Z0-9_]+)\.(?<Extension>xml|json|csv)$') {
        $rowset = $Matches.Rowset
        $catalogIdFromPath = $Matches.CatalogId
        $definition = Get-SsasHealthAllowedDmvField -Rowset $rowset -Allowlists $bundle.Allowlists
        if (@($definition.AllowedFields).Count -eq 0) {
            throw [System.IO.InvalidDataException]::new("Privacy policy excludes DMV rowset '$rowset'.")
        }
        $allowed = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
        foreach ($field in @($definition.AllowedFields)) { $null = $allowed.Add([string]$field) }
        $extension = [System.IO.Path]::GetExtension($Path).ToLowerInvariant()
        $rows = @()
        if ($extension -eq '.xml') {
            $xml = [System.Xml.XmlDocument]::new()
            $xml.XmlResolver = $null
            $settings = [System.Xml.XmlReaderSettings]::new()
            $settings.DtdProcessing = [System.Xml.DtdProcessing]::Prohibit
            $settings.XmlResolver = $null
            $reader = [System.Xml.XmlReader]::Create($Path, $settings)
            try {
                $xml.Load($reader)
            }
            catch {
                throw [System.IO.InvalidDataException]::new("Privacy validation rejected malformed XML: '$normalized'.", $_.Exception)
            }
            finally {
                $reader.Dispose()
            }
            $rawXml = [System.IO.File]::ReadAllText($Path)
            $null = Assert-SsasHealthPrivacyText -Text $rawXml -Policy $policy `
                -ArtifactPath $normalized -FieldPath '$xml'
            $roots = @($xml.SelectNodes("/*[local-name()='root']"))
            $commentsAndInstructions = @($xml.SelectNodes('//comment() | //processing-instruction()'))
            $invalidRows = @($xml.SelectNodes("//*[local-name()='row' and not(parent::*[local-name()='root'])]"))
            $invalidRootChildren = if ($roots.Count -eq 1) {
                @($roots[0].ChildNodes | Where-Object {
                        if ($_.NodeType -eq [System.Xml.XmlNodeType]::Element) {
                            $_.LocalName -ne 'row'
                        }
                        elseif ($_.NodeType -eq [System.Xml.XmlNodeType]::Text -or
                            $_.NodeType -eq [System.Xml.XmlNodeType]::Whitespace -or
                            $_.NodeType -eq [System.Xml.XmlNodeType]::SignificantWhitespace) {
                            -not [string]::IsNullOrWhiteSpace([string]$_.Value)
                        }
                        else {
                            $true
                        }
                    })
            }
            else {
                @()
            }
            $rowsWithAttributes = @($xml.SelectNodes("//*[local-name()='row']/@*"))
            $fieldsWithAttributes = @($xml.SelectNodes("//*[local-name()='row']/*/@*"))
            $nestedFields = @($xml.SelectNodes("//*[local-name()='row']/*/*"))
            $invalidRowsWithText = @(
                foreach ($row in @($xml.SelectNodes("//*[local-name()='row']"))) {
                    @($row.ChildNodes | Where-Object {
                            $_.NodeType -ne [System.Xml.XmlNodeType]::Element -and
                            -not [string]::IsNullOrWhiteSpace([string]$_.Value)
                        })
                }
            )
            $invalidRootAttributes = if ($roots.Count -eq 1) {
                @($roots[0].Attributes | Where-Object { $_.Prefix -ne 'xmlns' -and $_.Name -ne 'xmlns' })
            }
            else {
                @()
            }
            if ($roots.Count -ne 1 -or $commentsAndInstructions.Count -gt 0 -or
                $invalidRows.Count -gt 0 -or $invalidRootChildren.Count -gt 0 -or
                $rowsWithAttributes.Count -gt 0 -or $fieldsWithAttributes.Count -gt 0 -or
                $nestedFields.Count -gt 0 -or $invalidRowsWithText.Count -gt 0 -or
                $invalidRootAttributes.Count -gt 0) {
                throw [System.IO.InvalidDataException]::new("Privacy validation rejected unapproved XML structure in '$normalized'.")
            }
            $rows = @($xml.SelectNodes("//*[local-name()='row']") | ForEach-Object {
                    $values = [ordered]@{}
                    foreach ($field in @($_.ChildNodes | Where-Object NodeType -eq ([System.Xml.XmlNodeType]::Element))) {
                        $values[[string]$field.LocalName] = [string]$field.InnerText
                    }
                    [pscustomobject]$values
                })
        }
        elseif ($extension -eq '.json') {
            $rows = @(Read-SsasHealthJson -Path $Path)
        }
        elseif ($item.Length -gt 0) {
            $rows = @(Import-Csv -LiteralPath $Path -ErrorAction Stop)
        }
        foreach ($row in $rows) {
            $fields = if ($row -is [System.Collections.IDictionary]) {
                foreach ($key in $row.Keys) {
                    [pscustomobject]@{
                        Name = [string]$key
                        Value = $row[$key]
                    }
                }
            }
            else {
                $row.PSObject.Properties
            }
            foreach ($field in $fields) {
                $fieldName = [string]$field.Name
                if ($rowset -eq 'DBSCHEMA_CATALOGS' -and $fieldName -eq 'CATALOG_ID') {
                    if ([string]$field.Value -notmatch '^catalog-[0-9]{4,6}$') {
                        throw [System.IO.InvalidDataException]::new("Privacy validation rejected a catalog alias in '$normalized'.")
                    }
                }
                $statusDirectory = if ($catalogIdFromPath) { Split-Path -Parent (Split-Path -Parent $Path) } else { Split-Path -Parent $Path }
                $statusPath = Join-Path $statusDirectory 'collector-status.json'
                if (-not (Test-Path -LiteralPath $statusPath -PathType Leaf)) {
                    throw [System.IO.InvalidDataException]::new("Privacy provenance is missing for '$normalized'.")
                }
                $collectorStatus = Read-SsasHealthJson -Path $statusPath
                $privacyOutcomes = @($collectorStatus.Rowsets | Where-Object {
                        [string]$_.Rowset -ceq $rowset -and
                        [string]$_.CatalogId -ceq [string]$catalogIdFromPath
                    })
                if ($privacyOutcomes.Count -ne 1) {
                    throw [System.IO.InvalidDataException]::new("Privacy provenance is missing or ambiguous for '$normalized'.")
                }
                $redactionApplied = [string]$privacyOutcomes[0].RedactionState -eq 'Applied'
                $redactedFieldCount = [int]$privacyOutcomes[0].RedactedFieldCount
                $excludedFieldCount = [int]$privacyOutcomes[0].ExcludedFieldCount
                if ($redactedFieldCount -gt 0) { $privacyReasonCodes.Add('SensitiveValuesRedacted') }
                if ($excludedFieldCount -gt 0) { $privacyReasonCodes.Add('UnknownFieldsRemoved') }
                if ($rowset -eq 'DBSCHEMA_CATALOGS') {
                    $pseudonymizationApplied = $true
                    $privacyReasonCodes.Add('OpaqueCatalogAliases')
                }
                elseif (-not $allowed.Contains($fieldName)) {
                    throw [System.IO.InvalidDataException]::new("Privacy validation rejected an unapproved field in '$normalized'.")
                }
                if ($rowset -eq 'DISCOVER_PROPERTIES' -and $fieldName -eq 'PropertyName' -and
                    [string]$field.Value -notin @($definition.AllowedPropertyNames)) {
                    throw [System.IO.InvalidDataException]::new("Privacy validation rejected an unapproved property in '$normalized'.")
                }
                $null = Assert-SsasHealthPrivacyText -Text ([string]$field.Value) -Policy $policy `
                    -ArtifactPath $normalized -FieldPath $fieldName
            }
        }
    }
    else {
        if ($normalized -match '\.json$') {
            $document = Read-SsasHealthJson -Path $Path
            Assert-SsasHealthPrivacyObject -Value $document -Policy $policy -ArtifactPath $normalized -FieldPath '$'
            if ($normalized -match '^runs/[^/]+/[^/]+/ssas/config/config-summary\.json$') {
                $allowedSettings = @{}
                foreach ($entry in @($bundle.SsasConfigSettings)) {
                    $allowedSettings["$($entry.Category)|$($entry.Name)|$($entry.Unit)"] = $true
                }
                $seenSettings = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
                foreach ($setting in @($document.Configuration.Settings)) {
                    $settingKey = "$($setting.Category)|$($setting.Name)|$($setting.Unit)"
                    if (-not $allowedSettings.ContainsKey($settingKey) -or
                        -not $seenSettings.Add("$($setting.Category)|$($setting.Name)")) {
                        throw [System.IO.InvalidDataException]::new('SSAS configuration evidence contains a non-allowlisted or duplicate setting.')
                    }
                }
                $allowedDirectories = @{
                    Data = 'dir-0001'
                    Configuration = 'dir-0002'
                    Log = 'dir-0003'
                }
                $seenDirectoryRoles = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
                foreach ($directory in @($document.Directories)) {
                    if (-not $allowedDirectories.ContainsKey([string]$directory.Role) -or
                        $allowedDirectories[[string]$directory.Role] -cne [string]$directory.Alias -or
                        -not $seenDirectoryRoles.Add([string]$directory.Role)) {
                        throw [System.IO.InvalidDataException]::new('SSAS configuration evidence contains an invalid directory alias.')
                    }
                }
                $configurationStatus = [string]$document.Configuration.Status
                $logStatus = [string]$document.Log.Status
                $expectedStatus = if ($configurationStatus -eq 'Failed' -and $logStatus -eq 'Failed') {
                    'Failed'
                }
                elseif ($configurationStatus -eq 'Failed' -or $logStatus -eq 'Failed') {
                    'Partial'
                }
                elseif ($configurationStatus -eq 'NotApplicable' -and $logStatus -eq 'NotApplicable') {
                    'NotApplicable'
                }
                elseif ($configurationStatus -ne 'Succeeded' -or $logStatus -ne 'Succeeded') {
                    'Partial'
                }
                else {
                    'Succeeded'
                }
                if ([string]$document.Status -cne $expectedStatus -or
                    (($configurationStatus -eq 'Succeeded') -and $null -ne $document.Configuration.ErrorCode) -or
                    (($logStatus -eq 'Succeeded') -and $null -ne $document.Log.ErrorCode)) {
                    throw [System.IO.InvalidDataException]::new('SSAS configuration evidence status contradicts its component outcomes.')
                }
                $pseudonymizationApplied = @($document.Directories).Count -gt 0
                if ($pseudonymizationApplied) {
                    $privacyReasonCodes.Add('DirectoryRolesAliased')
                }
            }
            if ($normalized -match '(?i)/jobs/sql-agent\.json$') {
                $jobAliases = @($document.Jobs) + @($document.Schedules) + @($document.LatestHistory) |
                    Where-Object { [string]$_.JobAlias -match '^job-[0-9]{4,6}$' }
                if ($jobAliases.Count -gt 0) {
                    $pseudonymizationApplied = $true
                    $privacyReasonCodes.Add('OpaqueJobAliases')
                }
            }
        }
        elseif ($normalized -match '\.jsonl$') {
            $lineNumber = 0
            foreach ($line in [System.IO.File]::ReadLines($Path)) {
                if (-not [string]::IsNullOrWhiteSpace($line)) {
                    try {
                        $document = ConvertFrom-Json -InputObject $line -AsHashtable -Depth 100 -ErrorAction Stop
                    }
                    catch {
                        throw [System.IO.InvalidDataException]::new("Privacy validation rejected invalid JSONL in '$normalized' at line $lineNumber.", $_.Exception)
                    }
                    Assert-SsasHealthPrivacyObject -Value $document -Policy $policy -ArtifactPath $normalized -FieldPath "line[$lineNumber]"
                }
                $lineNumber++
            }
        }
        else {
            $text = [System.IO.File]::ReadAllText($Path)
            $detections = @(Get-SsasHealthPrivacyDetection -Text $text -Policy $policy)
            if ($detections.Count -gt 0) {
                $detectorIds = @($detections | ForEach-Object DetectorId | Sort-Object -Unique) -join ','
                throw [System.IO.InvalidDataException]::new(
                    "Privacy validation rejected content in '$normalized' (detectors: $detectorIds; policy $($policy.PolicyVersion))."
                )
            }
        }
        if ($normalized -match '\.csv$') {
            $csvRows = @(Import-Csv -LiteralPath $Path -ErrorAction Stop)
            if ($csvRows.Count -gt 0) {
                Assert-SsasHealthPrivacyObject -Value $csvRows -Policy $policy -ArtifactPath $normalized -FieldPath '$'
            }
        }
    }

    [pscustomobject]@{
        PolicyVersion = [string]$policy.PolicyVersion
        ValidationStatus = 'Passed'
        RedactionApplied = $redactionApplied
        RedactedFieldCount = $redactedFieldCount
        ExcludedFieldCount = $excludedFieldCount
        PseudonymizationApplied = $pseudonymizationApplied
        SensitiveContentFindingCount = 0
        PrivacyReasonCodes = @($privacyReasonCodes.ToArray() | Sort-Object -Unique)
    }
}
