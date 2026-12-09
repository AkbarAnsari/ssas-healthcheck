function Read-SsasHealthPlatformData {
    [CmdletBinding()]
    param()

    $root = Join-Path $PSScriptRoot '../../../config/platform'
    $schemaRoot = Join-Path $PSScriptRoot '../../../schemas/config'
    $capabilityJson = [IO.File]::ReadAllText((Join-Path $root 'platform-capabilities-v1.json'))
    $collectorJson = [IO.File]::ReadAllText((Join-Path $root 'collector-compatibility-v1.json'))
    if (-not (Test-Json -Json $capabilityJson -SchemaFile (Join-Path $schemaRoot 'platform-capabilities.schema.json') -ErrorAction Stop) -or
        -not (Test-Json -Json $collectorJson -SchemaFile (Join-Path $schemaRoot 'collector-compatibility.schema.json') -ErrorAction Stop)) {
        throw [IO.InvalidDataException]::new('Platform capability data failed schema validation.')
    }
    [pscustomobject]@{
        Capabilities = ConvertFrom-Json -InputObject $capabilityJson
        Collectors = ConvertFrom-Json -InputObject $collectorJson
    }
}

function Get-SsasHealthPlatformProfile {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateSet('OnPremises', 'AzureVM', 'AzureAnalysisServices')]
        [string] $Platform
    )

    $platformProfile = @(Read-SsasHealthPlatformData).Capabilities.Platforms | Where-Object Platform -ceq $Platform
    if (@($platformProfile).Count -ne 1) { throw [IO.InvalidDataException]::new("Platform '$Platform' is not declared exactly once.") }
    $platformProfile
}

function Get-SsasHealthCollectorCompatibility {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [ValidateSet('OnPremises', 'AzureVM', 'AzureAnalysisServices')] [string] $Platform,
        [Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string] $Collector,
        [string[]] $DeniedPermissions = @(),
        [string[]] $UnavailableDependencies = @(),
        [string[]] $MissingConfiguration = @()
    )

    $data = Read-SsasHealthPlatformData
    $entry = @($data.Collectors.Collectors | Where-Object Collector -ceq $Collector)
    if ($entry.Count -ne 1) { throw [ArgumentException]::new("Collector '$Collector' is not registered.") }
    $entry = $entry[0]
    $platformProfile = Get-SsasHealthPlatformProfile -Platform $Platform
    $capabilityState = [string]$platformProfile.Capabilities.($entry.Capability)
    $status = if ($capabilityState -ceq 'NotApplicable') {
        'NotApplicable'
    }
    elseif ($Platform -cnotin @($entry.SupportedPlatforms) -or $capabilityState -ceq 'Unsupported') {
        'Unsupported'
    }
    elseif (@($DeniedPermissions | Where-Object { $_ -cin @($entry.RequiredPermissions) }).Count -gt 0) {
        'PermissionDenied'
    }
    elseif (@($UnavailableDependencies | Where-Object { $_ -cin @($entry.RequiredDependencies) }).Count -gt 0 -or
        @($MissingConfiguration | Where-Object { $_ -cin @($entry.RequiredConfiguration) }).Count -gt 0) {
        'Unavailable'
    }
    elseif ($capabilityState -ceq 'NotVerified') {
        'NotVerified'
    }
    else {
        $capabilityState
    }
    $reason = switch ($status) {
        NotApplicable { 'PlatformDoesNotExposeCapability' }
        Unsupported { 'CollectorDoesNotSupportPlatform' }
        PermissionDenied { 'RequiredPermissionDenied' }
        Unavailable { 'RequiredDependencyOrConfigurationUnavailable' }
        NotVerified { 'LivePlatformValidationRequired' }
        default { 'CapabilityAvailable' }
    }
    [pscustomobject]@{
        Platform = $Platform; Collector = $entry.Collector; Capability = $entry.Capability
        Status = $status; ReasonCode = $reason
        RequiredPermissions = @($entry.RequiredPermissions)
        RequiredDependencies = @($entry.RequiredDependencies)
        RequiredConfiguration = @($entry.RequiredConfiguration)
        CapabilityPrerequisites = @($entry.CapabilityPrerequisites)
        OutputSchema = $entry.OutputSchema
    }
}

function Resolve-SsasHealthPlatformAuthentication {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [ValidateSet('OnPremises', 'AzureVM', 'AzureAnalysisServices')] [string] $Platform,
        [Parameter(Mandatory)] [ValidateSet('Integrated', 'Credential', 'AzureToken')] [string] $AuthenticationKind,
        [PSCredential] $Credential,
        [SecureString] $AccessToken
    )

    if ($AuthenticationKind -ceq 'Credential' -and $null -eq $Credential) {
        throw [ArgumentException]::new('Credential authentication requires an in-memory PSCredential.')
    }
    if ($AuthenticationKind -ceq 'AzureToken' -and ($null -eq $AccessToken -or $AccessToken.Length -eq 0)) {
        throw [ArgumentException]::new('AzureToken authentication requires an in-memory SecureString.')
    }
    if ($Platform -ceq 'AzureAnalysisServices' -and $AuthenticationKind -cne 'AzureToken') {
        throw [NotSupportedException]::new('Azure Analysis Services currently requires token-based authentication design validation.')
    }
    [pscustomobject]@{
        AuthenticationKind = $AuthenticationKind
        Platform = $Platform
        CredentialPresent = $AuthenticationKind -ceq 'Credential'
        AccessTokenPresent = $AuthenticationKind -ceq 'AzureToken'
    }
}
