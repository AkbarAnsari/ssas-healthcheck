BeforeAll {
    $modulePath = Join-Path $PSScriptRoot '../../src/SSAS.HealthCheck/SSAS.HealthCheck.psd1'
    $script:evidenceModule = Import-Module $modulePath -Force -PassThru
}

Describe 'Evidence capability status evaluation' {
    It 'omits capabilities that do not apply to the server platform' {
        $server = [pscustomobject]@{ Platform = 'AzureVM' }
        $requirements = [pscustomobject]@{
            Capabilities = @(
                [pscustomobject]@{
                    Id = 'host'
                    Platforms = @('OnPremises')
                    SourceType = 'File'
                    Sources = @('host/host-config.json')
                    OptionalSources = @()
                    Operator = 'All'
                }
            )
        }

        $result = & $script:evidenceModule {
            param($Server, $Requirements)
            Get-SsasHealthCapabilityResult -Server $Server -Artifacts ([object[]]::new(0)) `
                -Requirements $Requirements
        } $server $requirements

        @($result).Count | Should -Be 0
    }

    It 'keeps All-source capabilities incomplete when a required source is missing' {
        $server = [pscustomobject]@{ Platform = 'OnPremises' }
        $requirements = [pscustomobject]@{
            Capabilities = @(
                [pscustomobject]@{
                    Id = 'host'
                    Platforms = @('OnPremises')
                    SourceType = 'File'
                    Sources = @('host/host-config.json', 'host/storage-config.json')
                    OptionalSources = @()
                    Operator = 'All'
                }
            )
        }
        $artifacts = @(
            [pscustomobject]@{
                RelativePath = 'runs/run-01/SRV-01/host/host-config.json'
                Status = 'Succeeded'
                EvidenceId = 'evidence-host-config'
            }
        )

        $result = & $script:evidenceModule {
            param($Server, $Artifacts, $Requirements)
            Get-SsasHealthCapabilityResult -Server $Server -Artifacts $Artifacts `
                -Requirements $Requirements
        } $server $artifacts $requirements

        $result.Status | Should -Be 'Incomplete'
        $result.EvidenceIds | Should -Be @('evidence-host-config')
    }

    It 'does not treat a failed optional source as complete evidence' {
        $server = [pscustomobject]@{ Platform = 'AzureVM' }
        $requirements = [pscustomobject]@{
            Capabilities = @(
                [pscustomobject]@{
                    Id = 'azure'
                    Platforms = @('AzureVM')
                    SourceType = 'File'
                    Sources = @('azure/vm-inventory.json')
                    OptionalSources = @('azure/disks.json')
                    Operator = 'All'
                }
            )
        }
        $artifacts = @(
            [pscustomobject]@{
                RelativePath = 'runs/run-01/SRV-01/azure/vm-inventory.json'
                Status = 'Succeeded'
                EvidenceId = 'evidence-vm'
            }
            [pscustomobject]@{
                RelativePath = 'runs/run-01/SRV-01/azure/disks.json'
                Status = 'Failed'
                EvidenceId = 'failed-disks'
            }
        )

        $result = & $script:evidenceModule {
            param($Server, $Artifacts, $Requirements)
            Get-SsasHealthCapabilityResult -Server $Server -Artifacts $Artifacts `
                -Requirements $Requirements
        } $server $artifacts $requirements

        $result.Status | Should -Be 'Incomplete'
        $result.EvidenceIds | Should -Be @('evidence-vm')
    }

    It 'accepts any successful source when the capability operator is Any' {
        $server = [pscustomobject]@{ Platform = 'OnPremises' }
        $requirements = [pscustomobject]@{
            Capabilities = @(
                [pscustomobject]@{
                    Id = 'sample'
                    Platforms = @('OnPremises')
                    SourceType = 'File'
                    Sources = @('source-a.json', 'source-b.json')
                    OptionalSources = @()
                    Operator = 'Any'
                }
            )
        }
        $artifacts = @(
            [pscustomobject]@{
                RelativePath = 'runs/run-01/SRV-01/source-b.json'
                Status = 'Succeeded'
                EvidenceId = 'evidence-b'
            }
        )

        $result = & $script:evidenceModule {
            param($Server, $Artifacts, $Requirements)
            Get-SsasHealthCapabilityResult -Server $Server -Artifacts $Artifacts `
                -Requirements $Requirements
        } $server $artifacts $requirements

        $result.Status | Should -Be 'Complete'
        $result.EvidenceIds | Should -Be @('evidence-b')
    }
}
