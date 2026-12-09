BeforeAll {
    $script:repositoryRoot = (Resolve-Path (Join-Path $PSScriptRoot '../..')).Path
    Import-Module (Join-Path $script:repositoryRoot 'src/SSAS.HealthCheck/SSAS.HealthCheck.psd1') -Force
    $script:commands = @{}
    foreach ($command in Get-Command -Module SSAS.HealthCheck) { $script:commands[$command.Name] = $command }
    $script:guides = @(
        Get-Item -LiteralPath (Join-Path $script:repositoryRoot 'README.md'),
            (Join-Path $script:repositoryRoot 'NOTICE.md'), (Join-Path $script:repositoryRoot 'SECURITY.md')
        Get-ChildItem -LiteralPath (Join-Path $script:repositoryRoot 'docs') -Filter '*.md' -File -Recurse
    )
}

Describe 'Customer source repository' {
    It 'rejects a mismatched approved commit before creating output or running tests' {
        $output = Join-Path $TestDrive 'wrong-commit'
        { & (Join-Path $script:repositoryRoot 'tools/Invoke-RepositoryValidation.ps1') `
                -ExpectedCommitSha ('0' * 40) -OutputRoot $output } |
            Should -Throw '*does not match ExpectedCommitSha*'
        Test-Path -LiteralPath $output | Should -BeFalse
    }

    It 'keeps customer guides free of internal delivery and phase reports' {
        @($script:guides | Where-Object Name -Match 'Phase[0-9]|Implementation-Report|Test-Results|Remediation').Count |
            Should -Be 0
        $readme = Get-Content -LiteralPath (Join-Path $script:repositoryRoot 'README.md') -Raw
        $readme | Should -Match 'REPOSITORY_GUIDE\.md'
        $readme | Should -Not -Match 'Test-HandoverPackage|HANDOVER\.json|SHA256SUMS\.txt'
    }

    It 'resolves documentation files and local heading links' {
        foreach ($file in $script:guides) {
            $content = Get-Content -LiteralPath $file.FullName -Raw
            foreach ($match in [regex]::Matches($content, '\[[^\]]+\]\((?<target>[^)\s]+)\)')) {
                $target = $match.Groups['target'].Value
                if ($target -match '^(https?://|mailto:)') { continue }
                $parts = $target -split '#', 2
                $resolved = if ([string]::IsNullOrWhiteSpace($parts[0])) { $file.FullName } else {
                    [IO.Path]::GetFullPath((Join-Path $file.DirectoryName ([Uri]::UnescapeDataString($parts[0]))))
                }
                $resolved.StartsWith($script:repositoryRoot + [IO.Path]::DirectorySeparatorChar,
                    [StringComparison]::OrdinalIgnoreCase) | Should -BeTrue
                Test-Path -LiteralPath $resolved | Should -BeTrue -Because "$($file.Name) links to $target"
                if ($parts.Count -eq 2 -and [IO.Path]::GetExtension($resolved) -eq '.md') {
                    $headings = [regex]::Matches((Get-Content -LiteralPath $resolved -Raw), '(?m)^#{1,6}\s+(.+?)\s*$')
                    $slugs = @($headings | ForEach-Object {
                            ($_.Groups[1].Value.ToLowerInvariant() -replace '[^\p{L}\p{N}\s_-]', '' -replace '\s', '-')
                        })
                    $slugs | Should -Contain $parts[1] -Because "$($file.Name) links to heading $target"
                }
            }
        }
    }

    It 'provides syntactically valid examples using installed command parameters and rule schemas' {
        foreach ($file in $script:guides) {
            $content = Get-Content -LiteralPath $file.FullName -Raw
            foreach ($match in [regex]::Matches($content, '(?ms)^```powershell[ \t]*\r?\n(?<code>.*?)^```')) {
                $tokens = $null
                $parseErrors = $null
                $ast = [Management.Automation.Language.Parser]::ParseInput($match.Groups['code'].Value, [ref]$tokens, [ref]$parseErrors)
                @($parseErrors).Count | Should -Be 0 -Because "$($file.Name) must have valid PowerShell examples"
                $calls = $ast.FindAll({ param($node) $node -is [Management.Automation.Language.CommandAst] }, $true)
                foreach ($call in $calls) {
                    $name = $call.GetCommandName()
                    if (-not $name -or -not $script:commands.ContainsKey($name)) { continue }
                    foreach ($parameter in $call.CommandElements |
                            Where-Object { $_ -is [Management.Automation.Language.CommandParameterAst] }) {
                        $script:commands[$name].Parameters.ContainsKey($parameter.ParameterName) |
                            Should -BeTrue -Because "$($file.Name) documents $name -$($parameter.ParameterName)"
                    }
                }
            }
            foreach ($match in [regex]::Matches($content, '(?ms)^```json[ \t]*\r?\n(?<json>.*?)^```')) {
                $json = $match.Groups['json'].Value
                $document = $json | ConvertFrom-Json
                if ($document.SchemaVersion -eq '2.0.0' -and $document.Rules) {
                    Test-Json -Json $json -SchemaFile (Join-Path $script:repositoryRoot 'schemas/rules/rules.schema.json') |
                        Should -BeTrue
                }
            }
        }
    }

    It 'retains every statically referenced module resource' {
        foreach ($file in Get-ChildItem -LiteralPath (Join-Path $script:repositoryRoot 'src') -File -Recurse) {
            $content = Get-Content -LiteralPath $file.FullName -Raw
            foreach ($match in [regex]::Matches($content, 'Join-Path \$PSScriptRoot ''(?<relative>\.\./[^'']+)''')) {
                $relative = $match.Groups['relative'].Value
                if ($relative -notmatch '\.(json|psd1|ps1)$') { continue }
                Test-Path -LiteralPath (Join-Path $file.DirectoryName $relative) -PathType Leaf |
                    Should -BeTrue -Because "$($file.Name) requires $relative"
            }
        }
    }

    It 'connects each runtime configuration JSON to installed code or another configuration file' {
        $code = @(foreach ($directory in @('src', 'tools')) {
            Get-ChildItem -LiteralPath (Join-Path $script:repositoryRoot $directory) -File -Recurse |
                Where-Object Extension -in @('.ps1', '.psm1', '.psd1') |
                ForEach-Object { Get-Content -LiteralPath $_.FullName -Raw }
        }) -join "`n"
        $configurationFiles = @(Get-ChildItem -LiteralPath (Join-Path $script:repositoryRoot 'config') -Filter '*.json' -File -Recurse)
        foreach ($file in $configurationFiles) {
            $otherConfiguration = @($configurationFiles | Where-Object FullName -ne $file.FullName |
                ForEach-Object { Get-Content -LiteralPath $_.FullName -Raw }) -join "`n"
            ($code.Contains($file.Name) -or $otherConfiguration.Contains($file.Name)) |
                Should -BeTrue -Because "$($file.Name) needs an installed consumer or policy reference, not documentation alone"
        }
    }

    It 'runs one synthetic server from source without collection or developer runtime dependencies' {
        $smokeScript = Join-Path $TestDrive 'smoke.ps1'
        @'
param([string] $RepositoryRoot, [string] $EvidenceRoot)
$ErrorActionPreference = 'Stop'
& (Join-Path $RepositoryRoot 'tools/Test-Dependencies.ps1') -RuntimeOnly | Out-Null
& (Join-Path $RepositoryRoot 'tools/New-SyntheticEvidence.ps1') -OutputRoot $EvidenceRoot -SingleServer | Out-Null
Import-Module (Join-Path $RepositoryRoot 'src/SSAS.HealthCheck/SSAS.HealthCheck.psd1') -Force
$inventory = @(Import-Csv (Join-Path $EvidenceRoot 'inventory.csv'))
if ($inventory.Count -ne 1 -or $inventory[0].Platform -ne 'OnPremises') {
    throw 'Smoke input must contain exactly one OnPremises server.'
}
$manifestPath = Join-Path $EvidenceRoot 'manifest.json'
$manifestHash = (Get-FileHash $manifestPath -Algorithm SHA256).Hash
$assessment = Invoke-SsasHealthBaseline -PackageRoot $EvidenceRoot -RulesPath (Join-Path $RepositoryRoot 'config/rules/baseline.json')
if ($assessment.Status -ne 'Succeeded' -or $assessment.Completeness -ne 'Complete') {
    throw 'Single-server offline assessment did not succeed.'
}
$diagnostic = Invoke-SsasHealthDiagnosticCorrelation -PackageRoot $EvidenceRoot -Confirm:$false
$executive = Publish-SsasHealthExecutiveSummary -PackageRoot $EvidenceRoot -Confirm:$false
$summary = Get-Content -LiteralPath $executive.ExecutivePath -Raw | ConvertFrom-Json
if ($summary.Counts.Server -ne 1 -or $diagnostic.ServerCount -ne 1 -or
    (Get-FileHash $manifestPath -Algorithm SHA256).Hash -cne $manifestHash) {
    throw 'Report identity or sealed manifest changed unexpectedly.'
}
[pscustomobject]@{
    Status = $assessment.Status
    ServerCount = $summary.Counts.Server
    ExecutionStatus = $summary.ExecutionStatus
    HasHtml = Test-Path (Join-Path $EvidenceRoot 'reports/assessment-review.html')
    HasCsv = Test-Path (Join-Path $EvidenceRoot 'reports/server-assessment-summary.csv')
} | ConvertTo-Json -Compress
'@ | Set-Content -LiteralPath $smokeScript -Encoding utf8
        $processPath = (Get-Process -Id $PID).Path
        $output = @(& $processPath -NoLogo -NoProfile -File $smokeScript `
                -RepositoryRoot $script:repositoryRoot -EvidenceRoot (Join-Path $TestDrive 'single-server-evidence'))
        $LASTEXITCODE | Should -Be 0
        $result = ($output -join "`n") | ConvertFrom-Json
        $result.Status | Should -BeExactly 'Succeeded'
        $result.ServerCount | Should -Be 1
        $result.ExecutionStatus | Should -BeNullOrEmpty
        $result.HasHtml | Should -BeTrue
        $result.HasCsv | Should -BeTrue
    }
}
