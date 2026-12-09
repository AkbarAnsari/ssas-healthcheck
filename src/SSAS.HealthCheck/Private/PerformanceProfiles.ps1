function Read-SsasHealthPerformanceProfile {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string] $Name
    )

    $path = Join-Path $PSScriptRoot '../../../config/perf/sampling-profiles-v1.json'
    $schema = Join-Path $PSScriptRoot '../../../schemas/config/performance-profile.schema.json'
    if (-not (Test-Json -LiteralPath $path -SchemaFile $schema -ErrorAction Stop)) {
        throw [IO.InvalidDataException]::new('Performance sampling profile catalog does not match its schema.')
    }
    $profiles = @(Read-SsasHealthJson -Path $path).Profiles
    $profileMatches = @($profiles | Where-Object Name -ceq $Name)
    if ($profileMatches.Count -ne 1 -or [int]$profileMatches[0].DurationSeconds % [int]$profileMatches[0].SampleIntervalSeconds -ne 0) {
        throw [ArgumentException]::new("Performance profile '$Name' is unknown or invalid.")
    }
    $profileMatches[0]
}
