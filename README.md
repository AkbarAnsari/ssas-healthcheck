# SSAS Health Check

PowerShell-led toolkit for evidence collection and conservative, evidence-coverage assessment. Baseline collectors are read-only; separately opted-in XEvents create and remove temporary engine instrumentation. Neither baseline nor optional captures perform remediation, processing, service restarts, cache clearing, model edits, or SQL Agent changes.

**Offline review candidate only. Customer handover and live execution remain blocked pending independent review, repository-owner licensing approval, and customer authorization.** No production, 17-server, Deep Dive, or operational acceptance is implied by this repository or passing synthetic tests.

Start with [HOW TO USE](docs/HOW_TO_USE.md) and [PACKAGE GUIDE](docs/PACKAGE_GUIDE.md). They distinguish the repository from the allowlisted customer/CSA bundle and explain checksum verification, approved scope, tests, and current limitations.

## Requirements

- PowerShell 7.2 or later.
- Pester 5.7.1 and PSScriptAnalyzer 1.24.0 to run the test and lint suites; exact pins are in `dependencies.lock.json`.
- SSAS DMV and SQL Agent collection require an approved Microsoft SqlServer PowerShell module with `Invoke-ASCmd` and/or `Invoke-Sqlcmd` available. No live-compatible version is pinned/certified here: customer/CSA approval and representative lab validation are prerequisites. Tests and CI do not contact a server.
- Azure VM/Monitor evidence is available through explicit, resource-bound read-only opt-in in both one-server and estate runners. SSAS and SQL Server XEvents are available only through explicit bounded opt-in; monitoring-pack generation remains pending format clarification. Deep Dive PerfMon is also available only through explicit bounded opt-in.

## Quick start: synthetic offline pilot

```powershell
pwsh -NoProfile -File .\tools\New-SyntheticEvidence.ps1 -OutputRoot .\out\EvidencePack
Import-Module .\src\SSAS.HealthCheck\SSAS.HealthCheck.psd1 -Force
Invoke-SsasHealthBaseline -PackageRoot .\out\EvidencePack -RulesPath .\config\rules\baseline.json
```

The package is validated, hashed, normalized, scored against data-only reviewed rules, and rendered into CSV/JSON/HTML reports under `out\EvidencePack\reports`. Synthetic identifiers and measurements are illustrative only. Generate the example locally; generated evidence is not checked in.

The module and its public commands now use the generic `SSAS.HealthCheck` and `SsasHealth` names. This is a breaking rename: update existing scripts and module paths. Evidence packages containing collector names from the earlier customer-specific release do not match the current collector schemas; preserve the original evidence and collect a new package with this version.

## Customer offline export/import

Stage approved read-only outputs under `runs/<RunId>/<ServerId>/...` and prepare `inventory.csv`. Seal and verify the package from a trusted toolkit copy:

```powershell
Import-Module .\src\SSAS.HealthCheck\SSAS.HealthCheck.psd1 -Force
New-SsasHealthOfflineEvidencePackage -PackageRoot .\EvidencePack -RunId assessment-2026-01 -InventoryPath .\inventory.csv -WhatIf
New-SsasHealthOfflineEvidencePackage -PackageRoot .\EvidencePack -RunId assessment-2026-01 -InventoryPath .\inventory.csv
Import-SsasHealthOfflineEvidence -PackageRoot .\EvidencePack
Test-SsasHealthEvidenceCompleteness -PackageRoot .\EvidencePack
Test-SsasHealthEvidenceFreshness -PackageRoot .\EvidencePack -MaximumAgeHours 24 -MaximumClockSkewMinutes 5
```

The exporter wrapper validates identifiers and the privacy allowlist, refuses to overwrite package files, writes `OfflineExport` metadata, creates a SHA-256 manifest, then verifies it. Its separate source CSV must contain only `ServerId`, `InstanceId`, and `Platform`; the package copy uses opaque instance aliases. An existing package-root inventory must already be sanitized and is not rewritten. Artifact identities must match the package aliases. This is not a collector for arbitrary exports. `Import-SsasHealthOfflineEvidenceArchive` accepts ZIP only, validates entries and expansion limits, stages them in quarantine, and verifies the extracted package; it does not execute imported scripts or XMLA. Directory import validates evidence in place and never modifies raw files. Do not include credentials or unapproved sensitive content.

Freshness thresholds are caller-supplied policy, not toolkit defaults. The separate report uses only recognized, explicit collector timestamps; missing or legacy timestamps are `Unknown`, and freshness does not alter completeness, triage labels, or health scores.

## Approved SSAS DMV collection

After customer approval and installing an approved Microsoft SqlServer module, the collector discovers rowset support before querying its fixed DMV allowlist. It runs `TMSCHEMA_*` rowsets in each discovered catalog's database context, redacts sensitive fields before persisting responses, and writes raw XML plus normalized JSON/CSV into the run package. This command has **not** been run against a live server here.

```powershell
Get-SsasHealthSSASDmvEvidence `
  -Server 'approved-ssas-host\TABULAR' `
  -ServerId 'INVENTORY-ID' `
  -InstanceId 'INVENTORY-ID\TABULAR' `
  -RunId 'assessment-2026-01' `
  -OutputRoot .\EvidencePack `
  -WhatIf
```

Remove `-WhatIf` only after review/approval and confirming the endpoint and read-only identity. `-Credential` accepts only an in-memory `PSCredential`; it is never serialized.

## Approved Windows host collection

The Windows host collector reads a fixed allowlist of CIM classes. It omits service account names, domains, IP/MAC addresses, and credentials from saved output. Local example:

```powershell
Get-SsasHealthWindowsHostEvidence `
  -ComputerName . `
  -ServerId 'INVENTORY-ID' `
  -InstanceId 'INVENTORY-ID\TABULAR' `
  -RunId 'assessment-2026-01' `
  -OutputRoot .\EvidencePack `
  -WhatIf
```

Use an explicit approved remote computer name for remote CIM; pass `-Credential` only as an in-memory PSCredential when required. This collector has not been run against customer infrastructure.

## One-server direct baseline

The direct runner coordinates the SSAS DMV, Windows host, and one-second Windows performance counter collectors sequentially, then seals and processes the evidence package. High-resolution PerfMon time-series capture is available only when explicitly enabled with `-ApproveDeepDivePerfMon`; it is limited to five minutes and fixed allowlisted counter paths. The runner can also collect SQL Agent metadata when `-SqlAgentServer` is explicitly supplied; it does not infer a SQL Database Engine endpoint from the SSAS or Windows target. Temporary metadata-only XEvents capture requires `-ApproveXEventCapture`, an explicit `-XEventSqlServerInstance`, and a capture duration no longer than five minutes. Azure VM and Monitor capture is available only for an AzureVM inventory row when both `-ApproveAzureEvidence` and a matching resource ID plus in-memory SecureString token are provided. The runner does not resume or overwrite an existing run.

The performance collector uses fixed English counter paths for processor, memory, system queue, and physical disks. Windows editions or locales that do not expose one of the paths will report that counter as failed; the others continue. Remote `Get-Counter` uses the current Windows identity.

```powershell
Invoke-SsasHealthDirectBaseline `
  -Server 'approved-ssas-host\TABULAR' `
  -ComputerName 'approved-windows-host' `
  -ServerId 'INVENTORY-ID' `
  -InstanceId 'INVENTORY-ID\TABULAR' `
  -Platform OnPremises `
  -RunId 'assessment-2026-01' `
  -PackageRoot .\out\assessment-2026-01 `
  -RulesPath .\config\rules\baseline.json `
  -WhatIf
```

Use distinct `-SSASCredential` and `-WindowsCredential` only when approved and needed. `-WhatIf` avoids package creation and collector calls. No live infrastructure has been contacted during development.

To opt into bounded high-resolution sampling, add `-ApproveDeepDivePerfMon` and choose a duration from 2 to 300 seconds plus an interval from 1 to 60 seconds that divides the duration. This capture uses the current Windows identity, records a unique capture ID and UTC sample times, isolates counter failures, and enforces a 64 KiB–8 MiB output limit. Cancellation is cooperative between synchronous counter queries and interval waits; an in-flight `Get-Counter` call cannot be interrupted. Cancelled or oversized captures are not published. Baseline processing adds descriptive JSON/CSV/HTML summaries from verified captures; they omit raw instance names, use no thresholds, and make no causal or health claims. See the runbook for XEvents approvals, event allowlists, and lifecycle controls; monitoring-pack generation remains pending.

## Estate baseline and resume

`Invoke-SsasHealthEstateBaseline` runs the same collectors sequentially for each row in an estate inventory, then creates one manifest and assessment for the combined package. In addition to the baseline inventory columns, the CSV must include `HostName` and `SSASInstance`; optional `SqlAgentServer` explicitly selects a SQL Server Database Engine target for SQL Agent collection and, with XEvents approval, for SQL Server XEvents. AzureVM rows can also collect Azure VM/Monitor evidence when the inventory includes an `AzureResourceId` column and the caller supplies `-ApproveAzureEvidence` plus an in-memory SecureString token. Azure read requests run only for AzureVM rows, and the token is not written to the inventory, checkpoint, status, or evidence. Credentials are supplied as in-memory parameters and are never written to the inventory or checkpoint.

```powershell
Invoke-SsasHealthEstateBaseline `
  -InventoryPath .\estate.csv `
  -RunId assessment-2026-01 `
  -PackageRoot .\out\assessment-2026-01 `
  -RulesPath .\config\rules\baseline.json `
  -WhatIf
```

The package must be new or empty for a new run. Resume by rerunning the same command with `-Resume`; the checkpoint binds the run to the RunId, inventory and rules hashes, and server set. Previously successful servers are skipped only when every recorded artifact still matches its path, size, and SHA-256. Failed or partial server output is retried only after its recorded snapshot verifies; the existing manifest commitment is verified, reopened for collection, and regenerated after retry. Unexpected files in an interrupted in-progress server tree cause a safe rejection for operator review. `logs/estate-state.json` stores operational state and is not included in the evidence manifest. An exclusive lock prevents concurrent runs, and the operating system releases it if the process exits.

```powershell
Invoke-SsasHealthEstateBaseline `
  -InventoryPath .\estate.csv `
  -RunId assessment-2026-01 `
  -PackageRoot .\out\assessment-2026-01 `
  -RulesPath .\config\rules\baseline.json `
  -Resume `
  -WhatIf
```

Use distinct `-SSASCredential`, `-WindowsCredential`, and (when at least one row has `SqlAgentServer`) `-SqlAgentCredential` only when approved and needed. Estate XEvents require `-ApproveXEventCapture` and a `SqlAgentServer` value for every row; `-XEventDurationSeconds` is capped at 300, and `-XEventSqlServerCredential` can supply a separate in-memory credential. `-WhatIf` inspects the operation without creating a package or contacting collectors. Estate execution has only been tested with synthetic mocked collectors; do not remove `-WhatIf` without explicit approval and target review.

For approved AzureVM rows, add `-ApproveAzureEvidence -AzureAccessToken $token`; the token must be a scoped SecureString for `https://management.azure.com/`. Optionally set `-AzureMetricsStartUtc` and `-AzureMetricsEndUtc` (maximum 24 hours, five-minute samples). Use `-WhatIf` first, then remove it only after verifying the inventory resource IDs and obtaining customer approval. Cancellation is observed between servers and Azure requests; an in-flight REST request is bounded by its timeout.

### Optional SQL Agent collection

When the SQL Server Database Engine hosting SQL Agent is explicitly known and approved, the direct runner can query the fixed `msdb` read-only query set:

```powershell
Get-SsasHealthSqlAgentEvidence `
  -SqlServerInstance 'approved-sql-host\ENGINE' `
  -ServerId 'INVENTORY-ID' `
  -InstanceId 'INVENTORY-ID\TABULAR' `
  -RunId 'assessment-2026-01' `
  -OutputRoot .\EvidencePack `
  -WhatIf
```

In the direct runner, use `-SqlAgentServer` instead. The collector records opaque job aliases/enabled state, schedules, and latest outcome codes; it intentionally omits job/category/schedule names, step commands, history messages, job-owner identities, and credentials. Query errors are isolated and reported by query ID and sanitized exception type. `-SqlAgentCredential` is an optional in-memory credential and is never serialized. No live SQL Server has been contacted during development.

### Optional SSAS and SQL Server XEvents

XEvents are disabled unless `-ApproveXEventCapture` is explicitly supplied and the runner's `ShouldProcess` confirmation succeeds. The one-server command requires an explicit `-XEventSqlServerInstance`; it never infers a Database Engine target from the SSAS or Windows host. The estate command uses the explicit `SqlAgentServer` inventory value for each row and requires it to be present for every server when XEvents are approved. Capture duration is 1–300 seconds, output is capped at 1 MiB, and each collector creates a unique temporary ring-buffer session/trace that it alone stops and removes in `finally`. Cancellation is checked during the wait; an in-flight XMLA or SQL call has a 30-second query timeout and cannot be interrupted by the token. Cleanup failures are surfaced and prevent evidence publication.

The SSAS collector subscribes only to `AuditServerStartsAndStops` and stores event name and UTC timestamp. The SQL Server collector subscribes only to `sqlos.wait_info` events with duration of at least 1,000 ms and stores wait type, duration, signal duration, opcode, and UTC timestamp. No actions are added. Target responses are parsed in memory; raw target data, query text, usernames, object names, server names, and credentials are not written to the evidence package. SQL Server ring-buffer dropped/truncated indicators and parser/output truncation are recorded where exposed. Evidence is schema-validated and associated with the inventory and manifest. These captures are descriptive event samples, not health verdicts. No live targets are contacted during development.

## Reports and triage

```powershell
Invoke-SsasHealthBaseline -PackageRoot .\EvidencePack -RulesPath .\config\rules\baseline.json
```

Reports are derived from verified package evidence and `normalized/1.0.0`, and include an assessment summary, triage register, evidence index, finding and recommendation registers, and HTML review pack. Findings are generated only for failed declarative rules and retain their EvidenceIds. Recommendations are static, non-executable review guidance with human-review-required status; no remediation is run. Multi-server packages also receive a descriptive estate comparison in JSON, CSV, and HTML under `reports/estate-comparison.*`; it compares available host capacity and model-inventory counts, preserves missing values as unavailable, and does not infer health or make recommendations. Missing baseline evidence forces `Incomplete`; a report is not a certification or remediation instruction. A CSA must review candidate statuses and conclusions.
Packages with Deep Dive PerfMon evidence also receive `reports/deep-dive-perfmon-analysis.json`, `reports/deep-dive-perfmon-counters.csv`, and `reports/deep-dive-perfmon-analysis.html`. These provide min/median/mean/max, sample counts, missing rounds, errors, and same-server/same-run finding references. They are descriptive only, redact raw counter instance names, and do not apply thresholds or assert causation.
The JSON report also associates verified same-server XEvents captures and counts observed event timestamps within each inclusive PerfMon capture window, including capture loss indicators. Clocks may differ; missing or partial captures do not prove absence, and sequential collection may not overlap.

## Current limitations

- Direct SSAS DMV, Windows host, Windows performance counter, optional SQL Agent, explicitly approved Azure VM/Monitor, and explicitly approved metadata-only SSAS/SQL Server XEvents collectors are implemented, alongside one-server and estate-scale direct runners with checkpointed resume and an OfflineExport package sealer; Tabular model inventory is derived from the reviewed DMV rowsets.
- Completeness uses the reviewed capabilities in `config/evidence-requirements.json`: `ssas/dmv`, `ssas/model`, and `host`; Azure VM entries also require `azure`. The model capability uses approved TMSCHEMA rowsets under `ssas/dmv`, not fabricated `ssas/model` raw files. Required evidence must have successful, validated collector outcomes; missing required privacy/outcome metadata causes rejection rather than success. See [the evidence contract](docs/adr/0005-evidence-contract-and-status.md).
- Archive import supports ZIP only, with limits of 10,000 entries, 256 MiB per file, 1 GiB compressed and expanded total, and a 1,000:1 maximum entry compression ratio. Extracted packages and rejected content remain under quarantine for review.
- Canonical parsing currently handles JSON, CSV, and XML. Tabular model inventory projects only selected model metadata; other artifact formats are indexed without parsing.
- Monitoring-pack generation is pending the exact requested output format. XEvents and Deep Dive PerfMon analysis are descriptive only and do not infer thresholds or health conclusions.
- A synthetic 17-server estate test exercises sequential collection, an isolated failure, tamper rejection, and resume with mocked collectors. It is not a live-target, performance, or capacity validation.
- No Microsoft sample code has been copied or adapted. Module dependencies are intentionally empty.

See [docs/architecture.md](docs/architecture.md), [docs/safety.md](docs/safety.md), and [docs/data-model.md](docs/data-model.md) for the package flow, controls, and versioned contracts.

## Development

```powershell
Invoke-ScriptAnalyzer -Path .\src -Recurse -Severity Error,Warning
Invoke-Pester .\tests -CI
```

## License and data handling

No open-source license is selected. Source material and sample evidence are synthetic; do not commit customer evidence. See [NOTICE.md](NOTICE.md) and [SECURITY.md](SECURITY.md).
