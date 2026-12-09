# Architecture

## Overview

SSAS Health Check exposes its capabilities as advanced functions in the
`SSAS.HealthCheck` PowerShell module. Public commands return structured objects
and provide comment-based help; script entry points wrap module functionality
without duplicating assessment logic.

Direct collection and offline import converge on the same verified evidence
package and assessment pipeline. Collection is separate from interpretation:
raw evidence establishes provenance, normalized outputs are derived data, and
reports are candidates for human review.

## Processing flow

```text
Explicitly approved targets               Compatible pre-collected evidence
            |                                          |
            v                                          v
   Allowlisted collectors                  Offline sealer / ZIP quarantine
            |                                          |
            +------------> Evidence package <----------+
                                  |
                      Paths, hashes, schemas, privacy,
                      inventory and collector outcomes
                                  |
                        Canonical evidence and
                        limited model projection
                                  |
                     Verified per-server partitions
                                  |
                      Completeness and typed data-only rules
                                  |
                      Triage, findings, recommendations
                                  |
                          JSON / CSV / HTML reports
```

The offline baseline appends minimal lifecycle records under
`logs\assessment.jsonl`. Logs and estate checkpoints are operational outputs
outside the evidence manifest; they are not signed audit trails.

## Components

| Component | Responsibility |
|---|---|
| Public functions | Collection, orchestration, import, normalization, rules, triage, and reporting |
| Private helpers | Shared validation, privacy controls, server partitioning, projections, and report generation |
| Query catalogs | Fixed DMV rowsets, performance counters, and SQL Agent query identifiers |
| Configuration | Evidence requirements, privacy allowlists, and declarative coverage rules |
| Schemas | Versioned package, manifest, raw, canonical, rule, and report contracts |
| Repository validation | Retained product tests and CI; normal development validation uses a single-server offline smoke test |

The module loads only its installed public/private PowerShell files. Policies,
catalogs, and schemas are resolved relative to the installed toolkit, never
loaded as executable code from an evidence package. Use explicit command
parameters and reviewed catalogs; illustrative assessment-profile files are
not runtime settings.

## Collection and orchestration

The one-server runner collects fixed SSAS DMV, Windows CIM, configuration/log
summaries and configured performance-counter evidence sequentially. Baseline
sampling defaults to 600 seconds at 15-second intervals **per counter**, with
counter series also collected sequentially; this is not a single synchronized
ten-minute capture. Optional SQL Agent collection needs
an explicit Database Engine target. Azure capture requires an approved AzureVM
inventory entry, matching VM resource ID, and in-memory SecureString token.
Azure collection uses bounded Azure Resource Manager REST reads rather than
Az modules, so the toolkit does not need Azure modules or a persisted login.
Bounded Deep Dive PerfMon is available through the one-server runner.

For SSAS discovery the collector issues XMLA `DISCOVER_SCHEMA_ROWSETS` to
identify supported Discover rowsets before applying the fixed allowlist.
`DBSCHEMA_TABLES` returns table metadata; it is not the discovery request.
The [direct runbook](direct-mode-runbook.md#representative-lab-pilot) lists
validation still required. Multidimensional and Tabular below compatibility
level 1200, authoritative SLA sources, and the XEL intake format remain open
decisions; this baseline does not claim support for them.

SSAS and SQL Server XEvents are separate, explicitly approved instrumentation.
They use fixed metadata-only event allowlists, unique temporary sessions,
bounded capture/output, and cleanup of only the session owned by the collector.
They are not part of the read-only baseline guarantee.

The estate runner processes inventory rows sequentially and assesses the
combined package once. It supports optional SQL Agent, Azure, and XEvents
collection, but does not expose the one-server Deep Dive PerfMon option.
Its checkpoint binds the run to input hashes, server identities, and recorded
artifact paths, sizes, and hashes.

One-server runs do not resume. Estate resume verifies recorded artifacts before
skipping successful servers or resetting partial/failed output for recollection.
An existing seal is verified before reopening collection and regenerated
afterward. Unexpected in-progress artifacts are rejected for operator review.
An exclusive file lock prevents concurrent estate writers; resume is not a
transactional rollback or a general evidence-editing mechanism.

Every public operation can optionally record hierarchical execution tracking
(workflow, server scope, action, activity, subactivity) when given
`-OperationalOutputRoot`. A parent workflow passes its execution scope to nested
calls, so a direct or estate run is one workflow with no duplicate root runs, and
package-wide steps (sealing, assessment) are not attributed to a server.

The public job interface allocates a daily per-root `JobId` and a
`JobGuid`, and stores a `job.json` snapshot under `jobs\<JobId>`. Its first
workflow journal is authoritative for job creation and state changes; replay
does not depend on the snapshot. Allocation uses an exclusive lock and a daily
counter, so the human-readable ID is unique within one operational root and
the GUID distinguishes jobs from different roots. `Get-SsasHealthJob -JobId`
reads the job and workflow history, and `-List` reads `jobs\index.jsonl`.
Use `-List -Rebuild` to reconstruct a missing index, including for jobs created
before indexing was introduced. `Invoke-SsasHealthWorkflow` creates jobs for
`BaselineAssessment` (estate collection) and `BaselineAssessment.Offline`
(sealed-package assessment). The installed definitions are validated data:
activities resolve to built-in adapters and dependencies are checked for
missing nodes and cycles. Each baseline currently delegates to one existing
command; existing entry points are unchanged. Public commands create, start,
query status/history, cooperatively stop, and resume jobs. Cancellation is
observed at a safe execution boundary rather than pre-empting a collector. A job marked
`Interrupted` requires an actual interrupted prior attempt; a successful job
requires a finished successful workflow and no unfinished mandatory nodes.
Tracking uses an append-only journal plus an atomically replaced snapshot under
a directory outside the evidence package; see the
[data model](data-model.md#execution-tracking).

## Integrity and server isolation

Import verifies the package-to-manifest commitment and every artifact's safe
relative path, size, hash, identity, schema, privacy metadata, and source outcome.
Unlisted package files are rejected outside the designated generated-output
directories. Hashes detect modification; they do not authenticate the exporter.

Canonical evidence is re-derived from verified raw inputs at consumer
boundaries. Persisted model inventory is recomputed before estate reporting.
Editing normalized files cannot legitimately change rule or report inputs.
Direct and offline synthetic fixtures are checked for semantic parity while
retaining collection-mode provenance.

Assessment partitions are bound to inventory `ServerId` and `InstanceId`.
Each server receives the same reviewed rules. Rule results, completeness,
triage, findings, and recommendations are validated against that server's
evidence; cross-server or unknown associations fail closed. Empty evidence
lists are never estate-wide wildcards.

Missing or unsuccessful required evidence yields `Incomplete` before any
Healthy decision or score. A server is `Healthy` only when its evidence is
complete and a technical (non-`EvidenceQuality`) rule was evaluated; evidence
coverage alone is `Incomplete` (`NoTechnicalRulesEvaluated`).
Findings arise only from failed declarative rules.
Recommendations are static, non-executable review guidance and do not alter
triage scores. See the [data model](data-model.md) for precise contracts.

## Operational boundaries

- Imported evidence is untrusted data and is never executed.
- Directory import verifies in place without rewriting raw evidence. ZIP import
  performs bounded extraction into quarantine; rejected packages remain isolated.
- Collection and sealing write new package artifacts; assessment writes derived
  normalized, report, and log files. Verified estate retry is the documented
  exception that can reset partial collection output.
- Cancellation is cooperative. In-flight synchronous counter queries cannot be
  interrupted by the cancellation token; Azure and XEvents calls have
  30-second request/query timeouts.
- Estate comparisons and Deep Dive statistics are descriptive. Timestamp
  associations do not correct clock skew, prove absence, or establish causality;
  sequential captures may not overlap.
- Synthetic tests do not establish live compatibility, performance capacity, or
  operational acceptance.

Use the [direct runbook](direct-mode-runbook.md),
[offline guide](offline-export-guide.md), and [safety guidance](safety.md)
for operating procedures.

## Additional analytical layers

`normalized\2.0.0\canonical-entities.json` projects verified raw evidence into
source-linked entity collections. Typed rules use only the installed field
allowlist; expressions and arbitrary scripts are forbidden. The shipped
configuration/model rules check field existence, not tuning thresholds. Empty
or unsupported collections never establish that the corresponding technical
domain has been assessed.

`Invoke-SsasHealthDiagnosticCorrelation` consumes those entities and processing
history to emit confidence-bounded overlap observations. Its clock-skew input
is an uncertainty allowance, not a measured correction, and it does not
establish blocking direction or root cause.
`Publish-SsasHealthExecutiveSummary` emits separate execution, evidence and
assessment statuses after the baseline. Both commands are explicit follow-up
steps, not automatically scheduled services.
