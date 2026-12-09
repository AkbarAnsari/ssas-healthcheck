BeforeAll {
    $root = Join-Path $PSScriptRoot '..\..'
    Import-Module (Join-Path $root 'src\SSAS.HealthCheck\SSAS.HealthCheck.psd1') -Force
    $script:templatePath = Join-Path $root 'queries\xevents\ssas-event-file-template.json'
    $script:schemaPath = Join-Path $root 'schemas\raw\ssas-event-file-template.schema.json'
}

Describe 'SSAS event_file candidate catalog' {
    It 'validates without providing a live script or allowing raw file ingestion' {
        Test-Json -LiteralPath $script:templatePath -SchemaFile $script:schemaPath | Should -BeTrue
    }

    It 'rejects <Modification> in the fixed candidate' -ForEach @(
        @{ Modification = 'live enablement'; Mutate = { param($data) $data.LiveEnabled = $true } }
        @{ Modification = 'an extra event'; Mutate = { param($data) $data.CandidateTraceClasses.Query['Query Subcube Verbose'] = 12 } }
        @{ Modification = 'an event ID mismatch'; Mutate = { param($data) $data.CandidateTraceClasses.JobGraph['Job Graph'] = 135 } }
        @{ Modification = 'a query text projection'; Mutate = { param($data) $data.ProjectedEvidenceFields += 'TextData' } }
        @{ Modification = 'a query action'; Mutate = { param($data) $data.ExplicitActions += 'TextData' } }
        @{ Modification = 'raw file ingestion'; Mutate = { param($data) $data.IngestionAllowed = $true } }
        @{ Modification = 'a larger file cap'; Mutate = { param($data) $data.RequiredLimits.MaximumBytesPerFile *= 2 } }
        @{ Modification = 'a larger rollover count'; Mutate = { param($data) $data.RequiredLimits.MaximumRetainedFilesIncludingActive = 4 } }
        @{ Modification = 'a custom live script'; Mutate = { param($data) $data['Xmla'] = '<synthetic-marker />' } }
    ) {
        $template = Get-Content -LiteralPath $script:templatePath -Raw | ConvertFrom-Json -AsHashtable
        & $Mutate $template
        Test-Json -Json ($template | ConvertTo-Json -Depth 8) -SchemaFile $script:schemaPath -ErrorAction SilentlyContinue |
            Should -BeFalse
    }
}

Describe 'SSAS event_file gate' {
    BeforeEach {
        Mock Invoke-SsasHealthSSASXEventFileLifecycle -ModuleName SSAS.HealthCheck { throw 'Unexpected lifecycle call.' }
    }

    It 'makes WhatIf a no-op without approval' {
        InModuleScope SSAS.HealthCheck {
            $result = Invoke-SsasHealthSSASXEventFileCapture -ServerId SYN-02 -DurationSeconds 1 -WhatIf
            $result.Status | Should -Be 'NotCollected'
            $result.PSObject.Properties.Name | Should -Not -Contain 'OutputPath'
            Should -Invoke Invoke-SsasHealthSSASXEventFileLifecycle -Times 0 -Exactly -Scope It
        }
    }

    It 'rejects no approval and blocks even an approved and confirmed attempt' {
        InModuleScope SSAS.HealthCheck {
            { Invoke-SsasHealthSSASXEventFileCapture -ServerId SYN-02 -Confirm:$false } |
                Should -Throw '*Pass -ApproveXEventCapture*'
            { Invoke-SsasHealthSSASXEventFileCapture -ServerId SYN-02 -ApproveXEventCapture -Confirm:$false } |
                Should -Throw '*implicit payload suppression*' -ExceptionType ([System.NotSupportedException])
            Should -Invoke Invoke-SsasHealthSSASXEventFileLifecycle -Times 0 -Exactly -Scope It
        }
    }

    It 'honors cancellation before the live gate' {
        InModuleScope SSAS.HealthCheck {
            $cancellation = [System.Threading.CancellationTokenSource]::new()
            try {
                $cancellation.Cancel()
                {
                    Invoke-SsasHealthSSASXEventFileCapture -ServerId SYN-02 -ApproveXEventCapture `
                        -CancellationToken $cancellation.Token -Confirm:$false
                } | Should -Throw '*cancelled before session creation*' -ExceptionType ([System.OperationCanceledException])
                Should -Invoke Invoke-SsasHealthSSASXEventFileLifecycle -Times 0 -Exactly -Scope It
            }
            finally {
                $cancellation.Dispose()
            }
        }
    }
}

Describe 'Synthetic SSAS event_file lifecycle' {
    It 'creates without overwrite, deletes only its trace, and never forwards adapter payloads' {
        InModuleScope SSAS.HealthCheck {
            $calls = [System.Collections.Generic.List[object]]::new()
            $result = Invoke-SsasHealthSSASXEventFileLifecycle -DurationSeconds 1 -CreateSession {
                param($traceId, $allowOverwrite)
                $calls.Add(@{ Action = 'Create'; Id = $traceId; AllowOverwrite = $allowOverwrite })
                'SYNTHETIC_XEL_PAYLOAD'
                Write-Warning 'SYNTHETIC_QUERY_TEXT'
            } -DeleteSession {
                param($traceId)
                $calls.Add(@{ Action = 'Delete'; Id = $traceId })
            } -ReportCapture {
                param($captureId)
                $calls.Add(@{ Action = 'Report'; Id = $captureId })
            } 3>&1

            @($result).Count | Should -Be 1
            $result.Status | Should -Be 'Succeeded'
            ($result | ConvertTo-Json) | Should -Not -Match 'SYNTHETIC_'
            $calls.Action | Should -Be @('Create', 'Delete', 'Report')
            $calls[0].AllowOverwrite | Should -BeFalse
            $calls[0].Id | Should -Match '^SsasHealth_XEF_[A-F0-9]{32}$'
            $calls[1].Id | Should -BeExactly $calls[0].Id
            $calls[2].Id | Should -BeExactly $result.CaptureId
        }
    }

    It 'cleans up an acknowledged trace after cancellation' {
        InModuleScope SSAS.HealthCheck {
            $cancellation = [System.Threading.CancellationTokenSource]::new()
            $ids = [System.Collections.Generic.List[string]]::new()
            try {
                {
                    Invoke-SsasHealthSSASXEventFileLifecycle -DurationSeconds 1 -CancellationToken $cancellation.Token `
                        -CreateSession { param($traceId) $ids.Add($traceId); $cancellation.Cancel() } `
                        -DeleteSession { param($traceId) $ids.Add($traceId) }
                } | Should -Throw '*cancelled; the owned trace was deleted*' -ExceptionType ([System.OperationCanceledException])
                $ids.Count | Should -Be 2
                $ids[1] | Should -BeExactly $ids[0]
            }
            finally {
                $cancellation.Dispose()
            }
        }
    }

    It 'does not delete a trace if create was not acknowledged' {
        InModuleScope SSAS.HealthCheck {
            $deletes = [System.Collections.Generic.List[string]]::new()
            $record = {
                Invoke-SsasHealthSSASXEventFileLifecycle -DurationSeconds 1 `
                    -CreateSession { throw 'SYNTHETIC_CREATE_EXCEPTION' } `
                    -DeleteSession { param($traceId) $deletes.Add($traceId) }
            } | Should -Throw '*creation was not acknowledged*' -PassThru
            $deletes.Count | Should -Be 0
            $record.Exception.Message | Should -Not -Match 'SYNTHETIC_'
        }
    }

    It 'surfaces sanitized cleanup failure without logging completion' {
        InModuleScope SSAS.HealthCheck {
            $cancellation = [System.Threading.CancellationTokenSource]::new()
            $reports = [System.Collections.Generic.List[string]]::new()
            try {
                $record = {
                    Invoke-SsasHealthSSASXEventFileLifecycle -DurationSeconds 1 -CancellationToken $cancellation.Token `
                        -CreateSession { $cancellation.Cancel() } `
                        -DeleteSession { throw 'SYNTHETIC_DELETE_EXCEPTION' } `
                        -ReportCapture { param($captureId) $reports.Add($captureId) }
                } | Should -Throw '*owned trace cleanup failed*' -PassThru
                $reports.Count | Should -Be 0
                $record.Exception.Message | Should -Not -Match 'SYNTHETIC_'
            }
            finally {
                $cancellation.Dispose()
            }
        }
    }

    It 'deletes before attempting reporting even if reporting throws' {
        InModuleScope SSAS.HealthCheck {
            $calls = [System.Collections.Generic.List[string]]::new()
            $record = {
                Invoke-SsasHealthSSASXEventFileLifecycle -DurationSeconds 1 `
                    -CreateSession { $calls.Add('Create') } `
                    -DeleteSession { $calls.Add('Delete') } `
                    -ReportCapture { $calls.Add('Report'); throw 'SYNTHETIC_LOG_EXCEPTION' }
            } | Should -Throw '*reporting failed after owned trace deletion*' -PassThru
            $calls | Should -Be @('Create', 'Delete', 'Report')
            $record.Exception.Message | Should -Not -Match 'SYNTHETIC_'
        }
    }
}
