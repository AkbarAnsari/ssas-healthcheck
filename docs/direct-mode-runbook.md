# Direct collection runbook

## Approval and preparation

Live collection requires independent review of the final candidate, applicable
licensing permission, explicit customer authorization, and representative lab
validation. No live-platform compatibility matrix is certified. Start with the
[user guide](HOW_TO_USE.md), [permissions](permissions.md), and [safety](safety.md).

Before collection, record:

- The exact toolkit candidate and approved SSAS, Windows, Database Engine, and
  Azure targets.
- The collection window, allowed evidence types, output/transfer locations,
  retention, reviewer, and stop conditions.
- Least-privilege identities, approved `SqlServer` module version, connectivity,
  and version-specific XEvents permissions/recovery where applicable.

All targets below are synthetic placeholders. Replace them only with approved
values. Start with `-WhatIf`; it prevents collector calls and package creation,
but does not validate live connectivity or permissions. Approval switches and
`ShouldProcess` confirmation do not substitute for customer authorization.

## 1. One-server baseline

Import the trusted module and use a new/empty output location:

```powershell
Import-Module .\src\SSAS.HealthCheck\SSAS.HealthCheck.psd1 -Force -ErrorAction Stop
Invoke-SsasHealthDirectBaseline `
    -Server 'synthetic-a.example.invalid\TABULAR' `
    -ComputerName 'synthetic-a.example.invalid' `
    -ServerId SYN-LAB-A -InstanceId instance-0001 -Platform OnPremises `
    -RunId assessment-001 -PackageRoot C:\SSAS-Work\AssessmentA `
    -RulesPath .\config\rules\baseline.json -WhatIf
```

The runner collects DMV, SSAS configuration/log summary, Windows host, and baseline counter evidence
sequentially, adds any approved optional captures, seals/verifies the package,
and runs the offline assessment. It does not resume or overwrite an existing
run. Collector failures are recorded in `collection-status.json` with sanitized
exception types; other collectors can continue. Unsatisfied required evidence
keeps completeness/triage `Incomplete` and the baseline result `Partial`.

Use distinct in-memory `-SSASCredential` and `-WindowsCredential` parameters
only when approved and needed. Credentials are not serialized. Remote
`Get-Counter` always uses the current Windows identity.

### Baseline collector behavior

| Collector | Scope and limitations |
|---|---|
| SSAS DMV | Discovers supported rowsets using XMLA `DISCOVER_SCHEMA_ROWSETS`; uses fixed rowsets, approved SELECT columns, and filtered property names. Catalogs remain in memory and become opaque path aliases. XML is structurally minimized before persistence. Reviewed `ServerMode` and model `CompatibilityLevel` values feed evidence readiness; model names remain excluded. |
| SSAS configuration/log | Reads `DataDir` and `LogDir` through a fixed `DISCOVER_PROPERTIES` query, then reads `Config\msmdsrv.ini` and `msmdsrv.log` on the explicit Windows target. If either property is unavailable, collection is `NotApplicable` and no files are read. File contents are bounded to 4 MiB and 16 MiB and handled in memory only. Only allowlisted numeric settings, generic directory aliases, severity counts, and UTC timestamps are written. Access requires the SSAS properties permission and read access to those files; remote reads use approved PowerShell remoting and optional `-WindowsCredential`. |
| Windows host | Reads fixed Win32 CIM classes/properties, NUMA topology through the Windows API (remote targets require approved PowerShell remoting), and the active power plan. NIC enabled/status/speed, time zone and W32Time source category are captured; host/domain names, raw power-plan names, source names, IP, MAC, account and credential values are not persisted. Optional unavailable data is `NotApplicable` with a reason; collection/permission failures remain visible. |
| Baseline counters | Retains a configured series for fixed English CPU, memory, system queue and disk paths. Defaults are 600 seconds/15-second interval per counter, collected sequentially; total elapsed time can exceed an hour. Unsupported/localized paths fail individually. See [performance profiles](PerfMon-Collection-Profiles.md). |

Model readiness supports TMSCHEMA assessment for Tabular models at compatibility
level 1200 or later. Multidimensional and known older Tabular models are reported
as `NotApplicable` with a reason, but the required model capability remains
incomplete. The toolkit does not fall back to ASSL, TOM, or ADOMD; that scope
remains an owner decision pending lab validation.

### Optional SSAS PerfMon Deep Dive

The default Deep Dive counter profile remains the seven Windows CPU, memory,
queue, and disk counters. Operators may explicitly add the reviewed SSAS Locks,
Memory, Processing, Storage Engine Query, Threads, and Reliability counters.
The SSAS instance name is required to construct the local Performance Monitor
object path, is validated as a safe identifier, and is never written to evidence.
New captures record `CounterProfile` (`WindowsBaseline` or `WindowsAndSSAS`) and
`CollectionMethod`; earlier Deep Dive evidence without these fields is interpreted
as `WindowsBaseline`.

```powershell
Get-SsasHealthWindowsDeepDivePerfMonEvidence `
    -ComputerName 'synthetic-a.example.invalid' `
    -ServerId SYN-LAB-A -InstanceId instance-0001 `
    -RunId assessment-001 -OutputRoot C:\SSAS-Work\AssessmentA `
    -ApproveDeepDive -IncludeSSASCounters -PerfMonInstanceName 'TABULAR' `
    -DurationSeconds 30 -SampleIntervalSeconds 1 -WhatIf
```

For an approved local capture that requires a managed collector set, use
`-CaptureMethod Logman -PerfMonInstanceName 'TABULAR'` instead. Logman is
restricted to the collector host itself; remote targets continue to use the
existing `Get-Counter` mode. The toolkit creates a uniquely named set from the
fixed catalog, caps the BLG at 8 MiB and the capture at five minutes, and stops
and deletes only that owned set in `finally`. It converts the temporary BLG to
CSV with Windows `relog` on the same host, validates all counter columns and
timestamps, and publishes only the schema-validated sanitized JSON. BLG and CSV
files are temporary and are not added to the package. Cancellation or cleanup,
conversion, path, schema, and size errors prevent publication; cleanup failures
must be resolved by an operator before retrying. `-WhatIf` does not invoke
Get-Counter, logman, or relog and does not create capture files.

Example output metadata:

```json
{
  "CollectionMethod": "Logman",
  "CounterProfile": "WindowsAndSSAS",
  "Counters": [
    {
      "CounterId": "ssas-current-lock-waits",
      "CounterPath": "\\MSOLAP$*:Locks\\Current lock waits",
      "Unit": "Count",
      "Status": "Succeeded"
    }
  ]
}
```

Counter evidence is operational telemetry, not a health verdict. Missing or
unsupported SSAS counters remain visible as failed/partial capture data and do
not imply healthy behavior. See [Analysis Services performance counters](https://learn.microsoft.com/en-us/analysis-services/instances/performance-counters-ssas?view=sql-analysis-services-2025),
[logman create counter](https://learn.microsoft.com/en-us/windows-server/administration/windows-commands/logman-create-counter),
and [relog](https://learn.microsoft.com/en-us/windows-server/administration/windows-commands/relog).

Unsupported optional rowsets are recorded as `NotApplicable`; other rowsets
are explicitly excluded by privacy policy. Query/parse failures do not become
success. Unsafe XML is not persisted. Live SSAS/SQL commands require approved
`Invoke-ASCmd` and/or `Invoke-Sqlcmd` from the Microsoft `SqlServer` module.

The config/log summary is optional and does not affect evidence completeness or
triage. The direct collector transfers bounded source content to the trusted
collector process only in memory so direct and offline collection share the
same parser. Configuration values not in the privacy allowlist and all log
messages are discarded. Explicit offset timestamps are normalized to UTC;
timezone-naive timestamps use the target host's time zone only when conversion
is unambiguous. Failed, ambiguous, or unavailable conversions remain null.
Only generic `dir-####` aliases are persisted; actual paths remain on the
target and are never included in the package.

## 2. Optional SQL Agent metadata

Add `-SqlAgentServer` to select an explicitly approved SQL Server Database Engine
instance. It is never inferred from the SSAS or Windows target.
`-SqlAgentCredential` is an optional, separate in-memory credential.

Five fixed read-only `msdb` queries collect aliased job state, step subsystem,
schedules, latest outcomes, and bounded history. Job/category/schedule/step
names, step commands, history messages, owners, and credentials are omitted.
Unknown step subsystems are written as `Other`; no source command text is read.

History defaults to the last 30 SQL Server-local calendar dates and at most
5,000 rows per server. Supply `-SqlAgentHistoryStartDate` and
`-SqlAgentHistoryEndDate` together as inclusive `yyyy-MM-dd` dates to select a
specific local-date window; use `-SqlAgentHistoryMaximumRows` to set a per-server
cap from 1 through 10,000. The collector requests one extra row to detect a cap:
if truncated, `HistoryWindow.Truncated` is `true` and collector status is
`Partial`. The query itself remains successful. Supply `-SqlAgentTimeZoneId` with
the SQL Agent endpoint's Windows or IANA time-zone ID. The estate runner reads
the equivalent per-server `SqlAgentTimeZoneId` inventory field. Without a valid
zone, normalized UTC timestamps remain null; ambiguous or invalid daylight-saving
times also remain null. The toolkit never substitutes the collection host's
time zone.

```powershell
Invoke-SsasHealthDirectBaseline `
    -Server 'synthetic-a.example.invalid\TABULAR' `
    -ComputerName 'synthetic-a.example.invalid' `
    -ServerId SYN-LAB-A -InstanceId instance-0001 -Platform OnPremises `
    -RunId sql-agent-history-001 -PackageRoot C:\SSAS-Work\sql-agent-history-001 `
    -RulesPath .\config\rules\baseline.json -SqlAgentServer 'synthetic-engine' `
    -SqlAgentTimeZoneId 'UTC' `
    -SqlAgentHistoryStartDate '2026-01-01' -SqlAgentHistoryEndDate '2026-01-31' `
    -SqlAgentHistoryMaximumRows 5000 -WhatIf
```

`Get-SsasHealthSqlAgentEvidence` accepts the equivalent unprefixed history
parameters and `-TimeZoneId` when invoked individually. The query catalog
identifies the fixed operations and their dependency order; it is not executable
evidence input.

Example sanitized output fields:

```json
{
  "JobSteps": [
    { "JobAlias": "job-0001", "StepId": 1, "StepType": "Database", "Subsystem": "TSQL" }
  ],
  "History": [
    {
      "JobAlias": "job-0001", "StepId": 0, "RunDateLocal": "2026-01-01",
      "RunTimeLocal": "01:00:00", "Outcome": "Succeeded",
      "DurationSeconds": 30, "RetriesAttempted": 0
    }
  ],
  "HistoryWindow": {
    "Mode": "Explicit", "RollingDays": null, "StartDate": "2026-01-01",
    "EndDate": "2026-01-31", "TimeBasis": "SqlServerLocalDate",
    "MaximumRows": 5000, "TimeZoneId": "UTC", "Truncated": false
  }
}
```

Normalization writes `normalized/1.0.0/processing-history.json`. It includes
job-level SQL Agent history for jobs with an allowlisted Analysis Services step,
including an in-progress outcome when reported, with job aliases, duration,
retries, and evidence references. `ModelAlias` remains null
unless a source can safely identify the model; command text is never read.
Unknown time zones are recorded in `Sources` and leave UTC timestamps null.
An in-progress job keeps `EndedAtUtc` null; ambiguous or invalid local times keep
both UTC timestamps null while retaining the SQL Server-local start time.
Duration-trend and recurring-failure rules are not part of this package; they
are not shipped; no future delivery date is implied. New SQL Agent evidence uses schema 1.3.0; schemas
1.1.0 and 1.2.0 remain valid.

Example sanitized normalized record:

```json
{
  "SchemaVersion": "1.0.0",
  "RunId": "sql-agent-history-001",
  "Sources": [
    {
      "EvidenceId": "ev-0123456789abcdef0123",
      "ServerId": "SYN-LAB-A",
      "InstanceId": "instance-0001",
      "Status": "Succeeded",
      "HistoryQueryStatus": "Succeeded",
      "StepsQueryStatus": "Succeeded",
      "Truncated": false,
      "TimeZoneId": "UTC"
    }
  ],
  "ProcessingHistory": [
    {
      "ProcessingId": "processing-0123456789abcdef0123",
      "RunId": "sql-agent-history-001",
      "ServerId": "SYN-LAB-A",
      "InstanceId": "instance-0001",
      "JobAlias": "job-0001",
      "ModelAlias": null,
      "StartedAtLocal": "2026-01-01T01:00:00",
      "StartedAtUtc": "2026-01-01T01:00:00.0000000Z",
      "EndedAtUtc": "2026-01-01T01:00:30.0000000Z",
      "DurationSeconds": 30,
      "Outcome": "Succeeded",
      "RetriesAttempted": 0,
      "TimestampStatus": "Converted",
      "SourceTimeZoneId": "UTC",
      "EvidenceIds": ["ev-0123456789abcdef0123"]
    }
  ]
}
```

## 3. Optional Azure VM and Monitor evidence

For `Platform AzureVM`, supply:

- `-ApproveAzureEvidence`.
- `-AzureResourceId` identifying the approved VM; comparison follows Azure's
  case-insensitive resource-ID rules.
- `-AzureAccessToken` as an in-memory SecureString scoped for
  `https://management.azure.com/`.

Obtain the token through an approved mechanism; never put a literal token in
scripts, shell history, inventory, or transcripts. The toolkit does not acquire
tokens or create role assignments. The low-level Azure collector uses
`-ApproveAzureRead`, not the runner's switch.

```powershell
# Obtain $approvedVmId and $secureToken through approved local mechanisms.
Invoke-SsasHealthDirectBaseline `
    -Server 'synthetic-b.example.invalid\TABULAR' `
    -ComputerName 'synthetic-b.example.invalid' `
    -ServerId SYN-LAB-B -InstanceId instance-0001 -Platform AzureVM `
    -AzureResourceId $approvedVmId -AzureAccessToken $secureToken `
    -ApproveAzureEvidence -RunId assessment-azure-001 `
    -PackageRoot C:\SSAS-Work\AssessmentAzure `
    -RulesPath .\config\rules\baseline.json -WhatIf
```

Each VM receives one fixed Compute VM GET, up to 16 Network Interface GETs,
one VM extensions list GET, and up to seven Monitor metric GETs. Disk settings
are projected from the VM response. The collector writes `vm-inventory.json`,
`monitor-metrics.json`, `disks.json`, `network.json`, and `extensions.json`
under the server's `azure` directory. The new depth files use strict schemas
as field allowlists: they contain no resource IDs, tags, IP addresses, extension
names, settings, or raw response messages. They are optional for older package
compatibility, but a present failed depth artifact keeps Azure completeness
Incomplete. The metric window is at most 24 hours with five-minute samples; use
`-AzureMetricsStartUtc` and `-AzureMetricsEndUtc` to select it.
Requests have a 30-second timeout, share a four-minute request budget, and
combined serialized evidence is capped at 8 MiB. Cancellation is checked between
requests and cannot interrupt an in-flight call. Tokens are never written to
evidence, status, or resume state.
AzureVM baselines without the required Azure evidence remain Incomplete.

## 4. Optional bounded Deep Dive PerfMon

Available through the one-server runner only:

```powershell
Invoke-SsasHealthDirectBaseline `
    -Server 'synthetic-a.example.invalid\TABULAR' `
    -ComputerName 'synthetic-a.example.invalid' `
    -ServerId SYN-LAB-A -InstanceId instance-0001 -Platform OnPremises `
    -RunId assessment-perf-001 -PackageRoot C:\SSAS-Work\AssessmentPerf `
    -RulesPath .\config\rules\baseline.json `
    -ApproveDeepDivePerfMon -DeepDiveDurationSeconds 30 `
    -DeepDiveSampleIntervalSeconds 1 -WhatIf
```

Duration is 2-300 seconds; the 1-60 second interval must divide the duration.
`-DeepDiveMaximumOutputBytes` accepts 64 KiB-8 MiB. Only reviewed counters are
queried. Captures have a unique ID, UTC timestamps, per-counter/sample failures,
and a separate artifact path from baseline counters.

Cancellation is cooperative between synchronous reads and interval waits;
it cannot interrupt an in-flight `Get-Counter`. Cancelled or invalid/oversized
captures are not published. Review any partial surrounding package before
retrying. Offline summaries are descriptive and apply no health thresholds.

## 5. Optional SSAS and SQL Server XEvents

**XEvents create and remove temporary engine instrumentation. They are not
read-only and require separate authorization and version-specific privileges.**

Use `-ApproveXEventCapture` and the required `ShouldProcess` confirmation.
The direct runner requires `-XEventSqlServerInstance`; SSAS uses `-Server`.
The estate runner uses each row's `SqlAgentServer` and requires it for every
row when capture is approved. `-XEventSqlServerCredential` is an optional
in-memory credential; estate collection can otherwise use `-SqlAgentCredential`.

- `-XEventDurationSeconds` is 1-300 seconds.
- Each collector uses a unique temporary ring-buffer trace/session, with a
  1 MiB target/output bound and 30-second query timeouts.
- SSAS captures only `AuditServerStartsAndStops`, persisting event name and UTC
  timestamp.
- SQL Server captures only `sqlos.wait_info` for waits of at least 1,000 ms,
  persisting wait type, duration, signal duration, opcode, and UTC timestamp.
- No actions are enabled. Raw target responses, query text, usernames, object
  names, server names, and credentials are not persisted.
- Available loss/truncation indicators are recorded. Zero events is a valid
  observation, not proof of health or absence.

Cancellation is checked during the wait, not inside an in-flight engine call.
Cleanup runs in `finally` and targets only the collector-owned session.
Cleanup failures are surfaced and prevent artifact publication. Stop and
engage an authorized DBA under the approved recovery procedure; never improvise
broad DROP, KILL, or restart actions.

The SSAS `event_file` candidate is a reference catalog, not a deployable
profile. The toolkit does not enable it or accept raw XEL. Native rollover
limits, implicit fields (including potentially sensitive content), and
owned-session cleanup need validation on an approved SSAS build.

### Bounded exception-driven Deep Dive

Use the orchestrator for a selected server after the baseline identifies an
exception. Use a **new unsealed Direct staging directory** with `package.json`
and an alias-only `inventory.csv` for this run and server. Do not use the
already sealed root returned by the baseline. For example, initialize a
synthetic staging directory before previewing collection:

```powershell
$stage = New-Item -ItemType Directory -Path C:\SSAS-Work\DeepDive-001 -ErrorAction Stop
[ordered]@{
    PackageSchemaVersion = '1.0.0'
    PackageVersion = '0.1.0'
    RunId = 'deepdive-001'
    CollectionMode = 'Direct'
    CreatedAtUtc = [DateTime]::UtcNow.ToString('o')
} | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $stage.FullName 'package.json')
'ServerId,InstanceId,Platform', 'SYN-LAB-A,instance-0001,OnPremises' |
    Set-Content -LiteralPath (Join-Path $stage.FullName 'inventory.csv')
```

PerfMon runs first, followed by the existing metadata-only SSAS XEvents
capture if separately approved, and DMV snapshots if requested:

```powershell
$cancel = [System.Threading.CancellationTokenSource]::new()
Invoke-SsasHealthDeepDive `
    -Server 'synthetic-a.example.invalid' `
    -ComputerName 'synthetic-a.example.invalid' `
    -ServerId SYN-LAB-A -InstanceId instance-0001 `
    -RunId deepdive-001 -OutputRoot $stage.FullName `
    -OperationalOutputRoot C:\SSAS-Operations `
    -ApproveDeepDive -ApproveXEventCapture -IncludeDmvSnapshots `
    -DurationSeconds 30 -SampleIntervalSeconds 1 `
    -MaximumOutputBytes 1048576 `
    -CancellationToken $cancel.Token -WhatIf
```

`ApproveDeepDive` and `ApproveXEventCapture` are distinct approvals. Each
collector has its own bounded window and cleanup; captures run sequentially,
not simultaneously. The returned summary contains one parent
`<RunId>-<ServerId>-<UTC>` CaptureId and each artifact's existing GUID
CaptureId, status, and path. Execution tracking records the parent CaptureId
in the operation activity name and keeps the collector lifecycle nodes under
that operation. Use an opaque `ServerId`; actual targets remain only in the
access-controlled operational tracking output. Neither the summary nor
`execution.json` is written into the evidence package.

The PerfMon `MaximumOutputBytes` limit applies to its JSON artifact; XEvents
retains its own 1 MiB target/output bound. DMV snapshots apply the byte limit
independently (1 MiB by default). `Partial` means one or more requested
captures did not succeed fully; it is not a health verdict. A thrown
collector or cleanup error fails the orchestrator and remains visible in
execution tracking. The host application may cancel through the supplied
`CancellationToken`; cancellation is cooperative between synchronous calls
and cannot interrupt a call already in flight. `-WhatIf` returns
`NotCollected` without target calls or filesystem writes.

For DMV-only collection, use `Get-SsasHealthSSASDmvSnapshotEvidence` with the
same `-Server`, `-ServerId`, `-InstanceId`, `-RunId`, `-OutputRoot`, and
`-ApproveDeepDive`; no Windows target or instrumentation is needed. It uses
the approved `Invoke-ASCmd` dependency and reads six fixed projections:
sessions, commands, jobs, locks, transactions, and memory grants. Standalone
defaults are 30 seconds, 5 seconds between rounds, up to 12 rounds, and up to
100 rows per rowset per round. `-MaximumSamples` and `-MaximumRowsPerRowset`
are capped at 60 and 500. These are bounded observations, not exhaustive
inventories; row limits, unsupported projections, and query failures remain
visible. Late provider responses are discarded. No query text, endpoint,
raw identifiers, or provider error messages are written to evidence.

After approved collection (without `-WhatIf`) and before transferring
evidence, seal the staging with `New-SsasHealthEvidenceManifest -PackageRoot
$stage.FullName -RunId deepdive-001 -CollectionMode Direct`. The same verified
package can be analyzed offline without the provider installed. Snapshots
alone do not satisfy baseline evidence requirements or improve health triage.

## 6. Estate baseline and resume

Prepare the private operator inventory described in the
[user guide](HOW_TO_USE.md). `HostName` and `SSASInstance` are required in
addition to `ServerId`, `InstanceId`, and `Platform`. `SqlAgentServer` is optional
unless XEvents are approved. Approved AzureVM rows additionally require valid
`AzureResourceId` values. Optional ownership/SLA/timezone/processing-window
context stays in the operator inventory; the run records only its fingerprint
in `package.json` and `logs\estate-state.json`. Supply
the original inventory through the verified `AssessmentContextPath` path for
standalone reassessment. Only the verified Tier-1 criticality modifier is used
by triage; other SLA/window context is not assessed. Leave owner-dependent
values blank until their source and review policy are approved.

```powershell
Invoke-SsasHealthEstateBaseline -InventoryPath .\private-input\estate.csv `
    -RunId assessment-estate-001 -PackageRoot C:\SSAS-Work\EstateReview `
    -RulesPath .\config\rules\baseline.json -WhatIf
```

Rows run sequentially. Ordinary collector failures do not prevent later
servers from running; cancellation stops before later servers and checkpoints
the active artifact snapshot. The final package is sealed and assessed once.

For Azure capture, add `-ApproveAzureEvidence -AzureAccessToken $secureToken`.
All AzureVM resource IDs and the metric window are validated before collection.
Only AzureVM rows receive Azure requests; the token is not passed to OnPremises
rows or persisted.

To resume, repeat the same approved command with `-Resume`:

```powershell
Invoke-SsasHealthEstateBaseline -InventoryPath .\private-input\estate.csv `
    -RunId assessment-estate-001 -PackageRoot C:\SSAS-Work\EstateReview `
    -RulesPath .\config\rules\baseline.json -Resume -WhatIf
```

Resume verifies the run ID, exact inventory/rules and assessment-context hashes,
server set, copied inventory, metadata, state schema, and recorded artifact
paths/sizes/hashes. Legacy checkpoints without a context hash remain resumable
only with their exact original inventory; newly created runs bind the
context fingerprint in both package metadata and checkpoint state.
Successful servers are skipped only after verification. Partial/failed output
is verified and checkpointed before reset/recollection; a sealed partial run
must pass manifest-commitment verification before reopening.

`logs\estate-state.json` is operational state outside the evidence manifest.
An exclusive `logs\estate-run.lock` prevents concurrent writers and is released
by the operating system when the process exits. Unexpected in-progress output
requires operator review. Never edit checkpoints, delete unexpected artifacts,
or regenerate hashes simply to force resume.

### Track execution (optional)

Add `-OperationalOutputRoot` to `Invoke-SsasHealthDirectBaseline`,
`Invoke-SsasHealthEstateBaseline` or any individual collector/assessment command
to record which server was involved, what ran, when it started and finished,
its progress and why it failed. Choose an access-controlled directory **outside
the evidence package**; it receives real server names and is never sealed,
exported or reported on.

```powershell
$operations = 'C:\SSAS-Operations'    # access-controlled, outside the evidence package
Invoke-SsasHealthEstateBaseline -InventoryPath .\private-input\estate.csv `
    -RunId assessment-estate-001 -PackageRoot C:\SSAS-Work\EstateReview `
    -RulesPath .\config\rules\baseline.json -OperationalOutputRoot $operations

# Follow a running or finished workflow without modifying it:
Get-SsasHealthExecutionStatus -OperationalOutputRoot $operations `
    -WorkflowId estate-assessment-estate-001

# A copy for sharing, with server names, endpoints and host replaced by aliases:
(Get-SsasHealthExecutionStatus -OperationalOutputRoot $operations `
    -WorkflowId estate-assessment-estate-001 -Shareable).Execution |
    ConvertTo-Json -Depth 100
```

Repeating the command with `-Resume` (or running it again) adds an attempt to the
same workflow and keeps the earlier attempts, so a resume shows which servers
were `Skipped` as `ResumedVerifiedSuccess` and which were re-run. `-WhatIf` makes
no live calls and writes no tracking files. Status meanings, the file layout,
crash recovery and retention are described in the
[data model](data-model.md#execution-tracking). Execution status, evidence
completeness and health triage are reported separately: a `Succeeded` step with
`Incomplete` evidence is expected when required evidence is missing.

## 7. Review and retain results

Review collection outcomes, completeness, [reports](report-guide.md), and
sanitized failures before transfer. Apply separately agreed freshness policy
when required. Preserve rejected evidence and partial state under approved
retention; resume is not a rollback.

Collectors, optional captures, and estate behavior have synthetic/mock-based
tests only. A multi-server synthetic scenario does not establish live
compatibility, throughput, capacity, cleanup recovery, or production acceptance.
See [troubleshooting](troubleshooting.md) for safe next steps.

## Representative lab pilot

**Pending owner action.** The owner must designate one on-premises SSAS host
and one Azure VM running SSAS, approve the windows/targets, name a reviewer
and stop contact, and agree on overhead limits. Use representative non-production
systems. Do not start the 17-server rollout on the strength of synthetic tests.

1. Record the candidate hash, PowerShell and SqlServer versions, and SSAS mode
   and version. Verify the authorized kit and collection dependency before
   use. Where the customer-run option is needed, repeat the synthetic workflow
   from the verified portable kit on a disconnected Windows host with only 5.1
   installed. Record whether it can produce a package that verifies offline.
2. Verify each identity has the minimum approved read permissions. Execute the
   applicable one-server command above with `-WhatIf`, using fresh package
   paths and a separate, access-controlled operational directory. Confirm it
   creates no artifacts. Only after approval repeat without `-WhatIf`: DMV,
   CIM and counters on both; ARM/Monitor on the Azure VM; SQL Agent only if
   a Database Engine target and read access are approved. Do not include
   optional XEvents without separate permissions, a cleanup test and recovery
   approval. Record `NotApplicable` with a reason for unapproved optional work.
3. Use UTC markers to compare a matched idle baseline window and the collection
   window. Record collector elapsed times, query/request counts, artifact
   sizes, and available host/server CPU and memory deltas against the agreed
   limits. Record unmeasurable values as unknown. Stop on threshold excursions,
   unexpected writes or access/privacy violations; notify the stop contact
   and record any cleanup still needed.
4. Verify each seal on the analysis host, review privacy, and rerun offline
   assessment. Record each collector's observed status and sanitized failure
   code, along with separate completeness and limited-rule triage. Required
   evidence gaps and behavioral differences from mocks are defects for review,
   not accepted successes. Retain the results in approved storage, never in
   source control. Use only synthetic reproductions for repository tests.
5. Require reviewer sign-off on both hosts, overhead, least privilege and
   offline parity. Record unresolved defects, mitigation/owner and a retest
   date before making a rollout decision. Share only aliased diagnostics.
