<#
.SYNOPSIS
Runs the complete Gate 1 local or hosted closure validation flow.
.DESCRIPTION
This validation-only script executes the committed test inventory and writes a
sanitized machine-readable result. It does not collect from live systems.
#>
[CmdletBinding()]
param(
    [ValidateSet('Local', 'Hosted')]
    [string] $Environment = 'Local',
    [string] $OutputRoot = (Join-Path $PSScriptRoot '../out/gate1-validation'),
    [string] $ExpectedCommitSha
)

$ErrorActionPreference = 'Stop'

function Get-SsasHealthRepositoryRoot {
    [CmdletBinding()]
    param()

    $root = & git -C (Join-Path $PSScriptRoot '..') rev-parse --show-toplevel
    if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($root)) {
        throw 'Unable to resolve the repository root.'
    }
    [System.IO.Path]::GetFullPath($root.Trim())
}

function Invoke-SsasHealthCheckedCommand {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Name,
        [Parameter(Mandatory)]
        [scriptblock] $Action,
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [System.Collections.Generic.List[object]] $Checks
    )

    & $Action
    $Checks.Add([pscustomobject]@{
            Name = $Name
            Status = 'Passed'
            Detail = $null
        })
}

function Get-SsasHealthSemanticSnapshotHash {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $PackageRoot,
        [Parameter(Mandatory)]
        [string] $Path
    )

    $normalized = Join-Path $PackageRoot 'normalized/1.0.0'
    $canonical = Get-Content -LiteralPath (Join-Path $normalized 'canonical-evidence.json') -Raw |
        ConvertFrom-Json -AsHashtable
    $canonicalSemantics = @($canonical.Evidence | Sort-Object ServerId, RelativePath | ForEach-Object {
            [ordered]@{
                ServerId = $_.ServerId
                InstanceId = $_.InstanceId
                Kind = $_.Kind
                RelativePath = $_.RelativePath
                Status = $_.Status
                ParseStatus = $_.ParseStatus
                Payload = $_.Payload
            }
        })
    $documents = [ordered]@{
        Canonical = $canonicalSemantics
    }
    foreach ($name in @(
            'completeness.json',
            'model-inventory.json',
            'rule-results.json',
            'triage.json',
            'findings.json',
            'recommendations.json'
        )) {
        $documents[$name] = Get-Content -LiteralPath (Join-Path $normalized $name) -Raw |
            ConvertFrom-Json -AsHashtable
    }
    $canonicalDocuments = ConvertTo-SsasHealthOrderedValue -Value $documents
    $json = $canonicalDocuments | ConvertTo-Json -Depth 100 -Compress
    [System.IO.File]::WriteAllText($Path, $json, [System.Text.UTF8Encoding]::new($false))
    (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant()
}

function ConvertTo-SsasHealthOrderedValue {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Value
    )

    if ($null -eq $Value) {
        return $null
    }
    if ($Value -is [System.Collections.IDictionary]) {
        $ordered = [ordered]@{}
        foreach ($key in @($Value.Keys | ForEach-Object { [string]$_ } | Sort-Object)) {
            $ordered[$key] = ConvertTo-SsasHealthOrderedValue -Value $Value[$key]
        }
        return $ordered
    }
    if ($Value -is [System.Management.Automation.PSCustomObject]) {
        $ordered = [ordered]@{}
        foreach ($name in @($Value.PSObject.Properties.Name | Sort-Object)) {
            $ordered[$name] = ConvertTo-SsasHealthOrderedValue -Value $Value.PSObject.Properties[$name].Value
        }
        return $ordered
    }
    if ($Value -is [System.Collections.IEnumerable] -and $Value -isnot [string]) {
        return @($Value | ForEach-Object { ConvertTo-SsasHealthOrderedValue -Value $_ })
    }
    $Value
}

$repositoryRoot = Get-SsasHealthRepositoryRoot
$startedAtUtc = [DateTime]::UtcNow
$commitSha = (& git -C $repositoryRoot rev-parse HEAD).Trim()
$treeSha = (& git -C $repositoryRoot rev-parse 'HEAD^{tree}').Trim()
if ($ExpectedCommitSha -and $commitSha -cne $ExpectedCommitSha) {
    throw "Committed candidate mismatch. Expected '$ExpectedCommitSha' but found '$commitSha'."
}
$branchText = [string](& git -C $repositoryRoot branch --show-current)
$branch = if (-not [string]::IsNullOrWhiteSpace($branchText)) {
    $branchText.Trim()
}
elseif (-not [string]::IsNullOrWhiteSpace($env:GITHUB_HEAD_REF)) {
    $env:GITHUB_HEAD_REF
}
else {
    "detached-$($commitSha.Substring(0, 12))"
}
$outputFullPath = [System.IO.Path]::GetFullPath($OutputRoot)
$null = New-Item -ItemType Directory -Path $outputFullPath -Force -ErrorAction Stop
$checks = [System.Collections.Generic.List[object]]::new()

Invoke-SsasHealthCheckedCommand -Name 'PowerShellSyntax' -Checks $checks -Action {
    Import-Module (Join-Path $repositoryRoot 'src/SSAS.HealthCheck/SSAS.HealthCheck.psd1') -Force
    Get-ChildItem -LiteralPath @(
        (Join-Path $repositoryRoot 'src'),
        (Join-Path $repositoryRoot 'tests'),
        (Join-Path $repositoryRoot 'tools')
    ) -Filter '*.ps1' -Recurse -File | ForEach-Object {
        $tokens = $null
        $parseErrors = $null
        $null = [System.Management.Automation.Language.Parser]::ParseFile(
            $_.FullName,
            [ref]$tokens,
            [ref]$parseErrors
        )
        if ($parseErrors.Count -gt 0) {
            throw "PowerShell parse failure in '$($_.FullName)'."
        }
    }
}
Invoke-SsasHealthCheckedCommand -Name 'PSScriptAnalyzer' -Checks $checks -Action {
    Import-Module PSScriptAnalyzer -RequiredVersion 1.24.0 -Force
    $findings = @(Invoke-ScriptAnalyzer -Path (Join-Path $repositoryRoot 'src') -Recurse -Severity Error, Warning)
    if ($findings.Count -gt 0) {
        $findings | Format-Table -AutoSize
        throw "PSScriptAnalyzer reported $($findings.Count) finding(s)."
    }
}
Invoke-SsasHealthCheckedCommand -Name 'Dependencies' -Checks $checks -Action {
    & (Join-Path $repositoryRoot 'tools/Test-Dependencies.ps1')
}
Invoke-SsasHealthCheckedCommand -Name 'SchemasAndContracts' -Checks $checks -Action {
    & (Join-Path $repositoryRoot 'tools/Test-Contracts.ps1')
}
Invoke-SsasHealthCheckedCommand -Name 'SensitiveDataRepository' -Checks $checks -Action {
    & (Join-Path $repositoryRoot 'tools/Test-SensitiveData.ps1') -RepositoryRoot $repositoryRoot
}

Import-Module Pester -RequiredVersion 5.7.1 -Force
$pester = New-PesterConfiguration
$pester.Run.Path = @(Join-Path $repositoryRoot 'tests')
$pester.Run.PassThru = $true
$pester.Run.Exit = $false
$pester.Output.Verbosity = 'Normal'
$pesterResult = Invoke-Pester -Configuration $pester
$testSuite = [ordered]@{
    Discovered = [int]$pesterResult.TotalCount
    Executed = [int]$pesterResult.PassedCount + [int]$pesterResult.FailedCount +
        [int]$pesterResult.SkippedCount + [int]$pesterResult.InconclusiveCount
    Passed = [int]$pesterResult.PassedCount
    Failed = [int]$pesterResult.FailedCount
    Skipped = [int]$pesterResult.SkippedCount
    Inconclusive = [int]$pesterResult.InconclusiveCount
    NotRun = [int]$pesterResult.NotRunCount
    CriticalSkipped = [int]$pesterResult.SkippedCount
    DurationSeconds = [Math]::Round([double]$pesterResult.Duration.TotalSeconds, 3)
    TestIdentities = @($pesterResult.Tests | ForEach-Object {
            if ($_.ExpandedName) { [string]$_.ExpandedName } else { [string]$_.Name }
        } | Where-Object { $_ } | Sort-Object -Unique)
}
if ($testSuite.Failed -ne 0 -or $testSuite.Inconclusive -ne 0 -or
    $testSuite.Skipped -ne 0 -or $testSuite.NotRun -ne 0) {
    throw 'Gate 1 requires zero failed, skipped, inconclusive, or not-run tests.'
}
$checks.Add([pscustomobject]@{ Name = 'CompletePesterSuite'; Status = 'Passed'; Detail = $null })

$packageA = Join-Path $outputFullPath 'synthetic-a'
$packageB = Join-Path $outputFullPath 'synthetic-b'
foreach ($path in @($packageA, $packageB)) {
    if (Test-Path -LiteralPath $path) {
        Remove-Item -LiteralPath $path -Recurse -Force
    }
    & (Join-Path $repositoryRoot 'tools/New-SyntheticEvidence.ps1') -OutputRoot $path | Out-Null
    Import-Module (Join-Path $repositoryRoot 'src/SSAS.HealthCheck/SSAS.HealthCheck.psd1') -Force
    $assessment = Invoke-SsasHealthBaseline `
        -PackageRoot $path `
        -RulesPath (Join-Path $repositoryRoot 'config/rules/baseline.json')
    if ($assessment.Status -ne 'Succeeded') {
        throw "Synthetic assessment unexpectedly returned '$($assessment.Status)'."
    }
}
$snapshotA = Join-Path $outputFullPath 'semantic-a.json'
$snapshotB = Join-Path $outputFullPath 'semantic-b.json'
$hashA = Get-SsasHealthSemanticSnapshotHash -PackageRoot $packageA -Path $snapshotA
$hashB = Get-SsasHealthSemanticSnapshotHash -PackageRoot $packageB -Path $snapshotB
if ($hashA -cne $hashB) {
    throw 'Repeated synthetic assessment semantics are not deterministic.'
}
$generatedFiles = @(Get-ChildItem -LiteralPath $outputFullPath -File -Recurse -Force)
& (Join-Path $repositoryRoot 'tools/Test-SensitiveData.ps1') `
    -RepositoryRoot $repositoryRoot `
    -FilePath @($generatedFiles.FullName)
$checks.Add([pscustomobject]@{ Name = 'GeneratedOutputSensitiveData'; Status = 'Passed'; Detail = $null })

$packageStage = Join-Path $outputFullPath 'package-stage'
$null = New-Item -ItemType Directory -Path $packageStage -Force -ErrorAction Stop
foreach ($relative in @(
        'src', 'tools', 'queries', 'profiles', 'schemas', 'config', 'docs',
        'README.md', 'CHANGELOG.md', 'NOTICE.md', 'SECURITY.md', 'dependencies.lock.json'
    )) {
    $source = Join-Path $repositoryRoot $relative
    if (-not (Test-Path -LiteralPath $source)) {
        throw "Required package input is missing: $relative"
    }
    Copy-Item -LiteralPath $source -Destination $packageStage -Recurse -Force -ErrorAction Stop
}
$expectedPackageRoots = @(
    'src', 'tools', 'queries', 'profiles', 'schemas', 'config', 'docs',
    'README.md', 'CHANGELOG.md', 'NOTICE.md', 'SECURITY.md', 'dependencies.lock.json'
)
foreach ($relative in $expectedPackageRoots) {
    if (-not (Test-Path -LiteralPath (Join-Path $packageStage $relative))) {
        throw "Package stage is missing required content: $relative"
    }
}
& (Join-Path $repositoryRoot 'tools/Test-SensitiveData.ps1') `
    -RepositoryRoot $repositoryRoot `
    -FilePath @(Get-ChildItem -LiteralPath $packageStage -File -Recurse -Force | ForEach-Object FullName)
$checks.Add([pscustomobject]@{ Name = 'PackageContent'; Status = 'Passed'; Detail = $null })

$moduleVersion = (Import-PowerShellDataFile `
    -LiteralPath (Join-Path $repositoryRoot 'src/SSAS.HealthCheck/SSAS.HealthCheck.psd1')).ModuleVersion.ToString()
$pesterVersion = (Get-Module Pester | Sort-Object Version -Descending | Select-Object -First 1).Version.ToString()
$analyzerVersion = (Get-Module PSScriptAnalyzer | Sort-Object Version -Descending | Select-Object -First 1).Version.ToString()
$gitStatus = @(& git -C $repositoryRoot status --porcelain --untracked-files=all)
if ($gitStatus.Count -gt 0) {
    throw "Validation changed the tracked repository or introduced untracked files: $($gitStatus -join '; ')"
}
$endedAtUtc = [DateTime]::UtcNow
$evidence = [ordered]@{
    EvidenceSchemaVersion = '1.0.0'
    Repository = (& git -C $repositoryRoot config --get remote.origin.url).Trim()
    Branch = $branch
    CommitSha = $commitSha
    TreeSha = $treeSha
    Environment = $Environment
    StartedAtUtc = $startedAtUtc.ToString('o')
    EndedAtUtc = $endedAtUtc.ToString('o')
    Runner = if ($env:GITHUB_RUNNER_OS) {
        "GitHub Actions / $env:GITHUB_RUNNER_OS / $env:ImageOS"
    }
    else {
        "$([System.Environment]::OSVersion.Platform) $([System.Environment]::OSVersion.Version)"
    }
    PowerShellVersion = "$($PSVersionTable.PSVersion.Major).$($PSVersionTable.PSVersion.Minor).$($PSVersionTable.PSVersion.Patch)"
    PesterVersion = $pesterVersion
    PSScriptAnalyzerVersion = $analyzerVersion
    ModuleVersion = $moduleVersion
    Checks = @($checks.ToArray())
    TestSuite = $testSuite
    Determinism = [ordered]@{
        SemanticSnapshotSha256A = $hashA
        SemanticSnapshotSha256B = $hashB
        Equivalent = $true
    }
    FinalGitStatus = @($gitStatus)
    ExitCode = 0
}
$evidenceJson = $evidence | ConvertTo-Json -Depth 100
$schemaPath = Join-Path $repositoryRoot 'schemas/closure/gate1-validation.schema.json'
if (-not (Test-Json -Json $evidenceJson -SchemaFile $schemaPath -ErrorAction Stop)) {
    throw 'Generated Gate 1 validation evidence does not match its schema.'
}
$evidencePath = Join-Path $outputFullPath 'gate1-validation.json'
[System.IO.File]::WriteAllText($evidencePath, $evidenceJson, [System.Text.UTF8Encoding]::new($false))
Write-Output $evidencePath
