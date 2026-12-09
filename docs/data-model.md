# Evidence and canonical data model

## Package, manifest, and identity

`package.json` schema `1.0.0` declares the run and collection mode and commits
to `manifest.json` through `ManifestSha256`. Manifest schema `1.1.0` lists each
artifact's safe package-relative `/` path, size, SHA-256, EvidenceId, server
association, status, privacy metadata, and collection provenance.
This hash chain detects modification; it is not a digital signature and does
not authenticate an exporter or its claims.

Direct estate runs may also contain `AssessmentContextSha256`, a deterministic
fingerprint of optional operator-only assessment context. Raw owner, SLA,
criticality, timezone, mode, and processing-window values are not copied into
the evidence package or reports. The hash is repeated in the operational
estate checkpoint to reject context drift on resume. Supply the original
external inventory as `AssessmentContextPath` for standalone assessment/report
generation. Only the verified Tier-1 modifier affects triage; it is not an SLA
rule. Raw values remain private operator input. Offline packages without
operator context may omit the field.

`EvidenceId` is deterministic from the artifact's relative path and SHA-256;
changing either changes its identity. Each import verifies the package
commitment and listed files before parsing without rewriting raw evidence.

`CollectionMode` is inherited from package metadata (`Direct` or `OfflineExport`)
when the manifest is created. An explicitly supplied mode must match.
For DMV XML, `SourceCommandId` identifies the reviewed rowset query.
Catalog-scoped Tabular artifacts use opaque `catalog-####` directory aliases,
not database names. Aliases are local to the run/package, not a cross-run
identity registry.

## Collection status and eligibility

| Artifact status | Meaning |
|---|---|
| `Succeeded` | Completed collection with valid output and matching source outcomes |
| `Partial` | Incomplete collector or source result |
| `Failed` | Unusable source or failed collection |
| `NotApplicable` | Supported non-applicability with a recorded `StatusReason` |
| `Excluded` | Explicit scope exclusion with an `ExclusionReason` |

Conservative status precedence is `Failed > Partial > Excluded >
NotApplicable > Succeeded`. Contradictory claims and missing/malformed required
outcome metadata cannot establish success. `Missing` is a computed completeness
outcome, not an artifact status.

Host and DMV payloads are checked against `host\collector-status.json` and
`ssas\dmv\collector-status.json`. DMV XML also needs a matching rowset outcome
and SHA-256. These source outcome documents retain their Direct collection
provenance when transported in an OfflineExport package; transport does not
reclassify or authenticate the original collection.

Rules consume only successful verified evidence. Excluded, unsupported,
partial, failed, or absent required sources cannot satisfy completeness.

## Required capabilities

The data-only policy in
[evidence-requirements.json](../config/evidence-requirements.json) applies
equally to direct and offline evidence. Its only operators are `All` and `Any`.

| Capability | Required source | Applies to |
|---|---|---|
| `ssas/dmv` | Both `DBSCHEMA_CATALOGS` and `DISCOVER_PROPERTIES` rowsets | All servers |
| `ssas/model` | At least one approved `TMSCHEMA_MODEL`, `TMSCHEMA_TABLES`, or `TMSCHEMA_PARTITIONS` rowset | All servers |
| `host` | Both `host/host-config.json` and `host/storage-config.json` | OnPremises and AzureVM |
| `azure` | Both `azure/vm-inventory.json` and `azure/monitor-metrics.json`; optional `azure/disks.json`, `azure/network.json`, and `azure/extensions.json` | AzureVM servers |

The three Azure depth artifacts are written by current direct captures. They are
optional in completeness so previously sealed packages remain compatible; if a
depth artifact is present but unsuccessful, the Azure capability is incomplete.
Their strict schemas are the field allowlists: disk names/IDs, NIC and subnet
IDs, tags, IP addresses, extension names/settings, and raw response messages are
not permitted.

`ssas/model` is a compatibility capability identifier, not a raw artifact
folder. Model evidence consists of approved TMSCHEMA rowsets under `ssas\dmv`;
do not manufacture `ssas\model` files.

Completeness is computed per server from successful, verified sources.
The baseline policy defines no optional NotApplicable/Excluded capability
waivers. Unsatisfied required capabilities yield `Incomplete` before triage,
with no score and never Healthy.

Completeness schema `1.2.0` adds the `ssas/model` readiness details: normalized
`ServerMode`, observed `CompatibilityLevels`, and optional `ReasonCode`/`Reason`.
Multidimensional models and Tabular models below compatibility level 1200 are
reported as `NotApplicable`, but remain unsatisfied required capabilities and
therefore keep the server `Incomplete`. Unknown values are not synthesized.
ASSL/TOM/ADOMD collection for these models remains deferred pending an owner
decision.

## Privacy and inventories

Privacy policy `1.2.0` and per-field rowset allowlists under
`config\privacy` define retained fields, their justifications, and report/log
permissions. DMV queries request only approved columns; unused rowsets are
excluded and properties are filtered to reviewed names. Responses are
structurally minimized in memory before persistence.

Optional `ssas/config/config-summary.json` is checked against its own raw
schema and the SSAS configuration settings allowlist in the privacy policy.
It contains only allowlisted numeric settings, generic directory-role aliases,
and bounded error/warning/timestamp counts. Raw configuration paths, unlisted
settings, and log messages are not retained. The artifact does not satisfy or
change any required completeness capability.

Direct collectors remove unexpected fields. Offline import rejects unknown
rowsets, fields, evidence paths, missing privacy provenance, or detected
sensitive content. These controls do not guarantee recognition of every secret;
human export review remains required.

The package inventory has exactly `ServerId`, opaque `InstanceId`, and
`Platform`. Operators must assign non-identifying opaque `ServerId`/`RunId`
values. When supplied with a separate source inventory, the offline sealer
writes an aliased package copy without modifying the source CSV; raw artifacts
must already match the aliases. An existing package-root inventory must already
be sanitized and is not rewritten.
See the [privacy model](security/evidence-privacy-model.md).

## Canonical evidence and model projection

`normalized\1.0.0\canonical-evidence.json` schema `1.0.0` retains source
EvidenceIds, SHA-256 values, status, server ownership, and collection provenance.
JSON and CSV payloads are parsed. XML parsing disables DTD/external entity
resolution. Other formats are indexed as metadata only.

Canonical outputs are not independent sources of truth. Consumers reverify the
package, compare canonical provenance with the manifest, and re-derive payloads
from verified raw artifacts. Server-associated records must match both manifest
and inventory identity. Run-level artifacts may have no server association.
Direct and offline fixtures must have equivalent semantic evidence after
collection-mode metadata is excluded.

`model-inventory.json` is a limited derived projection of catalog-scoped
`TMSCHEMA_MODEL`, `TMSCHEMA_TABLES`, `TMSCHEMA_MEASURES`, `TMSCHEMA_PARTITIONS`,
and `TMSCHEMA_RELATIONSHIPS` XML. It retains stable entity identifiers, selected
approved metadata, and source EvidenceIds, not expressions, queries,
descriptions, or unreviewed columns. Enum-like values remain as returned.
The model projection includes `CompatibilityLevel` only when the reviewed
`TMSCHEMA_MODEL` rowset supplies a valid non-negative integer; otherwise it
remains null.

Missing optional rowsets produce empty entity arrays; malformed present rows
fail normalization. Estate reports recompute the model projection from verified
canonical evidence and reject edited projections. The separate canonical
entity schema v2 defines source-linked analytical collections. The normalizer
writes `normalized\2.0.0\canonical-entities.json`, with `Server`, `Platform`,
`Instance`, `DatabaseEntitySet`, `Model`, `Configuration`, `Processing`,
`SessionEntitySet`, `CommandEntitySet`, `LockAndWait`, `PerformanceSample`,
`AzureMetric`, `XEvent`, `SqlAgentExecution`, `Finding` and `Recommendation`.
An empty collection means there is no supported projection from the available
source; it is not successful collection. Findings and recommendations are
produced separately by assessment and their v2 entity collections may be empty.
Do not treat schema coverage as proof of live collector coverage.

## Server-isolated assessment contracts

Each assessment partition is bound to the inventory `ServerId`/`InstanceId`.
Each server receives the same reviewed RuleId set. Rule results must match that
partition's observed values, pass state, reason, and successful EvidenceIds.
Unknown, duplicate, mixed-instance, or cross-server associations are rejected.

`EvidenceAssociation` has two meanings:

- `VerifiedSameServerEvidence`: a nonempty EvidenceId set exactly matching the
  successful canonical evidence for that server.
- `ServerBoundMissingEvidence`: an empty EvidenceId set only for an explicitly
  bound, incomplete server with no successful evidence and a failed condition.
  Empty lists are never wildcards.

Legacy rule results without `ServerId` or the explicit association field are
rejected rather than silently migrated. Completeness and triage are
deterministically recomputed at consumer boundaries. Findings and recommendations
must trace to a failed rule in the same partition. One server's evidence cannot
change another server's score, confidence, findings, or triage.

The normalized directory remains `1.0.0`, but its documents have individual
contract versions:

| Document | Schema version |
|---|---|
| Canonical evidence, model inventory, processing history | `1.0.0` |
| Completeness | `1.2.0` |
| Triage | `1.3.0` |
| Current rule results, findings, recommendations | `2.0.0` (schemas also accept selected legacy versions) |
| Canonical entity set in `normalized\2.0.0` | `2.0.0` |

Do not equate directory and document versions or edit version fields to bypass
rejection. Versioned JSON Schemas are under `schemas`; breaking contract changes
require an appropriate major version and compatibility/migration tests.

## Derived reports and freshness

Findings contain one review-required item per failed declarative rule.
Recommendations provide one-to-one static, non-executable review guidance.
Both preserve rule/server/evidence provenance and stable run-scoped identifiers.
When no rules fail, both documents contain valid empty arrays.

Multi-server comparison reports preserve missing measurements as `null`,
count missing values, and retain source provenance. Deep Dive summaries
preserve counter statistics, expected/successful/missing rounds, source hashes,
and UTC windows. Same-server/same-run references and XEvents timestamp counts
are descriptive, not causal. Reports escape HTML and protect formula-like CSV
text. See [report interpretation](report-guide.md).

For recognized raw JSON collectors, collection time comes only from an explicit
timestamp with a valid UTC marker or numeric offset. The manifest preserves
the source field and timezone/offset separately from `FileLastWriteTimeUtc`;
filesystem modification time is not collection time.

`Test-SsasHealthEvidenceFreshness` writes separate JSON/CSV reports using
caller-supplied maximum age and allowed skew. Missing/legacy timestamps are
`Unknown`. Freshness does not modify completeness, triage, or scores.

Optional SSAS DMV captures at `runs/<run>/<server>/deepdive/dmv-snapshots-<guid>.json`
retain UTC capture bounds and round timestamps. The manifest uses `EndedAtUtc`
for freshness. Each round preserves rowset outcome, reason codes, and the
observation time when known. `canonical-evidence.json` replaces its raw
`Samples` array with `Payload.Snapshots`, each tied to one verified `EvidenceId`
and the same run, server, instance, and capture. A nullable `ParentCaptureId`
links a capture to Deep Dive orchestration. Identifier aliases rotate per
capture; session SPIDs and other SPIDs are kept separate. This is a snapshot
series, not a cross-source timeline or a baseline completeness input.

## Operational logging

`logs\assessment.jsonl` contains one versioned lifecycle record per line for
offline baseline start and completion/failure. Records use UTC timestamps,
opaque run IDs, and fixed event/status fields; they exclude exception details,
input paths, credentials, and raw payloads. Logging failures are surfaced.
Collector status files and estate checkpoints are separate. Logs are
operational output, not raw evidence or a signed audit trail.

## Execution tracking

Execution tracking answers *which server, which operation, when, how far, and
why it failed*. It is optional and enabled by passing `-OperationalOutputRoot`
to any public operation. It is a separate record from, and never replaces:

- **Execution status**: whether each step ran to completion (this section).
- **Evidence completeness**: whether the required evidence exists
  (`normalized\1.0.0\completeness.json`).
- **Health triage**: the candidate classification derived from completeness
  and rules (`triage.json`).

A run can be `Succeeded` while evidence is `Incomplete`; the tracking record
shows the three values separately (`Status`, `EvidenceCompleteness`,
`HealthTriage`).

### Files and location

The operational output root is an explicitly configured, access-controlled
directory **outside every evidence package**. Tracking refuses a root that is, or
sits inside, a package, or that contains `package.json`/`manifest.json`. The tool
protects directories it creates (current user, Administrators and SYSTEM on
Windows); on other platforms the operator must apply equivalent permissions. It
never places tracking files in a package, manifest, report, customer-transfer
export or toolkit distribution. The files contain real server names for local
troubleshooting.

```text
<operational root>\<workflow id>\
    execution.json            current hierarchical state (schemas\raw\execution.schema.json)
    execution-events.jsonl    append-only ordered journal (schemas\raw\execution-event.schema.json)
    execution.lock            exclusive writer ownership, released when the process ends
```

Workflow IDs are `estate-<RunId>`, `direct-<RunId>`, `offline-<RunId>` or, for a
directly invoked single operation, `op-<random>`. Repeating a workflow ID appends
an attempt to the same directory.

### Hierarchy

```text
Workflow
├── Server scope                  one per inventory server (Pending until it starts)
│   ├── Action  Collect evidence
│   │   ├── Activity  SSAS DMV collection
│   │   │   ├── Subactivity  Discover supported rowsets
│   │   │   └── Subactivity  Collect rowset <name> (one per approved rowset)
│   │   ├── Activity  Windows host collection / Performance counter collection
│   │   └── Activity  Record collection status
│   └── Action  Verify collected artifacts            (estate only)
├── Action  Seal and verify evidence package          (package-wide: no server)
└── Action  Assess combined package                   (package-wide: no server)
    ├── Activity  Verify package and manifest
    ├── Activity  Check evidence completeness
    ├── Activity  Normalize evidence
    ├── Activity  Evaluate rules and determine triage
    │   └── Subactivity  Evaluate rules / Determine triage / Build findings
    ├── Activity  Generate reports
    └── Activity  Validate generated outputs
```

Package-wide steps never carry a `ServerId` or `Target`. Nodes appear in the actual
execution order (`Ordinal`). A nested call that would exceed the five levels is
accounted for by its enclosing subactivity.

### Node contents

Every node has `SchemaVersion`, `WorkflowId`, `AttemptId`, `NodeId`,
`ParentNodeId`, `NodeType`, a stable `OperationCode`, a readable `ActivityName`,
`RunId`, `ServerId`, `InstanceId` (an opaque `instance-NNNN` alias), `ExecutionHost`,
`Target` (`HostName`, `SsasInstance`, `SqlInstance`), UTC `StartedAtUtc`,
`EndedAtUtc` and `LastUpdatedAtUtc`, `DurationMs`, `Status`, `Mandatory`,
`AggregationMode`, `Progress`, `Failure`, `StatusReasonCode`, `Association`,
`EvidenceCompleteness`, `HealthTriage` and `Children`. Unknown values are `null`;
nothing is estimated. `ExecutionHost` (where the toolkit runs) is recorded
separately from `Target` (what it connects to). Durations use a monotonic timer; a
running node shows elapsed time so far. A target value that is not shaped like a
host or instance name is recorded as `null` rather than partially logged.

`Progress` is `Completed`, `Total`, `Unit` and `Percent`. When the total is unknown,
`Total` and `Percent` are `null`. `Percent` is only the share of units processed:
100% means processing finished, never that it succeeded.

`Failure` holds a sanitized `Category`, `ReasonCode`, a fixed `Explanation` and the
exception type name. Exception messages, paths, query text, connection strings,
credentials and raw evidence are never recorded.

### Status meanings and transitions

| Status | Meaning |
|---|---|
| `Pending` | Registered, not started (for example a later estate server). |
| `Running` | Started and not finished. |
| `Succeeded` | Completed; every relevant child succeeded. |
| `Partial` | Completed with partial results or an optional/independent child failure. |
| `Failed` | Completed unsuccessfully; `Failure` explains why. |
| `Cancelled` | Cancellation was observed; unrun work is `Cancelled` with `CancellationRequested`. |
| `Skipped` | Deliberately not run (`StatusReasonCode`, for example `ResumedVerifiedSuccess`, `NotApproved`). |
| `NotApplicable` | Not relevant (for example `RowsetNotAdvertised`). |
| `Interrupted` | The process ended without recording an outcome; end time and duration stay `null`. |

Valid transitions: `Pending` → `Running`, `Skipped`, `NotApplicable`, `Cancelled`,
`Interrupted`; `Running` → `Succeeded`, `Partial`, `Failed`, `Cancelled`, `Skipped`,
`NotApplicable`, `Interrupted`. Terminal states never change.

Parent status is derived deterministically from children: any unfinished child
keeps the parent `Running`; `Skipped`/`NotApplicable` children are neutral (a
mandatory child skipped for a reason other than `ResumedVerifiedSuccess`,
`NotApproved`, `NotConfigured` or `NotRequired` counts as `Partial`); `Interrupted`
and then `Cancelled` children win; for a sequential parent a mandatory failure is
`Failed`; otherwise all-failed is `Failed` and any failed/partial child is `Partial`.
A mandatory child failure therefore never yields a successful parent, and an
optional capture that is not approved is `Skipped`, not a failure. A node closed by
an error takes that error's status (`Failed` or `Cancelled`); unfinished
descendants are closed with the same outcome.

### Output example

```json
{
  "SchemaVersion": "1.0.0",
  "WorkflowId": "estate-assessment-estate-001",
  "WorkflowType": "Estate",
  "ExecutionHost": "OPS-HOST-01",
  "LastEventSequence": 61,
  "Status": "Partial",
  "Attempts": [{
    "AttemptNumber": 1, "Reason": "Initial", "Status": "Partial", "Detail": "Complete",
    "Root": {
      "NodeType": "Workflow", "OperationCode": "Workflow.Estate", "Status": "Partial",
      "Children": [{
        "NodeType": "ServerScope", "ServerId": "SRV-02", "InstanceId": "instance-0002",
        "Target": { "HostName": "ssas-02.example.invalid", "SsasInstance": "ssas-02.example.invalid\\TABULAR", "SqlInstance": null },
        "Status": "Partial", "DurationMs": 4210,
        "Children": [{
          "NodeType": "Action", "OperationCode": "Collect.Evidence", "Status": "Partial",
          "Children": [{
            "NodeType": "Activity", "OperationCode": "Collect.SsasDmv", "Status": "Failed",
            "Failure": {
              "Category": "Connectivity", "ReasonCode": "RemoteOperationFailed",
              "Explanation": "A call to the target system failed.",
              "ExceptionType": "System.Management.Automation.RuntimeException"
            }
          }]
        }]
      }]
    }
  }]
}
```

The journal line for the same failure is a single compact record such as
`{"SchemaVersion":"1.0.0","Sequence":42,"TimestampUtc":"...","WorkflowId":"...","AttemptId":"at-...","EventType":"NodeEnded","NodeId":"n-00009","Data":{"Status":"Failed",...}}`.

### Journal, snapshot and recovery

The journal is authoritative. Every lifecycle change and bounded progress update is
appended with a contiguous `Sequence` and the `WorkflowId`/`AttemptId`/`NodeId`
correlation IDs, then `execution.json` is replaced atomically (temporary file and
move). Snapshots are written immediately at workflow, server and action
boundaries and otherwise at most once per second; progress events are throttled
the same way, and schema validation of intermediate snapshots runs at most every
30 seconds and always at attempt start and end. So `execution.json` may lag the
journal by at most the throttle interval, and its `LastEventSequence` says where.

On the next start the tool recovers before writing anything:

- An unterminated final journal record is moved to
  `execution-events.discarded-<sequence>.bin` and recorded as
  `JournalTailDiscarded`; any other corruption (bad JSON, a gap in `Sequence`,
  a wrong workflow ID, an impossible transition) throws and the journal is never
  appended to.
- A missing, invalid or stale `execution.json` is rebuilt from the journal and
  recorded as `SnapshotRebuilt`; a snapshot *ahead* of the journal throws.
- An earlier attempt with no recorded end is marked `Interrupted`
  (`AttemptInterrupted`); its nodes keep `null` end times.
- Each run starts a new attempt (`Initial`, `Resume` with `-Resume`, otherwise
  `Retry`). Earlier attempts stay in the snapshot with workflow, server and action
  nodes only; the full detail remains in the journal. A server node in a resumed
  attempt links to the same server in the previous attempt through `Association`.

A second writer on the same workflow fails with *Another process owns execution
tracking*. A tracking write failure is raised explicitly and faults the tracker for
the rest of the run; if the operation also failed, both failures are raised together
(`AggregateException`) with the original first. Tracking is never silently dropped.

`Get-SsasHealthExecutionStatus -OperationalOutputRoot <root> -WorkflowId <id>`
reads and verifies a workflow without modifying it. Without a live owner an
unfinished attempt is shown as `Interrupted`. `-Shareable` replaces server IDs,
targets and the execution host with opaque aliases for diagnostics that leave the
operator's host.

### Retention

Keep execution files only as long as the assessment needs them, under the same
access control as the private operator inventory. Memory use is bounded by the
current attempt's nodes plus compacted earlier attempts; the journal grows with
events, so archive or remove completed workflow directories under the agreed
retention schedule. Do not delete a directory while a run is active.
