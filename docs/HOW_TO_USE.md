# User guide

## 1. Confirm scope and prerequisites

Use a reviewed source checkout pinned to the approved commit. Customer sharing
requires owner licensing approval and independent review of the repository.
Live collection also requires explicit customer authorization, approved targets
and permissions, and representative lab validation. Neither `-Confirm`,
approval switches, checksums, nor passing tests substitutes for these approvals.

The shipped catalog has four evidence-quality checks and two
configuration/model field-existence checks. These are not an SSAS tuning or
comprehensive product-health assessment.
The toolkit does not perform remediation, processing, service restarts, cache
clearing, model edits, SQL Agent changes, or representative-query execution.
Optional XEvents are temporary instrumentation and are not read-only.

Requirements:

- PowerShell 7.4 or later; use PowerShell 7.6 LTS for new deployments.
  Windows PowerShell 5.1 is unsupported for the toolkit; the declared
  minimum is not a certified platform-compatibility matrix.
- Windows for live Windows/SSAS collection.
- No additional modules for offline assessment.
- For live SSAS commands, use the verified optional `SqlServer` pin in the
  [dependency guide](dependency-verification.md). Verify lab compatibility
  before live use; SQL Database Engine commands require separate approval.
- Pester and PSScriptAnalyzer are development tools, not customer prerequisites.

See [dependency verification](dependency-verification.md),
[permissions](permissions.md), [safety](safety.md), and [notices](../NOTICE.md).

## 2. Verify and load the toolkit

Follow the [repository guide](REPOSITORY_GUIDE.md) to obtain the approved source
and verify its commit identity. From the source root,
start `pwsh -NoLogo -NoProfile`, then run:

```powershell
Import-Module .\src\SSAS.HealthCheck\SSAS.HealthCheck.psd1 -Force -ErrorAction Stop
Get-Command -Module SSAS.HealthCheck
.\tools\Test-Dependencies.ps1 -RuntimeOnly
```

Keep all evidence, reports, private inventories and job state outside the
source checkout. Use absolute paths when working outside the source root. Do not execute
verification scripts or other content supplied inside an evidence package.

## 3. Run a synthetic offline assessment

Use a new local output location with restricted permissions, separate from
customer evidence. These commands do not connect to live infrastructure:

```powershell
.\tools\New-SyntheticEvidence.ps1 -OutputRoot C:\SSAS-Work\SyntheticReview -SingleServer
$assessment = Invoke-SsasHealthBaseline -PackageRoot C:\SSAS-Work\SyntheticReview `
    -RulesPath .\config\rules\baseline.json
$assessment | Select-Object Status,Completeness
```

The complete generated example should return `Status = Succeeded` and
`Completeness = Complete`. Open `C:\SSAS-Work\SyntheticReview\reports\assessment-review.html`
and review the JSON/CSV outputs described in the [report guide](report-guide.md).
Synthetic results do not validate live connectivity, permissions, or health.

### Preview one or multiple servers locally

No SSAS installation, VM, or credentials are needed to develop the offline
assessment or run synthetic Pester tests. To also check how the estate runner
reads a target list, use the [local example inventory](../config/inventory.local.example.csv)
with `-WhatIf`. One data row selects one SSAS target; multiple rows select
multiple targets. For a one-server preview, keep the header and one data row
in a separate copy and pass that copy as `-InventoryPath`.

```powershell
Invoke-SsasHealthEstateBaseline -InventoryPath .\config\inventory.local.example.csv `
    -RunId local-preview -PackageRoot C:\SSAS-Work\LocalPreview `
    -RulesPath .\config\rules\baseline.json -WhatIf
```

The example targets are deliberately non-runnable. `HostName` identifies the
Windows host and `SSASInstance` identifies the SSAS endpoint. The command's
`-PackageRoot` selects where evidence and reports go; optional
`-OperationalOutputRoot` selects a separate, access-controlled location for
execution diagnostics. Neither directory is written during the preview.
Keep real targets in a private inventory, and keep usernames, passwords,
and tokens out of it. Use your approved Windows identity or pass a credential
at runtime, such as `-SSASCredential (Get-Credential)` when needed. Each
credential parameter is shared across the applicable targets in one estate
invocation; use separate invocations for targets requiring different identities.

For engine-specific validation, a supported Windows machine or a local Windows
VM can host a non-production [SQL Server Developer edition with Analysis Services](https://learn.microsoft.com/en-us/analysis-services/analysis-services-features-by-edition).
Start with one Tabular instance and a synthetic model. A second named instance
can test multiple SSAS endpoints but does not replace testing on distinct
Windows hosts or Azure. Synthetic tests and dry runs do not verify engine
permissions, real XEvents fields, file rollover, or trace cleanup.

### Customer installation check

The verified source identity, successful module import, runtime-only dependency check
and single-server synthetic assessment above form the installation smoke test.
They need no live target, credentials or developer tools. Check the returned
assessment object and generated files; do not treat lack of a PowerShell error
as proof of technical health. Product tests remain in the source repository;
running them is not required for customer offline assessment. The
[repository guide](REPOSITORY_GUIDE.md#developer-and-ci-validation) describes
the focused development check separately from full release validation.

## 4. Prepare inventories

Keep the target-bearing **operator inventory** outside evidence/output folders
and source control. The [inventory template](../config/inventory.template.csv)
contains the headers for estate collection:

```csv
ServerId,InstanceId,Platform,HostName,SSASInstance,AzureResourceId,Environment,Owner,Criticality,SlaProcessingWindow,TimeZone,SsasMode,ProcessingWindowStart,ProcessingWindowEnd,SqlAgentServer,SqlAgentTimeZoneId
SYN-LAB-A,instance-0001,OnPremises,synthetic-a.example.invalid,synthetic-a.example.invalid\TABULAR,,Synthetic,Synthetic Owner,Tier-1,24x7,UTC,Tabular,01:00,05:00,synthetic-engine,UTC
SYN-LAB-B,instance-0002,AzureVM,synthetic-b.example.invalid,synthetic-b.example.invalid\TABULAR,/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/synthetic/providers/Microsoft.Compute/virtualMachines/synthetic-b,Synthetic,Synthetic Owner,Tier-2,Business hours,UTC,Tabular,06:00,18:00,,
```

These are synthetic, non-runnable targets. Populate approved connection targets
privately. `SqlAgentServer` explicitly selects the SQL Server Database Engine;
`AzureResourceId` is required for approved Azure capture.
`SqlAgentTimeZoneId` is specific to the `SqlAgentServer` endpoint and is not
inferred from the SSAS host's `TimeZone`; use a Windows or IANA time-zone ID.
When absent, SQL Agent local history is retained but its canonical UTC timestamps
remain null. When supplied, it is retained in the SQL Agent evidence
`HistoryWindow.TimeZoneId` and normalized processing-history source metadata so
offline conversion is reproducible.
SQL Agent history defaults to 30 calendar days and 5,000 rows per targeted
server. Use `-SqlAgentHistoryStartDate` and `-SqlAgentHistoryEndDate` together
for an inclusive SQL Server-local date range, and `-SqlAgentHistoryMaximumRows`
to change the per-server cap (1 to 10,000). A reached cap is reported as truncated
and `Partial`, not silently treated as a complete history.
Optional operator-only context columns are `Environment`, `Owner`,
`Criticality`, `SlaProcessingWindow`, `TimeZone`, `SqlAgentTimeZoneId`, `SsasMode`,
`ProcessingWindowStart`, and `ProcessingWindowEnd`. Inventory context values are
not copied to the evidence inventory, reports, or manifests; `SqlAgentTimeZoneId`
is the exception only in the SQL Agent raw evidence and its normalized source
metadata described above. The estate runner records a SHA-256 context fingerprint
in package metadata and its operational checkpoint so a resumed run can detect
context drift. Processing-window
endpoints must be supplied together in 24-hour `HH:mm` form. The original
inventory can be supplied as `AssessmentContextPath` to verify its fingerprint.
Only the Tier-1 criticality modifier affects triage; other SLA/window context
is not evaluated. Leave unknown values blank rather than infer them. Keep source
inventory access-controlled because it contains owner and target identities.

The sanitized **evidence inventory** contains exactly
`ServerId,InstanceId,Platform`. Runners write opaque `instance-####` aliases and
omit connection targets. Preserve this inventory once the package is sealed.

Use unique opaque IDs, not customer names or hostnames, for `ServerId` and
`RunId`. These IDs accept 1-64 letters, digits, dots, underscores, or hyphens,
starting with a letter or digit. Start the pilot with `OnPremises` or `AzureVM`.
`AzureAnalysisServices` is recognized for capability
gating, but its live collectors remain `NotVerified`.
Never put credentials or tokens in either inventory.

Neither runner accepts an assessment-profile path. Required capabilities are enforced by
`config\evidence-requirements.json`. Do not weaken that policy to force Healthy.

## 5. Assess existing offline evidence

Offline processing accepts compatible, privacy-minimized collector outputs,
not arbitrary SSMS exports. For a sealed directory:

```powershell
$evidence = (Resolve-Path C:\SSAS-Work\EvidencePack).Path
Import-SsasHealthOfflineEvidence -PackageRoot $evidence
Test-SsasHealthEvidenceCompleteness -PackageRoot $evidence
Invoke-SsasHealthBaseline -PackageRoot $evidence `
    -RulesPath .\config\rules\baseline.json
```

For ZIP evidence, use bounded quarantine import:

```powershell
Import-SsasHealthOfflineEvidenceArchive -ArchivePath .\EvidencePack.zip `
    -QuarantineRoot C:\SSAS-Quarantine -WhatIf
$import = Import-SsasHealthOfflineEvidenceArchive -ArchivePath .\EvidencePack.zip `
    -QuarantineRoot C:\SSAS-Quarantine
if ($import.Status -ne 'Succeeded') {
    throw 'Do not process rejected quarantine content.'
}
Invoke-SsasHealthBaseline -PackageRoot $import.PackageRoot `
    -RulesPath .\config\rules\baseline.json
```

Use the [offline evidence guide](offline-export-guide.md) when sealing staged
outputs. Do not fabricate outcome metadata, rewrite raw identities, or reseal
changed evidence to bypass validation.

## 6. Plan approved direct collection

Before any live run, record the candidate, targets, window, least-privilege
identities, output location, stop conditions, and reviewer. Validate module
compatibility on representative lab versions first. Start with a dry run:

```powershell
Invoke-SsasHealthDirectBaseline -Server 'synthetic-a.example.invalid\TABULAR' `
    -ComputerName 'synthetic-a.example.invalid' -ServerId SYN-LAB-A `
    -InstanceId instance-0001 -Platform OnPremises -RunId assessment-001 `
    -PackageRoot C:\SSAS-Work\AssessmentA -RulesPath .\config\rules\baseline.json -WhatIf
```

Replace synthetic targets only with approved values. `-WhatIf` avoids collector
calls and package creation; it does not prove permissions or compatibility.
The one-server runner needs a new/empty output directory and does not resume.
Use the [direct runbook](direct-mode-runbook.md) for credentials, optional SQL
Agent/Azure capture, bounded diagnostics, cancellation, and estate procedures.

Estate collection uses the privately prepared operator CSV:

```powershell
Invoke-SsasHealthEstateBaseline -InventoryPath .\private-input\estate.csv `
    -RunId assessment-001 -PackageRoot C:\SSAS-Work\EstateReview `
    -RulesPath .\config\rules\baseline.json -WhatIf
```

The inventory must exist even for a dry run. Estate `-Resume` requires unchanged
inventory, rules, and run identity, plus matching recorded artifact hashes.
Never hand-edit checkpoints or hashes. Authorization for one server or a lab
does not authorize an estate-wide or production assessment.

To see which server and operation ran, when, how far it progressed and why it
failed, add `-OperationalOutputRoot <access-controlled folder outside the
package>` to a direct, estate or individual command and read the result with
`Get-SsasHealthExecutionStatus`. The files name real servers: keep them out of
evidence packages, transfers and reports, and use `-Shareable` for diagnostics
that leave your host. See the [direct runbook](direct-mode-runbook.md#track-execution-optional)
and the [data model](data-model.md#execution-tracking) for status meanings,
recovery and retention.

For an independently managed baseline, create a job, then start and query it:

```powershell
$job = New-SsasHealthJob -WorkflowName BaselineAssessment.Offline `
    -PackageRoot C:\SSAS-Work\EvidencePack -RulesPath .\config\rules\baseline.json `
    -OperationalOutputRoot C:\SSAS-Operations
Start-SsasHealthJob -OperationalOutputRoot C:\SSAS-Operations -JobId $job.JobId
Get-SsasHealthJobStatus -OperationalOutputRoot C:\SSAS-Operations -JobId $job.JobId
Get-SsasHealthJobHistory -OperationalOutputRoot C:\SSAS-Operations -JobId $job.JobId
```

`Start-SsasHealthJob` runs synchronously in the calling PowerShell process; it
is not a scheduler or Windows service. Use another approved session to query
or request cancellation of an active job.
`Stop-SsasHealthJob` writes a cooperative cancellation request. `Resume-SsasHealthJob`
replays the journal and creates a new attempt after interruption. `New-SsasHealthJob`
does not accept credentials; never put secrets into job names or path metadata.

## 7. Review outputs conservatively

```text
EvidencePack\
  package.json               Package version, run, manifest commitment
  manifest.json              Artifact identity, status, size, hash, privacy
  inventory.csv              Sanitized server, instance, platform
  runs\<RunId>\<ServerId>\    Minimized evidence and collector outcomes
  normalized\1.0.0\           Canonical and derived assessment documents
  reports\                   JSON, CSV, and HTML review outputs
  logs\                      Lifecycle records and estate state when applicable
```

`Succeeded` means an operation passed its applicable checks, not that SSAS is
healthy. `Complete` means that server's required evidence capabilities are
satisfied; optional failures may still exist. Missing or unsuccessful required
evidence yields `Incomplete`, no score, and Low confidence. Invalid schemas,
privacy metadata, hashes, or identity associations are rejected.

Triage states are `Healthy`, `Review`, `DeepDive`, and `Incomplete`. Healthy
requires complete evidence and at least one evaluated technical rule; evidence
coverage alone is reported as `Incomplete` (`NoTechnicalRulesEvaluated`).
Review/DeepDive indicate
severity-based analyst attention; `DeepDive` does not start or authorize capture.
Read the [report guide](report-guide.md) before sharing conclusions.

The baseline does not automatically publish the optional executive and
correlation reports. After baseline assessment:

```powershell
$evidence = 'C:\SSAS-Work\SyntheticReview'
Invoke-SsasHealthDiagnosticCorrelation -PackageRoot $evidence -ClockSkewSeconds 15
Publish-SsasHealthExecutiveSummary -PackageRoot $evidence
```

`ClockSkewSeconds` is an assumed boundary allowance, not a measured clock
correction. Missing processing/performance/DMV inputs stay explicit.

If freshness is required, apply separately agreed thresholds:

```powershell
Test-SsasHealthEvidenceFreshness -PackageRoot $evidence `
    -MaximumAgeHours 24 -MaximumClockSkewMinutes 5
```

The values are examples, not customer policy. Missing/legacy timestamps are
`Unknown`; freshness does not automatically change triage or scores.

## 8. Transfer, retain, and clean up

Treat packages, reports, manifests, and operational state as potentially
sensitive even after minimization. Have the assessment reviewer inspect the
export, then use the customer-approved transfer channel; no automatic upload
is implemented. Retain the candidate identifier, trusted checksums, tool/test
results, scope and permission approvals, inventory aliases, completeness
results, and sanitized failure codes.

Do not transfer tokens, credential objects, transcripts, the original operator
inventory, full exceptions, or unminimized source responses. Preserve raw
evidence, rejected quarantine content, and checkpoints under agreed retention.
Stop collection before cleanup. Remove only explicitly identified, approved
disposable output; never delete active evidence or engine objects by name
pattern. For failures, follow [troubleshooting](troubleshooting.md).

## 9. Choose the correct command and options

| Need | Entry point and key options |
|---|---|
| Verify source delivery | Compare `git rev-parse HEAD` and `git status --short` with the approved source/commit |
| Verify customer runtime only | `tools\Test-Dependencies.ps1 -RuntimeOnly` |
| Collect and assess one server | `Invoke-SsasHealthDirectBaseline`: `Server`, `ComputerName`, opaque identities, `Platform`, `RunId`, new `PackageRoot`, `RulesPath` |
| Collect now, assess elsewhere | `Export-SsasHealthOfflineEvidence`: same core target/identity inputs, no `RulesPath`; inspect `CollectionStatus` separately from sealing `Status` |
| Assess collected evidence | `Invoke-SsasHealthBaseline -PackageRoot <evidence> -RulesPath <reviewed rules>` |
| Preview collection safely | Add `-WhatIf`; this proves parameter/shape checks only, not connectivity |
| Alternate identities | `SSASCredential`, `WindowsCredential`, optional `SqlAgentCredential` supplied in memory |
| SQL Agent history | Explicit `SqlAgentServer`, `SqlAgentTimeZoneId`, paired history dates and row cap |
| Azure VM metadata/metrics | `ApproveAzureEvidence`, `AzureResourceId`, in-memory `AzureAccessToken`, paired UTC metric window |
| Performance sampling overrides | Low-level `Get-SsasHealthWindowsPerfCounterEvidence`: `SamplingProfile`, `DurationSeconds`, `SampleIntervalSeconds`; see the profile guide |
| Bounded extra capture | Separate Deep Dive/XEvent approvals, interval/duration/size options; see the direct runbook |
| Job lifecycle | `New-`, `Start-`, `Stop-`, `Resume-SsasHealthJob`; `Get-SsasHealthJobStatus`, `Get-SsasHealthJobVisibility` |

Use `Get-Command <command> -Syntax` and `Get-Help <command> -Full` against the
installed module for exact parameter sets. `TrackingScope` is an internal
parent-call parameter; do not construct it yourself.

## 10. Upgrade, rollback and uninstall

Keep versions in separate access-controlled source checkouts. Verify the
approved commit and runtime, import it in a fresh process, and rerun the single-server smoke
test before changing operator shortcuts. Do not overwrite a working install.
Never mix module files, schemas or catalogs from different deliveries.

For rollback, stop new work, wait for current owners to release job/capture
locks, preserve evidence and journals, then select the prior toolkit in a fresh
process. Jobs created by a newer version require compatibility review before
older code resumes them; directory switching alone does not guarantee journal
compatibility. Never edit journals to force rollback.

Uninstall only after no process owns the toolkit or its operational root and
owned XEvent/PerfMon resources are cleaned. Remove the explicitly selected
toolkit/runtime directory; handle evidence and operational logs separately
under the agreed retention policy. These procedures have not been
field-validated on a locked-down customer host.
