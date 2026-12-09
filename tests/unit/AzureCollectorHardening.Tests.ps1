BeforeAll {
    $modulePath = Join-Path $PSScriptRoot '..\..\src\SSAS.HealthCheck\SSAS.HealthCheck.psd1'
    Import-Module $modulePath -Force

    $script:subscriptionPath = '/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/synthetic'
    $script:vmId = "$script:subscriptionPath/providers/Microsoft.Compute/virtualMachines/synthetic-vm"
    $script:nicId = "$script:subscriptionPath/providers/Microsoft.Network/networkInterfaces/synthetic-nic"
    $script:extensionPath = "$script:vmId/extensions"
    $script:metricsPath = "$script:vmId/providers/Microsoft.Insights/metrics"
    $script:sampleTime = '2025-01-01T00:05:00Z'

    function ConvertTo-SyntheticMetric {
        param([string] $Name, [object[]] $Points)

        [pscustomobject]@{
            name = @{ value = $Name }
            timeseries = @(@{ data = $Points })
        }
    }

    function Read-AzureArtifact {
        param([string] $Name)

        Get-Content -LiteralPath (Join-Path $script:azureArtifactDirectory $Name) -Raw | ConvertFrom-Json
    }
}

Describe 'Azure collector synthetic REST hardening' {
    BeforeEach {
        $script:cancelAfterVmResponse = $false
        $syntheticToken = [System.Security.SecureString]::new()
        foreach ($character in 'synthetic-bearer-canary'.ToCharArray()) {
            $syntheticToken.AppendChar($character)
        }
        $syntheticToken.MakeReadOnly()
        $script:cancellationSource = [System.Threading.CancellationTokenSource]::new()
        $captureArgs = @{
            ServerId = 'SYN-ARM-01'
            InstanceId = 'instance-0001'
            RunId = 'synthetic-arm'
            ResourceId = $script:vmId
            OutputRoot = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
            AccessToken = $syntheticToken
            ApproveAzureRead = $true
            Confirm = $false
            MetricsStartUtc = [DateTimeOffset]'2025-01-01T00:00:00Z'
            MetricsEndUtc = [DateTimeOffset]'2025-01-01T01:00:00Z'
            CancellationToken = $script:cancellationSource.Token
        }
        $script:azureArtifactDirectory = Join-Path $captureArgs.OutputRoot 'runs\synthetic-arm\SYN-ARM-01\azure'
        $null = New-Item -ItemType Directory -Path $captureArgs.OutputRoot
        [pscustomobject]@{
            ServerId = $captureArgs.ServerId
            InstanceId = $captureArgs.InstanceId
            Platform = 'AzureVM'
        } | Export-Csv -LiteralPath (Join-Path $captureArgs.OutputRoot 'inventory.csv') -Encoding utf8
        @{
            PackageSchemaVersion = '1.0.0'
            PackageVersion = '0.1.0'
            RunId = $captureArgs.RunId
            CollectionMode = 'Direct'
            CreatedAtUtc = [DateTimeOffset]::UtcNow.ToString('o')
        } | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $captureArgs.OutputRoot 'package.json') -Encoding utf8

        $script:vmResponse = [pscustomobject]@{
            id = $script:vmId
            location = 'synthetic-region'
            properties = @{
                hardwareProfile = @{ vmSize = 'Standard_D4s_v5' }
                storageProfile = @{ osDisk = @{ osType = 'Windows' }; dataDisks = @() }
                networkProfile = @{ networkInterfaces = @(@{ id = $script:nicId }) }
                provisioningState = 'Succeeded'
                instanceView = @{ statuses = @(@{ code = 'PowerState/running' }) }
            }
        }
        $script:nicResponses = @{
            $script:nicId = [pscustomobject]@{
                id = $script:nicId
                properties = [pscustomobject]@{ ipConfigurations = @() }
            }
        }
        $script:extensionResponse = [pscustomobject]@{ value = @() }
        $script:metricResponses = @{}
        $script:armUnavailable = $false
        Mock -CommandName Invoke-RestMethod -ModuleName SSAS.HealthCheck {
            param($Uri)

            $request = [uri]$Uri
            if ($request.GetLeftPart([UriPartial]::Authority) -ne 'https://management.azure.com') {
                throw 'Unexpected synthetic ARM host.'
            }
            if ($script:armUnavailable) {
                throw [System.TimeoutException]::new('SYNTHETIC_ARM_RESPONSE_MESSAGE_CANARY')
            }
            switch ($request.AbsolutePath) {
                $script:vmId {
                    if ($script:cancelAfterVmResponse) {
                        $script:cancellationSource.Cancel()
                    }
                    return $script:vmResponse
                }
                $script:extensionPath { return $script:extensionResponse }
                $script:metricsPath {
                    $encoded = [regex]::Match($request.Query, '[?&]metricnames=([^&]+)').Groups[1].Value
                    $name = [uri]::UnescapeDataString($encoded)
                    if ($script:metricResponses.ContainsKey($name)) {
                        return $script:metricResponses[$name]
                    }
                    return [pscustomobject]@{
                        value = @(ConvertTo-SyntheticMetric -Name $name -Points @(
                            @{ timeStamp = $script:sampleTime; average = 2.5; total = 100 }
                        ))
                    }
                }
                default {
                    if ($script:nicResponses.ContainsKey($request.AbsolutePath)) {
                        return $script:nicResponses[$request.AbsolutePath]
                    }
                    throw 'Unexpected synthetic ARM resource.'
                }
            }
        }
    }

    AfterEach {
        $captureArgs.AccessToken.Dispose()
        $script:cancellationSource.Dispose()
    }

    It 'rejects malformed resource IDs, invalid metrics windows, and bearer tokens before ARM access' {
        $captureArgs.ResourceId = "$script:vmId/children"
        {
            Get-SsasHealthAzureVMEvidence @captureArgs
        } | Should -Throw -ExceptionType ([System.ArgumentException]) -ExpectedMessage '*valid Azure Compute virtual machine resource ID*'

        $captureArgs.ResourceId = $script:vmId
        $captureArgs.MetricsEndUtc = $captureArgs.MetricsStartUtc
        {
            Get-SsasHealthAzureVMEvidence @captureArgs
        } | Should -Throw -ExceptionType ([System.ArgumentException]) -ExpectedMessage '*metrics window must be ordered*'

        $captureArgs.MetricsEndUtc = [DateTimeOffset]'2025-01-01T01:00:00Z'
        $captureArgs.AccessToken.Dispose()
        $invalidToken = [System.Security.SecureString]::new()
        foreach ($character in 'synthetic token'.ToCharArray()) {
            $invalidToken.AppendChar($character)
        }
        $invalidToken.MakeReadOnly()
        $captureArgs.AccessToken = $invalidToken
        {
            Get-SsasHealthAzureVMEvidence @captureArgs
        } | Should -Throw -ExceptionType ([System.ArgumentException]) -ExpectedMessage '*unsupported bearer-token characters*'

        Test-Path -LiteralPath $script:azureArtifactDirectory | Should -BeFalse
        Should -Invoke -CommandName Invoke-RestMethod -ModuleName SSAS.HealthCheck -Exactly -Times 0
    }

    It 'rejects mismatched package and inventory metadata, empty tokens, missing approval, and missing staging roots' {
        $packagePath = Join-Path $captureArgs.OutputRoot 'package.json'
        $package = Get-Content -LiteralPath $packagePath -Raw | ConvertFrom-Json
        $package.RunId = 'synthetic-other-run'
        $package | ConvertTo-Json | Set-Content -LiteralPath $packagePath -Encoding utf8
        {
            Get-SsasHealthAzureVMEvidence @captureArgs
        } | Should -Throw -ExceptionType ([System.IO.InvalidDataException]) -ExpectedMessage '*matching Direct package metadata*'

        $package.RunId = $captureArgs.RunId
        $package | ConvertTo-Json | Set-Content -LiteralPath $packagePath -Encoding utf8
        $inventoryPath = Join-Path $captureArgs.OutputRoot 'inventory.csv'
        $inventory = Import-Csv -LiteralPath $inventoryPath
        $inventory.InstanceId = 'instance-other'
        $inventory | Export-Csv -LiteralPath $inventoryPath -NoTypeInformation -Encoding utf8
        {
            Get-SsasHealthAzureVMEvidence @captureArgs
        } | Should -Throw -ExceptionType ([System.IO.InvalidDataException]) -ExpectedMessage '*must match one inventory row*'

        $inventory.InstanceId = $captureArgs.InstanceId
        $inventory | Export-Csv -LiteralPath $inventoryPath -NoTypeInformation -Encoding utf8
        $captureArgs.AccessToken.Dispose()
        $captureArgs.AccessToken = [System.Security.SecureString]::new()
        {
            Get-SsasHealthAzureVMEvidence @captureArgs
        } | Should -Throw -ExceptionType ([System.ArgumentException]) -ExpectedMessage '*length must be between 1 and 8192*'

        $captureArgs.AccessToken.Dispose()
        $validToken = [System.Security.SecureString]::new()
        foreach ($character in 'synthetic-bearer-canary'.ToCharArray()) {
            $validToken.AppendChar($character)
        }
        $validToken.MakeReadOnly()
        $captureArgs.AccessToken = $validToken
        $null = $captureArgs.Remove('ApproveAzureRead')
        {
            Get-SsasHealthAzureVMEvidence @captureArgs
        } | Should -Throw -ExceptionType ([System.InvalidOperationException]) -ExpectedMessage '*Pass -ApproveAzureRead*'

        $captureArgs.OutputRoot = Join-Path $TestDrive 'missing-staging-root'
        {
            Get-SsasHealthAzureVMEvidence @captureArgs
        } | Should -Throw -ExceptionType ([System.IO.DirectoryNotFoundException]) -ExpectedMessage '*Evidence staging directory does not exist*'

        Should -Invoke -CommandName Invoke-RestMethod -ModuleName SSAS.HealthCheck -Exactly -Times 0
    }

    It 'honors WhatIf and cancellation between ARM reads without publishing evidence' {
        $whatIfResult = Get-SsasHealthAzureVMEvidence @captureArgs -WhatIf
        $whatIfResult.Status | Should -Be 'NotCollected'
        Test-Path -LiteralPath $script:azureArtifactDirectory | Should -BeFalse
        Should -Invoke -CommandName Invoke-RestMethod -ModuleName SSAS.HealthCheck -Exactly -Times 0

        $script:cancelAfterVmResponse = $true
        {
            Get-SsasHealthAzureVMEvidence @captureArgs
        } | Should -Throw -ExceptionType ([System.Management.Automation.MethodInvocationException]) -ExpectedMessage '*operation was canceled*'

        Test-Path -LiteralPath $script:azureArtifactDirectory | Should -BeFalse
        Should -Invoke -CommandName Invoke-RestMethod -ModuleName SSAS.HealthCheck -Exactly -Times 1
    }

    It 'rejects unsealed or incomplete package inputs and unsafe output paths before ARM access' {
        $null = New-Item -ItemType File -Path (Join-Path $captureArgs.OutputRoot 'manifest.json')
        {
            Get-SsasHealthAzureVMEvidence @captureArgs
        } | Should -Throw -ExceptionType ([System.IO.InvalidDataException]) -ExpectedMessage '*before the Direct package is sealed*'

        Remove-Item -LiteralPath (Join-Path $captureArgs.OutputRoot 'manifest.json')
        Remove-Item -LiteralPath (Join-Path $captureArgs.OutputRoot 'package.json')
        {
            Get-SsasHealthAzureVMEvidence @captureArgs
        } | Should -Throw -ExceptionType ([System.IO.FileNotFoundException]) -ExpectedMessage '*Required Direct package input is missing*'

        @{
            PackageSchemaVersion = '1.0.0'
            PackageVersion = '0.1.0'
            RunId = $captureArgs.RunId
            CollectionMode = 'Direct'
            CreatedAtUtc = [DateTimeOffset]::UtcNow.ToString('o')
        } | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $captureArgs.OutputRoot 'package.json') -Encoding utf8
        Set-Content -LiteralPath (Join-Path $captureArgs.OutputRoot 'runs') -Value 'synthetic-file-not-a-directory'
        {
            Get-SsasHealthAzureVMEvidence @captureArgs
        } | Should -Throw -ExceptionType ([System.IO.InvalidDataException]) -ExpectedMessage '*output path contains a non-directory*'

        Test-Path -LiteralPath $script:azureArtifactDirectory | Should -BeFalse
        Should -Invoke -CommandName Invoke-RestMethod -ModuleName SSAS.HealthCheck -Exactly -Times 0
    }

    It 'refuses to overwrite existing Azure evidence in the selected output directory' {
        $null = New-Item -ItemType Directory -Path $script:azureArtifactDirectory -Force
        Set-Content -LiteralPath (Join-Path $script:azureArtifactDirectory 'vm-inventory.json') -Value '{"synthetic":true}'

        {
            Get-SsasHealthAzureVMEvidence @captureArgs
        } | Should -Throw -ExceptionType ([System.IO.IOException]) -ExpectedMessage '*refusing to overwrite it*'

        Should -Invoke -CommandName Invoke-RestMethod -ModuleName SSAS.HealthCheck -Exactly -Times 0
    }

    It 'records a failed disk projection and an empty network collection without fabricating healthy evidence' {
        $script:vmResponse.properties.storageProfile.dataDisks = @(
            @{ lun = 1; diskSizeGB = '0'; caching = 'ReadWrite' }
        )
        $script:vmResponse.properties.networkProfile.networkInterfaces = @()

        $result = Get-SsasHealthAzureVMEvidence @captureArgs

        $result.Status | Should -Be 'Partial'
        $result.DiskStatus | Should -Be 'Failed'
        $result.NetworkStatus | Should -Be 'Failed'
        $result.FailureCount | Should -Be 2
        $disks = Read-AzureArtifact 'disks.json'
        $disks.ErrorCode | Should -Be 'System.IO.InvalidDataException'
        $disks.Disks.Count | Should -Be 0
        $network = Read-AzureArtifact 'network.json'
        $network.ErrorCode | Should -Be 'NoNetworkInterfacesReturned'
        $network.Interfaces.Count | Should -Be 0
        Should -Invoke -CommandName Invoke-RestMethod -ModuleName SSAS.HealthCheck -Exactly -Times 9
    }

    It 'bounds excessive disk and network collections and reports each failed projection' {
        $script:vmResponse.properties.storageProfile.dataDisks = @(
            0..64 | ForEach-Object { @{ lun = $_ } }
        )
        $script:vmResponse.properties.networkProfile.networkInterfaces = @(
            1..17 | ForEach-Object { @{ id = $script:nicId } }
        )

        $result = Get-SsasHealthAzureVMEvidence @captureArgs

        $result.DiskStatus | Should -Be 'Failed'
        $result.NetworkStatus | Should -Be 'Failed'
        $result.FailureCount | Should -Be 2
        (Read-AzureArtifact 'disks.json').ErrorCode | Should -Be 'System.IO.InvalidDataException'
        (Read-AzureArtifact 'network.json').ErrorCode | Should -Be 'TooManyNetworkInterfaces'
        Should -Invoke -CommandName Invoke-RestMethod -ModuleName SSAS.HealthCheck -Exactly -Times 9
    }

    It 'aborts before requesting dependent resources or publishing an unrelated VM response' {
        $script:vmResponse.id = "$script:vmId-unrelated"

        {
            Get-SsasHealthAzureVMEvidence @captureArgs
        } | Should -Throw -ExceptionType ([System.IO.InvalidDataException]) -ExpectedMessage '*does not match the requested inventory resource*'

        Test-Path -LiteralPath $script:azureArtifactDirectory | Should -BeFalse
        Should -Invoke -CommandName Invoke-RestMethod -ModuleName SSAS.HealthCheck -Exactly -Times 1
    }

    It 'rejects cross-subscription NIC references and isolates mismatched NIC response identities' {
        $crossSubscriptionId = $script:nicId.Replace('00000000-0000-0000-0000-000000000001', '00000000-0000-0000-0000-000000000002')
        $mismatchedNicRequest = "$script:nicId-peer"
        $script:vmResponse.properties.networkProfile.networkInterfaces += @(
            @{ id = $crossSubscriptionId }
            @{ id = $mismatchedNicRequest }
        )
        $script:nicResponses[$mismatchedNicRequest] = [pscustomobject]@{
            id = "$script:nicId-unrelated"
            properties = [pscustomobject]@{ ipConfigurations = @() }
        }

        $result = Get-SsasHealthAzureVMEvidence @captureArgs

        $result.NetworkStatus | Should -Be 'Partial'
        $result.FailureCount | Should -Be 2
        $network = Read-AzureArtifact 'network.json'
        $network.Interfaces.InterfaceAlias | Should -Be @('nic-001')
        $network.Failures.InterfaceAlias | Should -Be @('nic-002', 'nic-003')
        $network.Failures.ErrorCode | Should -Be @('System.IO.InvalidDataException', 'System.IO.InvalidDataException')
        Get-Content -LiteralPath (Join-Path $script:azureArtifactDirectory 'network.json') -Raw |
            Should -Not -Match '/subscriptions/'
        Should -Invoke -CommandName Invoke-RestMethod -ModuleName SSAS.HealthCheck -Exactly -Times 0 -ParameterFilter {
            ([uri]$Uri).AbsolutePath -like '*/00000000-0000-0000-0000-000000000002/*'
        }
    }

    It 'keeps unavailable metric values distinct from zero and rejects malformed metric data' {
        $zero = @{ timeStamp = $script:sampleTime; total = 0 }
        $missing = @{ timeStamp = '2025-01-01T00:10:00Z' }
        $script:metricResponses = @{
            'Percentage CPU' = @{ value = @(
                (ConvertTo-SyntheticMetric -Name 'Percentage CPU' -Points @($zero))
                (ConvertTo-SyntheticMetric -Name 'percentage cpu' -Points @($zero))
            ) }
            'Network In Total' = @{ value = @(ConvertTo-SyntheticMetric -Name 'Network In Total' -Points @($missing)) }
            'Network Out Total' = @{ value = @(ConvertTo-SyntheticMetric -Name 'Network Out Total' -Points @($zero, $missing)) }
            'Disk Read Bytes' = @{ value = @(ConvertTo-SyntheticMetric -Name 'Disk Read Bytes' -Points @(
                $zero
                @{ timeStamp = 'invalid-timestamp'; total = 12 }
            )) }
        }

        $result = Get-SsasHealthAzureVMEvidence @captureArgs

        $result.MetricsStatus | Should -Be 'Partial'
        $result.FailureCount | Should -Be 2
        $metrics = Read-AzureArtifact 'monitor-metrics.json'
        $unavailable = $metrics.Metrics | Where-Object MetricName -eq 'Network In Total'
        $unavailable.Status | Should -Be 'NotAvailable'
        $unavailable.Samples.Count | Should -Be 1
        $unavailable.Samples[0].Value | Should -BeNullOrEmpty
        $partial = $metrics.Metrics | Where-Object MetricName -eq 'Network Out Total'
        $partial.Status | Should -Be 'Partial'
        $partial.Samples[0].Value | Should -Be 0
        $partial.Samples[1].Value | Should -BeNullOrEmpty
        $metrics.Failures.MetricName | Should -Be @('Percentage CPU', 'Disk Read Bytes')
        foreach ($failed in $metrics.Metrics | Where-Object MetricName -In $metrics.Failures.MetricName) {
            $failed.Status | Should -Be 'Failed'
            $failed.Samples.Count | Should -Be 0
        }

        $null = New-SsasHealthEvidenceManifest -PackageRoot $captureArgs.OutputRoot -RunId $captureArgs.RunId `
            -CollectionMode Direct -Confirm:$false
        { Import-SsasHealthOfflineEvidence -PackageRoot $captureArgs.OutputRoot | Out-Null } | Should -Not -Throw
    }

    It 'does not treat <Shape> as a complete extension list' -ForEach @(
        @{
            Shape = 'an object in place of the value array'
            Response = '{"value":{"properties":{"publisher":"Synthetic.Publisher"}}}'
        }
        @{
            Shape = 'a paginated value array'
            Response = '{"value":[],"nextLink":"https://example.invalid/synthetic-next-page"}'
        }
        @{
            Shape = 'an array with an incomplete item after a valid item'
            Response = '{"value":[{"properties":{"publisher":"Synthetic.Publisher","type":"SyntheticType"}},{"name":"SyntheticIncomplete"}]}'
        }
    ) {
        $script:extensionResponse = $Response | ConvertFrom-Json

        $result = Get-SsasHealthAzureVMEvidence @captureArgs

        $result.Status | Should -Be 'Partial'
        $result.ExtensionStatus | Should -Be 'Failed'
        $result.FailureCount | Should -Be 1
        $extensions = Read-AzureArtifact 'extensions.json'
        $extensions.Extensions.Count | Should -Be 0
        $extensions.ErrorCode | Should -Be 'System.IO.InvalidDataException'
        Get-Content -LiteralPath (Join-Path $script:azureArtifactDirectory 'extensions.json') -Raw |
            Should -Not -Match 'Synthetic\.Publisher|SyntheticIncomplete|synthetic-next-page'
        Should -Invoke -CommandName Invoke-RestMethod -ModuleName SSAS.HealthCheck -Exactly -Times 10
    }

    It 'publishes only minimized failure records when ARM is unavailable for every request' {
        $script:armUnavailable = $true

        $result = Get-SsasHealthAzureVMEvidence @captureArgs

        $result.Status | Should -Be 'Failed'
        $result.FailureCount | Should -Be 11
        $network = Read-AzureArtifact 'network.json'
        $network.ErrorCode | Should -Be 'System.TimeoutException'
        $network.Interfaces.Count | Should -Be 0
        $metrics = Read-AzureArtifact 'monitor-metrics.json'
        $metrics.Failures.Count | Should -Be 7
        @($metrics.Metrics | Where-Object { $_.Status -ne 'Failed' -or $_.Samples.Count -ne 0 }).Count | Should -Be 0
        Get-ChildItem -LiteralPath $script:azureArtifactDirectory -Filter '*.json' -File | Get-Content -Raw |
            Join-String -Separator "`n" | Should -Not -Match 'SYNTHETIC_ARM_RESPONSE_MESSAGE_CANARY|synthetic-bearer-canary|/subscriptions/'
        Should -Invoke -CommandName Invoke-RestMethod -ModuleName SSAS.HealthCheck -Exactly -Times 9

        $null = New-SsasHealthEvidenceManifest -PackageRoot $captureArgs.OutputRoot -RunId $captureArgs.RunId `
            -CollectionMode Direct -Confirm:$false
        { Import-SsasHealthOfflineEvidence -PackageRoot $captureArgs.OutputRoot | Out-Null } | Should -Not -Throw
    }
}

Describe 'Azure offline evidence status validation' {
    It 'rejects a network alias claimed by both a successful interface and a failure' {
        InModuleScope SSAS.HealthCheck {
            $payload = @{
                Status = 'Partial'
                Interfaces = @(@{ InterfaceAlias = 'nic-001'; Status = 'Succeeded' })
                Failures = @(@{ InterfaceAlias = 'nic-001'; ErrorCode = 'System.TimeoutException' })
                ErrorCode = $null
            }

            { Assert-SsasHealthAzureEvidencePayload -Evidence $payload -FileName 'network.json' } |
                Should -Throw '*duplicate interface outcomes*'
        }
    }
}
