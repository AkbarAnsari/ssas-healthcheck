# HOW TO USE: offline review and controlled CSA validation

## 1. Read this gate first

**Current authorization: offline synthetic validation only. Handover and live
execution remain blocked pending independent review, repository-owner licensing
approval, and customer authorization for the exact candidate.**

Building a ZIP, passing CI, `-Confirm`, and approval switches do not grant any of
these approvals. This is not a production-ready release or a tuning/remediation
tool. Do not use it to authorize a 17-server assessment, production Deep Dive,
live cleanup, or operational acceptance.

Start with [package details](PACKAGE_GUIDE.md), [safety](safety.md),
[permissions](permissions.md), and [notices](../NOTICE.md). No open-source
license has been selected; obtain owner permission before redistribution.

## 2. Prerequisites and trusted delivery

- Windows for live Windows/SSAS collection. The module declares PowerShell 7.2+
  but that minimum is not a validated platform matrix. Earlier synthetic
  validation used Windows PowerShell **Core** 7.6.10 and 7.7.0; Windows
  PowerShell 5.1 is unsupported. Revalidate each new candidate.
- Offline assessment needs only PowerShell/.NET. Tests require the exact
  `Pester 5.7.1` and `PSScriptAnalyzer 1.24.0` pins in
  [dependencies.lock.json](../dependencies.lock.json). Do not use a newer
  automatically selected Pester.
- Live DMV/SQL collectors need a separately approved Microsoft `SqlServer`
  module exposing `Invoke-ASCmd`/`Invoke-Sqlcmd`. **No live-compatible version
  is pinned or certified by this toolkit.** Have the customer/CSA approve and
  validate one; do not install an unspecified latest version on a target.
- Remote CIM and counters require reviewed connectivity/permissions. Counter
  paths are English; remote counters use the current Windows identity.
- Acquire dependencies through the organization's approved channel, with
  signature/hash review. The toolkit does not download them during assessment.

On an isolated validation workstation, if an approved gallery is permitted:

```powershell
Install-Module Pester -RequiredVersion 5.7.1 -Scope CurrentUser
Install-Module PSScriptAnalyzer -RequiredVersion 1.24.0 -Scope CurrentUser
Import-Module Pester -RequiredVersion 5.7.1 -Force
Import-Module PSScriptAnalyzer -RequiredVersion 1.24.0 -Force
```

For disconnected workstations, use approved offline module delivery instead.
Do not bypass execution policy or publisher validation to make an import work.

Before extracting a toolkit ZIP, compare `Get-FileHash -Algorithm SHA256` with
the ZIP checksum received **through a separately trusted channel**. Retain the
ZIP, checksum, candidate SHA, approval record, and test results. ZIP checksums
and internal `SHA256SUMS.txt` detect changes; they do not prove authorship.

Run commands from the extracted toolkit root using `pwsh -NoLogo -NoProfile`.
Use absolute paths when calling from another working directory.

```powershell
Get-FileHash -LiteralPath .\ssas-healthcheck-0.1.0-review.zip -Algorithm SHA256
# After independently verifying and extracting the trusted toolkit:
.\tools\Test-HandoverPackage.ps1 -PackageRoot .
Get-Content -LiteralPath .\HANDOVER.json -Raw
Import-Module .\src\SSAS.HealthCheck\SSAS.HealthCheck.psd1 -Force -ErrorAction Stop
Get-Command -Module SSAS.HealthCheck
Get-Help Invoke-SsasHealthDirectBaseline -Full
```

Do not execute verification scripts supplied inside an **evidence** package.
Use only a trusted toolkit; evidence packages are untrusted data.

## 3. Prove the offline installation first

Use a new empty local output location with restricted permissions, never a
customer collection directory. These commands do not connect to targets:

```powershell
.\tools\Test-Dependencies.ps1
.\tools\Test-Contracts.ps1
.\tools\Test-SensitiveData.ps1 -FilePath @(
    Get-ChildItem . -File -Recurse | ForEach-Object FullName
)
$findings = @(Invoke-ScriptAnalyzer -Path .\src -Recurse -Severity Error,Warning)
if ($findings.Count) { throw 'Static analysis failed.' }
$tests = Invoke-Pester -Path .\tests -PassThru -Output Normal
if ($tests.FailedCount -or $tests.SkippedCount -or
    $tests.InconclusiveCount -or $tests.NotRunCount) { throw 'Tests did not fully pass.' }
.\tools\New-SyntheticEvidence.ps1 -OutputRoot .\out\SyntheticReview
$assessment = Invoke-SsasHealthBaseline -PackageRoot .\out\SyntheticReview `
    -RulesPath .\config\rules\baseline.json
$assessment | Select-Object Status,Completeness
```

The customer bundle contains all product tests, including privacy, tamper,
status, direct/offline parity, and isolation cases. Repository-only CI/audit
and packaging tests stay in source; their absence from this distribution is
an explicit package boundary, not a skipped test. For the full repository
closure workflow, see [release guidance](release-guidance.md).

## 4. Prepare inventories and parameters

Two inventories serve different purposes:

1. **Operator estate inventory**: keep outside evidence/output and source
   control, in an access-controlled folder. Columns include `ServerId`,
   `InstanceId`, `Platform`, `HostName`, `SSASInstance`, optional
   `SqlAgentServer`, and `AzureResourceId` for approved Azure capture.
   [inventory.template.csv](../config/inventory.template.csv) is its header
   template, not an already-sanitized package inventory.
2. **Evidence inventory**: exactly `ServerId,InstanceId,Platform`; runners write
   opaque `instance-####` aliases and omit connection targets. Preserve this
   copy once sealed.

Use unique opaque IDs, not customer names/hostnames, for `ServerId` and `RunId`.
`ServerId`/`RunId` accept 1-64 letters, digits, dot, underscore or hyphen,
starting with a letter/digit. `Platform` is `OnPremises` or `AzureVM`.
Never put credentials/tokens in either CSV. A synthetic operator example:

```csv
ServerId,InstanceId,Platform,HostName,SSASInstance,SqlAgentServer,AzureResourceId
SYN-LAB-A,instance-0001,OnPremises,synthetic-a.example.invalid,synthetic-a.example.invalid\TABULAR,,
SYN-LAB-B,instance-0002,AzureVM,synthetic-b.example.invalid,synthetic-b.example.invalid\TABULAR,,
```

Populate approved VM IDs privately before Azure opt-in. The `.invalid` targets
above are non-runnable examples. `profiles/assessment-profile.example.yaml`
and the JSON profile are **illustrations, not runtime settings**; neither
runner accepts a profile path. Required capabilities are actually enforced by
`config/evidence-requirements.json`. Do not edit that policy to force Healthy.

## 5. Offline evidence workflow

This consumes previously approved, privacy-minimized schema-valid outputs.
It is **not** a customer-side collector for arbitrary SSMS exports.

For a sealed directory, verify before assessing:

```powershell
$evidence = (Resolve-Path .\EvidencePack).Path
Import-SsasHealthOfflineEvidence -PackageRoot $evidence
Test-SsasHealthEvidenceCompleteness -PackageRoot $evidence
Invoke-SsasHealthBaseline -PackageRoot $evidence -RulesPath .\config\rules\baseline.json
```

For ZIP evidence, use bounded quarantine import, not blind extraction:

```powershell
Import-SsasHealthOfflineEvidenceArchive -ArchivePath .\EvidencePack.zip `
    -QuarantineRoot .\quarantine -WhatIf
# Execute the import only after approval to handle this evidence:
$import = Import-SsasHealthOfflineEvidenceArchive -ArchivePath .\EvidencePack.zip `
    -QuarantineRoot .\quarantine
if ($import.Status -ne 'Succeeded') { throw 'Do not process rejected quarantine content.' }
Invoke-SsasHealthBaseline -PackageRoot $import.PackageRoot -RulesPath .\config\rules\baseline.json
```

The sealer creates metadata around an existing staged run and must not overwrite
an already sealed package. Supply a separate three-column source inventory to
create an aliased package copy, or an already-sanitized package inventory. Raw
artifact identities must already match those aliases; sealing does not rewrite
them. Missing outcome metadata/unknown fields fail closed. Follow the
[offline guide](offline-export-guide.md); do not fabricate model or status files.

## 6. Direct workflow: future approved lab only

**Do not run live commands now.** The current permission is offline preparation
only. Before any later approved lab run, agree on exact candidate, targets,
window, least-privilege identities, output location, stop conditions, and
reviewer. Check module compatibility on representative lab versions first.

Start with the dry run below; `-WhatIf` does not prove permissions or
compatibility. Never remove it as part of this offline task:

```powershell
Invoke-SsasHealthDirectBaseline -Server 'synthetic-a.example.invalid\TABULAR' `
    -ComputerName 'synthetic-a.example.invalid' -ServerId SYN-LAB-A `
    -InstanceId instance-0001 -Platform OnPremises -RunId synthetic-lab-001 `
    -PackageRoot .\out\LabA -RulesPath .\config\rules\baseline.json -WhatIf
```

The runner collects DMV/CIM/baseline counters sequentially, seals a new
`Direct` package, and invokes the same offline assessment. SQL Agent is disabled
unless `-SqlAgentServer` names an explicitly approved separate Database Engine
target. In-memory `SSASCredential`, `WindowsCredential`, and `SqlAgentCredential`
have distinct purposes; remote counters use the current identity.

For a future separately approved Azure VM lab, use `-Platform AzureVM`,
`-ApproveAzureEvidence`, `-AzureResourceId $approvedVmId`, and
`-AzureAccessToken $secureToken`. Obtain those variables through a reviewed
mechanism, never a literal secret or transcript. The token must be a scoped
SecureString for `https://management.azure.com/`. At most a 24-hour five-minute
metric window is queried. Without Azure evidence an AzureVM baseline remains
Incomplete. Low-level `Get-SsasHealthAzureVMEvidence` uses `-ApproveAzureRead`,
not the runner's `-ApproveAzureEvidence`.

## 7. Estate workflow and restart

The estate command uses the operator CSV, creates a sanitized evidence inventory,
processes rows sequentially, and checkpoints path/size/hash state per server:

```powershell
Invoke-SsasHealthEstateBaseline -InventoryPath .\private-input\estate.csv `
    -RunId synthetic-estate-001 -PackageRoot .\out\EstateReview `
    -RulesPath .\config\rules\baseline.json -WhatIf
```

That file must exist for a dry run. Prepare it privately, not under the evidence
package. For a future approved two-server run, add Azure opt-in/token only after
the Azure row has an approved VM ID. This is not authorization for 17 servers.

The one-server runner does not resume. Estate `-Resume` requires unchanged
inventory/rules/run identity and matching recorded artifacts. Successful servers
are skipped after verification; partial/failed server trees may be reset and
recollected only by the approved runner after verification. Unexpected in-flight
artifacts require inspection; do not hand-edit checkpoints or hashes. Resume
is not a rollback. Preserve rejected artifacts for review.

## 8. Interpret outputs conservatively

```text
EvidencePack\
  package.json               # package version/run and manifest commitment
  manifest.json              # artifact identity, status, size, hash, privacy
  inventory.csv              # sanitized server/instance/platform
  runs\<RunId>\<ServerId>\    # minimized raw evidence, collector outcomes
  normalized\1.0.0\           # canonical, completeness, rules, triage, findings
  reports\                   # JSON/CSV/HTML derived outputs
  logs\                      # lifecycle JSONL; estate checkpoints when used
```

| State | Meaning / operator action |
|---|---|
| Succeeded | This collector/artifact passed its applicable validation; not a health certification. |
| Partial | Some collection/source work failed or is incomplete; required evidence cannot be satisfied. |
| Failed | Unusable source/operation; stop relying on it and investigate the safe failure record. |
| Excluded | Explicit scope decision with a reason; cannot satisfy required evidence. |
| NotApplicable | Recorded supported reason only; does not waive baseline required capabilities. |
| Missing | Computed absence, not an on-disk success status. |
| Complete | That server's required verified capabilities are satisfied; optional failures may still exist. |
| Incomplete | Required evidence absent/ineligible; no score and never Healthy. |

Triage is `Healthy`, `Review`, `DeepDive`, or `Incomplete`. The four current rules
check evidence coverage, **not SSAS tuning or product health**. Healthy means
only that applicable coverage rules passed. Review/DeepDive indicate existing
severity-based analyst attention; `DeepDive` does not start or authorize capture.
Scores/confidence are preliminary deterministic labels, not probabilities.
Read [report interpretation](report-guide.md) before sharing conclusions.

Freshness is separate: supply agreed thresholds to
`Test-SsasHealthEvidenceFreshness -MaximumAgeHours 24 -MaximumClockSkewMinutes 5`.
Those numbers are examples, not customer policy. Unknown/stale timestamps do
not automatically change the current triage calculation.

## 9. Deep Dive, XEvents, safety, and troubleshooting

- Deep Dive PerfMon requires separate opt-in and approval, max five minutes,
  bounded output; cancellation cannot interrupt a running counter request.
- XEvents are **mutating instrumentation**, disabled by default. They create
  temporary engine traces/sessions, then attempt cleanup only of owned objects.
  Separate privileges and explicit `-ApproveXEventCapture` are required.
  Cleanup failure blocks publication and requires an authorized DBA; never
  improvise DROP/KILL/restart instructions. See the [direct runbook](direct-mode-runbook.md).
- No remediation, processing, restart, cache clearing, model edits, SQL Agent
  changes, representative-query execution, or inferred estate-wide approval.
- On schema/version/privacy/hash/identity errors, stop, preserve the rejected
  package unchanged, and correct the export process at the source. Never
  reseal untrusted evidence to hide tampering.
- If tests skip/fail, dependencies are unapproved, or targets differ from the
  approved inventory, do not collect. See [troubleshooting](troubleshooting.md).

## 10. Review return and cleanup

The next CSA should receive the candidate SHA, ZIP checksum via trusted channel,
test counts and versions, approved scope/permissions, reviewer/authorization
records, inventory **aliases**, completeness/missingness, and sanitized failure
codes. Package and reports remain sensitive operational information despite
minimization. Human-review the entire export before using the customer-approved
transfer channel; no automatic upload is implemented.

Do not return tokens, credential objects, transcripts, original operator
inventory, full exceptions, or raw source responses. Preserve raw evidence,
quarantine rejections, and checkpoints under agreed retention. Stop collection
before cleanup; never delete active evidence or engine objects by name pattern.
Only remove explicitly identified disposable **synthetic** output after review.
Bundle-build staging and verifier scratch directories are local, not customer
infrastructure. Removing them grants no authority for live cleanup.
