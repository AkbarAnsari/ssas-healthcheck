BeforeAll {
    $script:repositoryRoot = (Resolve-Path (Join-Path $PSScriptRoot '../..')).Path
    $script:builder = Join-Path $script:repositoryRoot 'tools/New-HandoverPackage.ps1'
    $script:verifier = Join-Path $script:repositoryRoot 'tools/Test-HandoverPackage.ps1'
    $script:bundle = & $script:builder -OutputDirectory (Join-Path $TestDrive 'bundle')
}

Describe 'Offline handover package' {
    It 'includes runtime assets and product tests but excludes internal and generated files' {
        $result = & $script:verifier -PackageRoot $script:bundle.PackageRoot
        $result.Status | Should -Be 'Verified'
        $result.ReleaseStatus | Should -Be 'BlockedPendingIndependentReviewAndOwnerApproval'
        $metadata = Get-Content -LiteralPath (Join-Path $script:bundle.PackageRoot 'HANDOVER.json') -Raw |
            ConvertFrom-Json
        foreach ($required in @('docs/HOW_TO_USE.md', 'docs/PACKAGE_GUIDE.md',
                'config/privacy/privacy-policy-v1.json', 'tests/contract/ServerIsolation.Tests.ps1')) {
            $metadata.Files | Should -Contain $required
        }
        @($metadata.Files | Where-Object {
                $_ -match '^(\.git|out/|dist/|config/closure/|schemas/closure/|config/packaging/)' -or
                $_ -match '(Gate1|HandoverPackage\.Tests|PROJECT_COVERAGE_AUDIT)'
            }).Count | Should -Be 0
        (Get-FileHash -LiteralPath $script:bundle.ArchivePath -Algorithm SHA256).Hash.ToLowerInvariant() |
            Should -Be $script:bundle.Sha256
    }

    It 'rejects changed and unexpected bundle files without rewriting them' {
        $path = Join-Path $script:bundle.PackageRoot 'README.md'
        $original = [IO.File]::ReadAllBytes($path)
        try {
            Add-Content -LiteralPath $path -Value 'Synthetic corruption'
            { & $script:verifier -PackageRoot $script:bundle.PackageRoot } | Should -Throw '*integrity*'
        }
        finally {
            [IO.File]::WriteAllBytes($path, $original)
        }
        $extra = Join-Path $script:bundle.PackageRoot 'unexpected.txt'
        try {
            'Synthetic unexpected artifact' | Set-Content -LiteralPath $extra
            { & $script:verifier -PackageRoot $script:bundle.PackageRoot } | Should -Throw '*unexpected files*'
        }
        finally {
            Remove-Item -LiteralPath $extra -ErrorAction Stop
        }
    }

    It 'rejects unsafe and duplicate checksum paths' {
        $path = Join-Path $script:bundle.PackageRoot 'SHA256SUMS.txt'
        $original = [IO.File]::ReadAllBytes($path)
        try {
            Add-Content -LiteralPath $path -Value (('0' * 64) + '  ../outside.txt')
            { & $script:verifier -PackageRoot $script:bundle.PackageRoot } | Should -Throw '*Unsafe or duplicate*'
            [IO.File]::WriteAllBytes($path, $original)
            Add-Content -LiteralPath $path -Value ((Get-Content -LiteralPath $path)[0])
            { & $script:verifier -PackageRoot $script:bundle.PackageRoot } | Should -Throw '*Unsafe or duplicate*'
        }
        finally {
            [IO.File]::WriteAllBytes($path, $original)
        }
    }

    It 'honors WhatIf and refuses to overwrite an existing build' {
        $output = Join-Path $TestDrive 'whatif'
        & $script:builder -OutputDirectory $output -WhatIf
        Test-Path -LiteralPath $output | Should -BeFalse
        { & $script:builder -OutputDirectory (Join-Path $TestDrive 'bundle') } |
            Should -Throw '*already exists*'
    }
}
