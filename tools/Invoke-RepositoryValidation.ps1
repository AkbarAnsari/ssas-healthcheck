<#
.SYNOPSIS
Validates the source repository with a single-server development check by default.
.DESCRIPTION
Checks syntax, dependencies, schemas, privacy, static analysis and focused tests.
Full is an explicit clean-commit release check, including the complete test suite
and the unchanged 92 percent source coverage gate. Neither mode contacts targets.
.PARAMETER Full
Runs the complete suite, including synthetic estate/scale scenarios. Not used
by the normal push/pull-request development check.
.PARAMETER ExpectedCommitSha
Requires validation to run against this exact commit.
.PARAMETER OutputRoot
New output directory below the repository's ignored out directory.
#>
[CmdletBinding()]
param(
    [switch] $Full,
    [string] $ExpectedCommitSha,
    [string] $OutputRoot = (Join-Path $PSScriptRoot '../out/repository-validation')
)

$ErrorActionPreference = 'Stop'
$root = (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot '..')).Path
$commit = [string](& git -C $root rev-parse HEAD)
if ($LASTEXITCODE -ne 0) { throw 'Unable to resolve the repository commit.' }
$commit = $commit.Trim()
if ($ExpectedCommitSha -and $commit -cne $ExpectedCommitSha) {
    throw 'The repository commit does not match ExpectedCommitSha.'
}
$initialStatus = @(& git -C $root status --porcelain --untracked-files=all)
if ($LASTEXITCODE -ne 0) { throw 'Unable to inspect the repository state.' }
if ($Full -and $initialStatus.Count -gt 0) {
    throw 'Full release validation requires committed, clean source before tests start.'
}
$output = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutputRoot)
$allowedOutput = (Join-Path $root 'out') + [IO.Path]::DirectorySeparatorChar
if (-not $output.StartsWith($allowedOutput, [StringComparison]::OrdinalIgnoreCase)) {
    throw 'OutputRoot must be a new directory below the repository out directory.'
}
if (Test-Path -LiteralPath $output) { throw 'OutputRoot already exists; choose a fresh validation directory.' }
$null = New-Item -ItemType Directory -Path $output -Force

& (Join-Path $PSScriptRoot 'Test-Dependencies.ps1')
if (@(Get-Module Pester | Where-Object Version -ne ([version]'5.7.1')).Count -gt 0) {
    throw 'A different Pester version is loaded. Run validation in a fresh pwsh -NoProfile process.'
}
Import-Module Pester -RequiredVersion 5.7.1 -Force
Import-Module (Join-Path $root 'src/SSAS.HealthCheck/SSAS.HealthCheck.psd1') -Force
foreach ($directory in @('src', 'tools', 'tests')) {
    foreach ($file in Get-ChildItem -LiteralPath (Join-Path $root $directory) -Recurse -File |
            Where-Object Extension -in @('.ps1', '.psm1', '.psd1')) {
        $tokens = $null
        $parseErrors = $null
        $null = [Management.Automation.Language.Parser]::ParseFile($file.FullName, [ref]$tokens, [ref]$parseErrors)
        if ($parseErrors.Count -gt 0) { throw "PowerShell syntax validation failed: $($file.Name)" }
    }
}
Import-Module PSScriptAnalyzer -RequiredVersion 1.24.0 -Force
$findings = @(foreach ($directory in @('src', 'tools')) {
    Invoke-ScriptAnalyzer -Path (Join-Path $root $directory) -Recurse -Severity Error, Warning
})
if ($findings.Count -gt 0) {
    $findings | Format-Table -AutoSize
    throw "Static analysis returned $($findings.Count) finding(s)."
}
& (Join-Path $PSScriptRoot 'Test-Contracts.ps1') -IncludeEstateFixture:$Full
& (Join-Path $PSScriptRoot 'Test-SensitiveData.ps1') -RepositoryRoot $root

$configuration = New-PesterConfiguration
$configuration.Run.PassThru = $true
$configuration.Run.Exit = $false
$configuration.Output.Verbosity = 'Normal'
if ($Full) {
    $configuration.Run.Path = Join-Path $root 'tests'
    $configuration.CodeCoverage.Enabled = $true
    $configuration.CodeCoverage.Path = Join-Path $root 'src'
    $configuration.CodeCoverage.CoveragePercentTarget = 92
    $configuration.CodeCoverage.OutputPath = Join-Path $output 'source-coverage.xml'
}
else {
    $configuration.Run.Path = @(
        'tests/unit/RepositoryDelivery.Tests.ps1'
        'tests/unit/DependencyVerification.Tests.ps1'
        'tests/unit/SSASDmvWhatIf.Tests.ps1'
        'tests/unit/SqlAgentWhatIf.Tests.ps1'
    ) | ForEach-Object { Join-Path $root $_ }
}
$result = Invoke-Pester -Configuration $configuration
$coverage = if ($Full) { $result.CodeCoverage.CoveragePercent } else { $null }
$testsPassed = $result.TotalCount -gt 0 -and $result.PassedCount -eq $result.TotalCount -and
    $result.FailedCount -eq 0 -and $result.SkippedCount -eq 0 -and
    $result.InconclusiveCount -eq 0 -and $result.NotRunCount -eq 0 -and
    $result.Result -eq 'Passed'
$coveragePassed = -not $Full -or ($result.CodeCoverage.CommandsAnalyzedCount -gt 0 -and
    (Test-Path -LiteralPath $configuration.CodeCoverage.OutputPath.Value) -and $coverage -ge 92)
$finalStatus = @(& git -C $root status --porcelain --untracked-files=all)
if ($LASTEXITCODE -ne 0) { throw 'Unable to inspect the final repository state.' }
$sourceUnchanged = ($initialStatus -join "`n") -ceq ($finalStatus -join "`n")
$passed = $testsPassed -and $coveragePassed -and $sourceUnchanged
$summary = [ordered]@{
    ValidationScope = if ($Full) { 'FullRelease' } else { 'SingleServerDevelopment' }
    CommitSha = $commit
    SourceWorktreeClean = $initialStatus.Count -eq 0
    SourceUnchanged = $sourceUnchanged
    Status = if ($passed) { 'Passed' } else { 'Failed' }
    Tests = [ordered]@{
        Total = $result.TotalCount; Passed = $result.PassedCount; Failed = $result.FailedCount
        Skipped = $result.SkippedCount; Inconclusive = $result.InconclusiveCount; NotRun = $result.NotRunCount
    }
    CoveragePercent = $coverage
    CoverageStatus = if ($Full) { if ($coveragePassed) { 'Passed' } else { 'Failed' } } else { 'NotCollected' }
    ProductionReadiness = 'NotEstablishedByAutomatedTests'
}
$summary | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath (Join-Path $output 'validation.json') -Encoding utf8
if (-not $passed) { throw 'Repository validation failed; inspect validation.json and test output.' }
Write-Output (Join-Path $output 'validation.json')
