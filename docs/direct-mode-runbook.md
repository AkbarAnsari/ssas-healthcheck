# Direct-mode runbook

**Reference for a future separately approved lab only. Current authorization is
offline synthetic validation, not customer execution.** Read the
[HOW-TO](HOW_TO_USE.md) and [package guide](PACKAGE_GUIDE.md) first. Live module
compatibility, least privileges, owner redistribution permission, independent
review and customer authorization must be established before removing WhatIf.

The read-only SSAS DMV, Windows host, and Windows performance counter collectors can be coordinated for one server by `Invoke-SsasHealthDirectBaseline` or sequentially across an estate by `Invoke-SsasHealthEstateBaseline`. Optional SQL Agent collection is enabled only with an explicit `-SqlAgentServer` target. Azure VM/Monitor capture is available for AzureVM inventory rows in either runner, with explicit opt-in and resource-bound read access. SSAS and SQL Server XEvents are available only with explicit approval and engine targets. Do not use direct collection against production without explicit customer approval, a verified target, and least-privilege identities. The DMV, SQL Agent, and XEvents collectors require the approved Microsoft SqlServer PowerShell module and its `Invoke-ASCmd` and/or `Invoke-Sqlcmd` command.

The runner accepts explicit SSAS and Windows targets, creates a new Direct package, invokes the DMV, Windows host, and one-second Windows performance counter collectors sequentially, optionally invokes bounded Deep Dive PerfMon capture and SQL Agent collection for a separate explicitly selected SQL Server instance, optionally reads Azure VM/Monitor evidence, seals and verifies the manifest, then runs the existing offline assessment. `-WhatIf` prevents package creation and collector calls. It does not overwrite or resume a package. Collector failures are returned in `collection-status.json` with sanitized exception types; collection continues to the other collectors. Missing or failed required evidence remains `Incomplete`/`Partial`; the runner does not label a package Healthy when required evidence is absent or invalid.

The performance collector uses a reviewed fixed allowlist of English Windows counter paths and keeps the final sample from a one-second interval. Counter availability can vary by Windows version and display language; unsupported paths are reported as failed counters. Remote sampling uses the current Windows identity; this collector does not accept or persist credentials.

### Optional bounded Deep Dive PerfMon

High-resolution sampling is opt-in. The `-ApproveDeepDivePerfMon` switch is an explicit approval gate; use `-WhatIf` first, then run only after customer approval and target verification. Duration is 2–300 seconds, the 1–60 second interval must divide the duration, and output is limited to 64 KiB–8 MiB. Only the reviewed performance counter catalog is queried. Each capture has a unique ID, UTC timestamps, per-counter/sample failure records, and a separate output path so it cannot overwrite the one-second baseline artifact. The package manifest and offline importer validate its schema, inventory association, file size, and SHA-256 after collection.

### Optional Azure VM and Monitor evidence

Azure collection is available only for `Platform AzureVM`. Before use, verify each VM resource ID in the `AzureResourceId` inventory column and obtain a scoped read-only token for `https://management.azure.com/`. The resource ID must identify that inventory row's VM, with Azure's case-insensitive resource-ID comparison. Pass `-ApproveAzureEvidence` and the token as an in-memory SecureString to either direct runner; estate collection requires a valid resource ID and token for every AzureVM row before creating the package. Use `-WhatIf` first; each AzureVM row performs one Compute VM GET and up to seven fixed Monitor metrics GETs. Each REST request has a 30-second timeout, the metric window is limited to 24 hours at a fixed five-minute interval, and combined serialized evidence is capped at 8 MiB. Cancellation is checked between calls and estate servers but cannot interrupt an in-flight request. Existing evidence is never overwritten. OnPremises rows do not receive Azure requests even when Azure collection is approved for the estate.

```powershell
# Obtain $token as an in-memory SecureString through the approved secret mechanism.
Invoke-SsasHealthDirectBaseline `
  -Server 'approved-ssas-host\TABULAR' `
  -ComputerName 'approved-windows-host' `
  -ServerId 'AZ-01' `
  -InstanceId 'AZ-01\TABULAR' `
  -Platform AzureVM `
  -AzureResourceId '/subscriptions/<subscription-guid>/resourceGroups/<resource-group>/providers/Microsoft.Compute/virtualMachines/<vm-name>' `
  -AzureAccessToken $token `
  -ApproveAzureEvidence `
  -RunId 'azure-2026-01' `
  -PackageRoot .\out\azure-2026-01 `
  -RulesPath .\config\rules\baseline.json `
  -WhatIf
```

Provide the token through an approved secret mechanism; do not put a literal token in shell history or scripts. No secret-store provider or token acquisition is included or approved by this package. The code example uses placeholders only.

This collector has synthetic mocked tests only; no live Azure subscription was contacted during development.

```powershell
Invoke-SsasHealthDirectBaseline `
  -Server 'approved-ssas-host\TABULAR' `
  -ComputerName 'approved-windows-host' `
  -ServerId 'INVENTORY-ID' `
  -InstanceId 'INVENTORY-ID\TABULAR' `
  -Platform OnPremises `
  -RunId 'assessment-2026-01' `
  -PackageRoot .\EvidencePack `
  -RulesPath .\config\rules\baseline.json `
  -ApproveDeepDivePerfMon `
  -DeepDiveDurationSeconds 30 `
  -DeepDiveSampleIntervalSeconds 1 `
  -WhatIf
```

`Get-Counter` uses the current Windows identity. A supplied cancellation token is observed between synchronous counter queries and during interval waits, but cannot interrupt an in-flight query. Cancellation or output validation failure prevents publishing the Deep Dive artifact; the surrounding direct package may remain unsealed and should be reviewed before retrying. This feature has synthetic mocked tests only; do not run it against production without explicit customer approval.

```powershell
Invoke-SsasHealthDirectBaseline `
  -Server 'approved-ssas-host\TABULAR' `
  -ComputerName 'approved-windows-host' `
  -ServerId 'INVENTORY-ID' `
  -InstanceId 'INVENTORY-ID\TABULAR' `
  -Platform OnPremises `
  -RunId 'assessment-2026-01' `
  -PackageRoot .\EvidencePack `
  -RulesPath .\config\rules\baseline.json `
  -WhatIf
```

Use `-SSASCredential` and `-WindowsCredential` as separate in-memory PSCredentials only if the approved identities require them. Remote `Get-Counter` access uses the current identity. Credentials are not serialized.

SQL Agent collection uses `-SqlAgentServer` to specify the Database Engine instance; it is not inferred from the SSAS server or Windows computer name. `-SqlAgentCredential` is optional and is passed in memory to `Invoke-Sqlcmd`. The SQL Agent collector runs three fixed, read-only `msdb` queries for job metadata, schedules, and latest outcome codes. It deliberately omits job-step command text, history messages, owner identities, and credentials. Job schedule run times are SQL Agent's local integer date/time values; they are not converted to UTC, and `sysjobschedules` next-run values may lag schedule changes by up to the SQL Agent refresh interval. The catalog is `queries/sql-agent/query-catalog.json`; query text is fixed in the collector, not loaded from evidence or user input. This collector has only been tested with synthetic mocked rows.

The collector uses a fixed rowset allowlist and first runs `DISCOVER_SCHEMA_ROWSETS`. Optional unsupported rowsets are recorded as `NotApplicable`; query/parse errors are reported as failed rowsets and do not silently become success. Response XML is parsed with DTD/external entity resolution disabled and connection-string, password, credential, token, and secret fields are redacted before files are written. Malformed or unsafe XML is not persisted. Run `-WhatIf` to inspect the intended operation without connecting or writing. No live collection has been performed as part of this repository change.

### Optional SSAS and SQL Server XEvents

The XEvents collectors require `-ApproveXEventCapture` and a successful `ShouldProcess` confirmation. `Invoke-SsasHealthDirectBaseline` also requires the explicit `-XEventSqlServerInstance` target; the SSAS endpoint is the existing `-Server` value. The estate runner uses each row's explicit `SqlAgentServer` value for SQL Server XEvents and rejects approved capture if any row lacks that target. The optional `-XEventSqlServerCredential` is an in-memory credential; the estate runner can use it or the existing `-SqlAgentCredential`.

Duration is bounded to 1–300 seconds, output to 1 MiB, and each server call to a 30-second query timeout. Both engines use unique temporary ring-buffer sessions and remove only the trace/session created by the current collector. Cancellation is checked during the wait; it cannot interrupt an in-flight XMLA or SQL request. Cleanup is attempted in `finally`; any cleanup failure is surfaced, and no evidence artifact is published.

The SSAS event allowlist is limited to `AuditServerStartsAndStops`; only the event name and UTC event timestamp are serialized. The SQL Server allowlist is `sqlos.wait_info` for waits of at least 1,000 ms; only wait type, duration, signal duration, opcode, and UTC timestamp are serialized. No actions are enabled. Raw target XML is parsed in memory, and query text, usernames, object names, server names, and credentials are not written to evidence. Output schemas and manifest hashes are checked as part of package validation. Zero events is a valid observation and does not imply a healthy server. XEvents have synthetic mocked tests only; no live SSAS or SQL Server target was contacted during development.

The reviewed rowset catalog is at `queries/dmv/rowsets.json`; privacy policy
`config/privacy/rowset-field-allowlists-v1.json` further restricts it. Only
catalogs/properties and selected model/table/measure/partition/relationship
fields are retained. Other catalogued rowsets are explicitly excluded, not
queried merely because the server advertises them. SELECT projections use only
validated policy columns; DISCOVER_PROPERTIES is filtered to reviewed names.
Catalog names remain in memory for query selection and become opaque
`catalog-####` aliases in evidence paths. XML is structurally minimized before
being persisted as raw evidence, then projected to JSON/CSV. Unminimized source
responses are not saved.

`Get-SsasHealthWindowsHostEvidence` is also available for explicitly selected local or remote Windows hosts. It queries only the documented Win32 CIM classes and property allowlist; service account names, computer domains, IP addresses, and MAC addresses are not persisted. Required empty classes and CIM failures are visible in component statuses and make the overall result partial or failed. The initial implementation does not collect the active power plan or NUMA topology, and its time evidence is limited to Windows time-zone data and the W32Time service status. No live collection has been performed as part of this repository change.

## Estate-scale direct baseline

`Invoke-SsasHealthEstateBaseline` requires the existing baseline inventory columns plus non-empty `HostName` and `SSASInstance` values. A `SqlAgentServer` column is optional; a non-empty value explicitly enables the SQL Agent collector for that server and supplies the Database Engine target for XEvents. When `-ApproveXEventCapture` is used, every row must have a non-empty `SqlAgentServer`. Rows are processed sequentially with the one-server collector sequence. Collector failures do not prevent later servers from running. The combined package is manifested and assessed once after all rows finish; incomplete required groups correctly keep the result `Partial`.

```powershell
Invoke-SsasHealthEstateBaseline `
  -InventoryPath .\estate.csv `
  -RunId assessment-2026-01 `
  -PackageRoot .\out\assessment-2026-01 `
  -RulesPath .\config\rules\baseline.json `
  -WhatIf
```

For resume, preserve the original inventory and rules files and repeat the command with `-Resume`. Resume verifies the run ID, exact inventory and rules hashes, server set, copied package inventory, package metadata, and the versioned state schema before proceeding. Successful servers are skipped only after every recorded artifact path, size, and SHA-256 verifies. Failed or partial server outputs are verified, checkpointed as resetting, and then cleared before retry; an interrupted in-progress server with unexpected output is rejected for operator inspection rather than overwritten. The exclusive lock at `logs/estate-run.lock` prevents concurrent writers and is released by the operating system when the process exits. `logs/estate-state.json` is operational state excluded from evidence manifest collection. Credentials are accepted in memory only and are not serialized.

The estate runner has synthetic mocked-collector tests only, including a 17-server run with an isolated failure, later-server tamper rejection, and repeated resume. This is not a live-target or performance test. Use `-WhatIf` first, verify each approved target and read-only identity, then obtain explicit customer approval before running without `-WhatIf`. Cancellation checkpoints the active server's artifact snapshot and stops before later servers; resume verifies and resets partial output before retry. For a sealed partial run, resume verifies the manifest against its package commitment before reopening collection and regenerating the manifest. Resume is not a transaction rollback mechanism; inspect any rejected in-progress server tree before deciding how to proceed.

Before broader direct-mode release, the operator runbook must identify supported product versions, exact read-only commands, required least privileges, timeouts, audit logs, cancellation behavior, resume/idempotency behavior, and per-collector failure semantics. No live collection has been performed as part of this repository change.
