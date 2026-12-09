BeforeAll {
    $script:root = (Resolve-Path (Join-Path $PSScriptRoot '../..')).Path
    Import-Module (Join-Path $script:root 'src/SSAS.HealthCheck/SSAS.HealthCheck.psd1') -Force
    $script:module = Get-Module SSAS.HealthCheck
    function global:Invoke-ASCmd { param($Server, $Query, $Credential, $ErrorAction) }
}

Describe 'Platform capability adapters' {
    It 'keeps Windows-only AAS collectors NotApplicable without conflating unverified adapters' {
        $aas = @(Get-SsasHealthPlatformCapability -Platform AzureAnalysisServices)
        ($aas | Where-Object Collector -eq Get-SsasHealthWindowsHostEvidence).Status | Should -BeExactly 'NotApplicable'
        ($aas | Where-Object Collector -eq Get-SsasHealthSSASConfigEvidence).Status | Should -BeExactly 'NotApplicable'
        ($aas | Where-Object Collector -eq Get-SsasHealthSSASDmvEvidence).Status | Should -BeExactly 'NotVerified'
        ($aas | Where-Object Collector -eq Get-SsasHealthAASAzureEvidence).Status | Should -BeExactly 'NotVerified'
    }

    It 'does not downgrade PermissionDenied or missing dependencies to NotApplicable' {
        $denied = Get-SsasHealthPlatformCapability -Platform OnPremises `
            -Collector Get-SsasHealthSSASDmvEvidence -DeniedPermissions XmlaRead
        $denied.Status | Should -BeExactly 'PermissionDenied'
        $unavailable = Get-SsasHealthPlatformCapability -Platform AzureVM `
            -Collector Get-SsasHealthSSASDmvEvidence -UnavailableDependencies Invoke-ASCmd
        $unavailable.Status | Should -BeExactly 'Unavailable'
        $unsupported = Get-SsasHealthPlatformCapability -Platform AzureAnalysisServices `
            -Collector Get-SsasHealthAzureVMEvidence
        $unsupported.Status | Should -BeExactly 'Unsupported'
    }

    It 'returns Supported for verified on-premises and Azure VM profiles' {
        @(Get-SsasHealthPlatformCapability -Platform OnPremises -Collector Get-SsasHealthSSASDmvEvidence).Status |
            Should -BeExactly 'Supported'
        @(Get-SsasHealthPlatformCapability -Platform AzureVM -Collector Get-SsasHealthWindowsPerfCounterEvidence).Status |
            Should -BeExactly 'Supported'
    }

    It 'does not execute Windows-specific collectors for AAS' {
        $output = Join-Path $TestDrive 'aas-evidence'
        $result = & $script:module {
            param($path)
            Invoke-SsasHealthDirectCollectorSet -Server 'asazure://westus.asazure.windows.net/synthetic' `
                -ComputerName 'not-a-windows-host' -ServerId SYN-AAS-01 -InstanceId 'instance-0001' `
                -Platform AzureAnalysisServices -RunId aas-phase3 -OutputRoot $path
        } $output
        $result.Status | Should -BeExactly 'Partial'
        ($result.Collectors | Where-Object Collector -eq WindowsHost).Status | Should -BeExactly 'NotApplicable'
        ($result.Collectors | Where-Object Collector -eq SSASDmv).Status | Should -BeExactly 'NotVerified'
        ($result.Collectors | Where-Object Collector -eq AzureEvidence).Status | Should -BeExactly 'NotVerified'
        $statusPath = Join-Path $output 'runs/aas-phase3/SYN-AAS-01/collection-status.json'
        Test-Json -LiteralPath $statusPath -SchemaFile (Join-Path $script:root 'schemas/raw/direct-run-status.schema.json') | Should -BeTrue
    }
}

Describe 'Platform preflight and authentication shape' {
    It 'classifies successful and denied read-only connectivity probes' {
        Mock Invoke-ASCmd -ModuleName SSAS.HealthCheck { @() }
        $success = Test-SsasHealthPlatformPreflight -Platform OnPremises `
            -Endpoint 'synthetic-host\TABULAR' -EvidenceDestination $TestDrive `
            -AvailableDependencies Invoke-ASCmd -ProbeConnectivity -Confirm:$false
        ($success.Checks | Where-Object Check -eq Connectivity).Status | Should -BeExactly 'Supported'

        Mock Invoke-ASCmd -ModuleName SSAS.HealthCheck { throw 'Access denied' }
        $denied = Test-SsasHealthPlatformPreflight -Platform OnPremises `
            -Endpoint 'synthetic-host\TABULAR' -EvidenceDestination $TestDrive `
            -AvailableDependencies Invoke-ASCmd -ProbeConnectivity -Confirm:$false
        ($denied.Checks | Where-Object Check -eq Connectivity).Status | Should -BeExactly 'PermissionDenied'
        ($denied.Checks | Where-Object Check -eq Connectivity).ReasonCode |
            Should -BeExactly 'ConnectivityProbeFailed'
    }

    It 'distinguishes AAS NotVerified from invalid or permission denied preflight' {
        $destination = Join-Path $TestDrive 'destination'
        $token = ConvertTo-SecureString 'synthetic-token' -AsPlainText -Force
        $aas = Test-SsasHealthPlatformPreflight -Platform AzureAnalysisServices `
            -Endpoint 'asazure://westus.asazure.windows.net/synthetic' -EvidenceDestination $destination `
            -AuthenticationKind AzureToken -AccessToken $token -AvailableDependencies Invoke-ASCmd `
            -AzureResourceId '/subscriptions/000/providers/Microsoft.AnalysisServices/servers/synthetic' `
            -Confirm:$false
        $aas.Status | Should -BeExactly 'NotVerified'
        ($aas.Checks | Where-Object Check -eq AasCompatibility).Status | Should -BeExactly 'NotVerified'
        ($aas.Checks | Where-Object Check -eq Authentication).Status | Should -BeExactly 'Supported'

        $denied = Test-SsasHealthPlatformPreflight -Platform OnPremises `
            -Endpoint 'synthetic-host\TABULAR' -EvidenceDestination $destination `
            -AvailableDependencies Invoke-ASCmd -DeniedPermissions XmlaRead -Confirm:$false
        $denied.Status | Should -BeExactly 'PermissionDenied'
    }

    It 'rejects tokenless AAS auth without serializing credentials' {
        { Test-SsasHealthPlatformPreflight -Platform AzureAnalysisServices `
            -Endpoint 'asazure://westus.asazure.windows.net/synthetic' -EvidenceDestination (Join-Path $TestDrive 'destination') `
            -AuthenticationKind AzureToken -Confirm:$false } | Should -Not -Throw
        $result = Test-SsasHealthPlatformPreflight -Platform AzureAnalysisServices `
            -Endpoint 'asazure://westus.asazure.windows.net/synthetic' -EvidenceDestination (Join-Path $TestDrive 'destination') `
            -AuthenticationKind AzureToken -Confirm:$false
        $result.PSObject.Properties.Name | Should -Not -Contain 'AccessToken'
        $result.PSObject.Properties.Name | Should -Not -Contain 'Credential'
    }
}

AfterAll {
    Remove-Item Function:\Invoke-ASCmd -Force -ErrorAction SilentlyContinue
}
