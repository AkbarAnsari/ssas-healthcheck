function Test-SsasHealthPlatformPreflight {
    <#
    .SYNOPSIS
    Validates platform endpoint, auth shape, dependencies, permissions and destination.
    .DESCRIPTION
    AAS live behavior remains NotVerified until a real endpoint has been validated.
    Credentials and tokens remain in memory and are never returned.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)] [ValidateSet('OnPremises', 'AzureVM', 'AzureAnalysisServices')] [string] $Platform,
        [Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string] $Endpoint,
        [Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string] $EvidenceDestination,
        [ValidateSet('Integrated', 'Credential', 'AzureToken')] [string] $AuthenticationKind = 'Integrated',
        [PSCredential] $Credential,
        [SecureString] $AccessToken,
        [string] $AzureResourceId,
        [string[]] $DeniedPermissions = @(),
        [string[]] $AvailableDependencies = @(),
        [switch] $ProbeConnectivity
    )

    $checks = [Collections.Generic.List[object]]::new()
    $add = { param($Name, $Status, $ReasonCode) $checks.Add([pscustomobject]@{ Check = $Name; Status = $Status; ReasonCode = $ReasonCode }) }
    $auth = $null
    try {
        $auth = Resolve-SsasHealthPlatformAuthentication -Platform $Platform -AuthenticationKind $AuthenticationKind `
            -Credential $Credential -AccessToken $AccessToken
        & $add Authentication Supported $null
    }
    catch [NotSupportedException] { & $add Authentication NotVerified $null }
    catch { & $add Authentication Unavailable $_.Exception.GetType().Name }

    $endpointStatus = if ($Platform -ceq 'AzureAnalysisServices') {
        if ($Endpoint -cmatch '^asazure://[A-Za-z0-9.-]+\.asazure\.windows\.net/[A-Za-z0-9-]+$') { 'Supported' } else { 'Unavailable' }
    }
    elseif ([string]::IsNullOrWhiteSpace($Endpoint)) { 'Unavailable' } else { 'Supported' }
    & $add Endpoint $endpointStatus $(if ($endpointStatus -eq 'Supported') { $null } else { 'EndpointInvalid' })

    $destinationRoot = Get-SsasHealthFullPath -Path $EvidenceDestination
    $probePath = $destinationRoot
    while (-not (Test-Path -LiteralPath $probePath) -and $probePath) {
        $probePath = [IO.Directory]::GetParent($probePath)?.FullName
    }
    $destinationWritable = $probePath -and (Test-Path -LiteralPath $probePath -PathType Container)
    & $add EvidenceDestination $(if ($destinationWritable) { 'Supported' } else { 'Unavailable' }) `
        $(if ($destinationWritable) { $null } else { 'DestinationUnavailable' })

    $required = @('Invoke-ASCmd')
    $missing = @($required | Where-Object { $_ -notin $AvailableDependencies -and -not (Get-Command -Name $_ -ErrorAction SilentlyContinue) })
    & $add XmlaDependency $(if ($missing) { 'Unavailable' } else { 'Supported' }) $(if ($missing) { 'InvokeASCmdUnavailable' } else { $null })

    if ($Platform -in @('AzureVM', 'AzureAnalysisServices') -and [string]::IsNullOrWhiteSpace($AzureResourceId)) {
        & $add AzureResourceConfiguration Unavailable AzureResourceIdRequired
    }
    elseif ($Platform -in @('AzureVM', 'AzureAnalysisServices')) {
        & $add AzureResourceConfiguration Supported $null
    }

    if (@($DeniedPermissions).Count -gt 0) {
        & $add Permissions PermissionDenied RequiredPermissionDenied
    }
    else { & $add Permissions Supported $null }

    $connectivity = 'NotVerified'
    $connectivityReason = 'LiveProbeNotRequested'
    if ($ProbeConnectivity) {
        if (-not $PSCmdlet.ShouldProcess($Endpoint, 'Run read-only XMLA discovery preflight')) {
            $connectivityReason = 'ProbeDeclined'
        }
        elseif ($Platform -ceq 'AzureAnalysisServices') {
            $connectivityReason = 'AasLiveAdapterNotVerified'
        }
        elseif ($missing) {
            $connectivity = 'Unavailable'; $connectivityReason = 'InvokeASCmdUnavailable'
        }
        else {
            try {
                $invoke = @{ Server = $Endpoint; Query = '<Discover xmlns="urn:schemas-microsoft-com:xml-analysis"><RequestType>DISCOVER_SCHEMA_ROWSETS</RequestType><Restrictions /><Properties><PropertyList><Format>Tabular</Format></PropertyList></Properties></Discover>'; ErrorAction = 'Stop' }
                if ($Credential) { $invoke.Credential = $Credential }
                $null = Invoke-ASCmd @invoke
                $connectivity = 'Supported'; $connectivityReason = $null
            }
            catch {
                $connectivity = if ($_.Exception.Message -cmatch '(?i)permission|denied|unauthorized|forbidden') { 'PermissionDenied' } else { 'Unavailable' }
                $connectivityReason = 'ConnectivityProbeFailed'
            }
        }
    }
    & $add Connectivity $connectivity $connectivityReason
    if ($Platform -ceq 'AzureAnalysisServices') {
        & $add AasCompatibility NotVerified LiveValidationUnavailable
    }

    $failed = @($checks | Where-Object Status -in @('Unsupported', 'Unavailable', 'PermissionDenied'))
    $overall = if ($failed.Count -gt 0) { [string]($failed[0].Status) }
        elseif (@($checks | Where-Object Status -eq NotVerified).Count -gt 0) { 'NotVerified' }
        else { 'Supported' }
    [pscustomobject]@{
        Platform = $Platform; Status = $overall; Endpoint = $Endpoint
        AuthenticationKind = if ($auth) { $auth.AuthenticationKind } else { $AuthenticationKind }
        Checks = @($checks)
    }
}
