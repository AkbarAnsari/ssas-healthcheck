# ADR-0001: Module-first PowerShell interface

- Status: Accepted
- Decision: Implement public capabilities as advanced functions exported by `SSAS.HealthCheck`; provide script entry points only when a stable CLI wrapper is needed. Use the singular-noun PowerShell command `Invoke-SsasHealthRuleEvaluation` for the reviewed rule catalog operation.
- Collector deviation: Expose the DMV collector as `Get-SsasHealthSSASDmvEvidence`, which preserves the stable evidence noun in its command name while using standard PowerShell approved verb/noun structure.
- Context: This allows direct Pester tests and structured PowerShell objects without duplicating implementation in scripts.
- Consequence: Public functions require comment-based help and stable parameters; module versioning governs compatibility. The implementation uses a PowerShell-conventional function name rather than the plural `Invoke-SSASHealthRules` wording in the source specification.
