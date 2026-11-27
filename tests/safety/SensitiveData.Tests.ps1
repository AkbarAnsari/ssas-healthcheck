BeforeAll {
    $script:scanner = Join-Path $PSScriptRoot '../../tools/Test-SensitiveData.ps1'
}

Describe 'Sensitive-data scanner' {
    It 'detects selected credential formats without exposing matched values' {
        $path = Join-Path $TestDrive 'scanner-fixture.txt'
        $examples = @(
            ('gh' + 'p_' + ('a' * 36)),
            ('AK' + 'IA' + ('A' * 16)),
            ('-----BEGIN ' + 'PRIVATE KEY-----'),
            ('Account' + 'Key=' + ('A' * 44))
        )
        foreach ($secret in $examples) {
            Set-Content -LiteralPath $path -Value $secret
            try {
                & $script:scanner -FilePath $path
                throw 'The scanner did not reject the synthetic credential.'
            }
            catch {
                $_.Exception.Message | Should -Match 'Potential credential pattern detected'
                $_.Exception.Message | Should -Not -Match ([regex]::Escape($secret))
            }
        }
    }

    It 'accepts ordinary synthetic text and fails for missing files' {
        $path = Join-Path $TestDrive 'scanner-clean.txt'
        Set-Content -LiteralPath $path -Value 'Synthetic evidence only.'
        { & $script:scanner -FilePath $path } | Should -Not -Throw
        { & $script:scanner -FilePath (Join-Path $TestDrive 'missing.txt') } | Should -Throw
    }
}
