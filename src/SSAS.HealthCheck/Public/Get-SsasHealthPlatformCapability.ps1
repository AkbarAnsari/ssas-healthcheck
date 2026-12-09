function Get-SsasHealthPlatformCapability {
    <#
    .SYNOPSIS
    Resolves registered collectors for a platform without executing them.
    .DESCRIPTION
    NotApplicable is used only for a capability the platform does not expose.
    PermissionDenied, Unavailable, Unsupported, and NotVerified remain distinct.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [ValidateSet('OnPremises', 'AzureVM', 'AzureAnalysisServices')] [string] $Platform,
        [string] $Collector,
        [string[]] $DeniedPermissions = @(),
        [string[]] $UnavailableDependencies = @(),
        [string[]] $MissingConfiguration = @()
    )

    $data = Read-SsasHealthPlatformData
    if ($Collector) {
        return Get-SsasHealthCollectorCompatibility -Platform $Platform -Collector $Collector `
            -DeniedPermissions $DeniedPermissions -UnavailableDependencies $UnavailableDependencies `
            -MissingConfiguration $MissingConfiguration
    }
    foreach ($entry in @($data.Collectors.Collectors)) {
        Get-SsasHealthCollectorCompatibility -Platform $Platform -Collector $entry.Collector `
            -DeniedPermissions $DeniedPermissions -UnavailableDependencies $UnavailableDependencies `
            -MissingConfiguration $MissingConfiguration
    }
}
