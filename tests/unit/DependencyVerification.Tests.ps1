BeforeAll {
    $script:repositoryRoot = Join-Path $PSScriptRoot '../..'
}

Describe 'Repository dependency verification' {
    Describe 'Dependency verification' {
        BeforeEach {
            $dependencyCheck = Join-Path $script:repositoryRoot 'tools/Test-Dependencies.ps1'
            $lock = Get-Content -LiteralPath (Join-Path $script:repositoryRoot 'dependencies.lock.json') -Raw | ConvertFrom-Json
            Mock Get-Content { $lock | ConvertTo-Json -Depth 10 } -ParameterFilter {
                $Raw -and $LiteralPath -like '*dependencies.lock.json'
            }
        }

        It 'rejects a lock that lowers the runtime floor below the module manifest' {
            $lock.runtime.powershell.minimumVersion = '7.2'
            { & $dependencyCheck } | Should -Throw '*must declare the same PowerShell minimum*'
        }

        It 'rejects new assessment-time dependencies' {
            $lock.assessmentDependencies = @(@{ name = 'SyntheticDependency'; version = '1.0' })
            { & $dependencyCheck } | Should -Throw -ErrorId 'InvalidJsonAgainstSchema*'
        }

        It 'checks development pins without requiring the collection package' {
            & $dependencyCheck | Should -Be 'Dependency lock and runtime checks passed.'
        }

        It 'does not accept an unrelated installed version of a development dependency' {
            Mock Get-Module { [pscustomobject]@{ Version = [version]'3.4.0' } } -ParameterFilter {
                $ListAvailable -and $Name -contains 'Pester'
            }
            { & $dependencyCheck } | Should -Throw '*Pinned development dependency is not installed*'
        }

        Context 'Optional Invoke-ASCmd package' {
            BeforeEach {
                $packagePath = Join-Path $TestDrive 'synthetic.nupkg'
                Set-Content -LiteralPath $packagePath -Value 'Synthetic package bytes; do not install.'
                $pin = $lock.collectionDependencies[0]
                $pin.packageSha512 = (Get-FileHash -LiteralPath $packagePath -Algorithm SHA512).Hash
            }

            It 'verifies staged bytes before installation without querying installed modules' {
                Mock Get-Module { throw 'Unexpected module discovery.' } -ParameterFilter { $ListAvailable }

                & $dependencyCheck -SqlServerPackagePath $packagePath | Should -BeLike '*package checksum verified*'
            }

            It 'rejects changed package bytes before checking installed versions' {
                Add-Content -LiteralPath $packagePath -Value 'Synthetic change'
                Mock Get-Module { throw 'Unexpected module discovery.' } -ParameterFilter { $Name -contains 'SqlServer' }

                { & $dependencyCheck -SqlServerPackagePath $packagePath -VerifyInstalled } |
                    Should -Throw '*package SHA-512 mismatch*'
            }

            It 'rejects a directory in place of the package' {
                $directory = New-Item -ItemType Directory -Path (Join-Path $TestDrive 'directory.nupkg')
                { & $dependencyCheck -SqlServerPackagePath $directory.FullName } |
                    Should -Throw '*regular .nupkg file*'
            }

            It 'requires the exact installed version only when requested' {
                Mock Get-Module { [pscustomobject]@{ Version = [version]'22.0.0' } } -ParameterFilter { $Name -contains 'SqlServer' }
                { & $dependencyCheck -SqlServerPackagePath $packagePath -VerifyInstalled } |
                    Should -Throw '*Pinned collection dependency is not installed*'

                $pinnedVersion = [version]$pin.version
                Mock Get-Module { [pscustomobject]@{ Version = $pinnedVersion } } -ParameterFilter { $Name -contains 'SqlServer' }
                & $dependencyCheck -SqlServerPackagePath $packagePath -VerifyInstalled |
                    Should -BeLike '*package checksum and installed version verified*'
            }
        }
    }

    It 'uses immutable actions and no suppressed required checks' {
        $workflow = Get-Content -LiteralPath (Join-Path $script:repositoryRoot '.github/workflows/ci.yml') -Raw
        $workflow | Should -Match 'actions/checkout@[0-9a-f]{40}'
        $workflow | Should -Match 'actions/upload-artifact@[0-9a-f]{40}'
        $workflow | Should -Not -Match 'continue-on-error'
        $workflow | Should -Match 'Invoke-RepositoryValidation\.ps1'
        $workflow | Should -Match 'if-no-files-found: error'
    }
}

Describe 'JSON Schema capability at module import' {
    BeforeAll {
        . (Join-Path $script:repositoryRoot 'src/SSAS.HealthCheck/Private/Test-SsasHealthSchemaEnforcement.ps1')
    }

    It 'refuses a module import using a validator that accepts the conditional violation' {
        $runspace = [powershell]::Create()
        try {
            $null = $runspace.AddScript({
                param($ManifestPath)
                function global:Test-Json { $true }
                Import-Module $ManifestPath -PassThru -ErrorAction Stop
            }).AddArgument((Join-Path $script:repositoryRoot 'src/SSAS.HealthCheck/SSAS.HealthCheck.psd1'))
            $runspace.Invoke().Count | Should -Be 0
            $runspace.HadErrors | Should -BeTrue
            $runspace.Streams.Error[0].Exception.Message | Should -BeLike '*did not enforce the if/then capability probe*'
        }
        finally {
            $runspace.Dispose()
        }
    }

    It 'rejects a validator that refuses the valid control' {
        Mock Test-Json { $false }
        { Test-SsasHealthSchemaEnforcement } | Should -Throw '*rejected the valid capability probe*'
    }

    It 'does not treat a validator error as an expected schema violation' {
        Mock Test-Json {
            if ($Json -eq 'false') { throw 'Synthetic validator failure.' }
            $true
        }
        { Test-SsasHealthSchemaEnforcement } | Should -Throw '*Synthetic validator failure*'
    }

    It 'rejects silent validation failure without a schema violation error' {
        Mock Test-Json { $Json -eq 'true' }
        { Test-SsasHealthSchemaEnforcement } | Should -Throw '*did not enforce the if/then capability probe*'
    }
}
