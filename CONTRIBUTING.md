# Contributing

- Keep changes small and evidence-linked.
- Preserve the read-only boundary; no production mutation, job execution, processing, restart, or remediation behavior.
- Add focused Pester coverage for new behavior and safety boundaries.
- Use synthetic-only evidence and update schemas, docs, dependency records, and changelog for related changes.
- Do not add a license, copied sample code, or unpinned dependency without maintainer approval.
- Run `Invoke-ScriptAnalyzer -Path .\src -Recurse -Severity Error,Warning`, `Invoke-Pester .\tests -CI`, `.\tools\Test-Contracts.ps1`, `.\tools\Test-Dependencies.ps1`, and `.\tools\Test-SensitiveData.ps1` before submitting a pull request.
- Use non-secret run IDs. JSONL lifecycle records do not include free-text messages or credential values.
