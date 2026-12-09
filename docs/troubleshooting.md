# Troubleshooting

## First response

Stop on integrity, privacy, schema, or identity failures. Preserve the rejected
package and sanitized status records without executing, editing, or resealing
the evidence. Correct the collection/export process at the trusted source and
produce a new package. Never modify hashes, version fields, or checkpoints to
bypass a rejection.

## Delivery and offline validation

| Symptom | Action |
|---|---|
| Toolkit checksum mismatch, missing file, or unexpected file | Do not use the delivery. Compare with the independently trusted checksum and obtain a fresh toolkit from the maintainer. |
| Unsupported package or schema version | Use a toolkit that explicitly supports the contract. Do not manually change version fields. Legacy customer-specific collector identifiers require recollection. |
| Artifact hash/size mismatch | Treat evidence as changed or damaged. Preserve it and arrange a new export from the trusted origin. |
| Unsafe path, linked file, or archive limit violation | Reject the package. Keep quarantine isolated and have the exporter correct its packaging. Do not bypass limits with manual extraction. |
| Missing privacy/outcome metadata or unknown fields | Produce a compatible, minimized export with original collector outcomes. Arbitrary SSMS exports are not valid input. |
| Invalid JSON/XML | Retain the original file and fix serialization at the source. Malformed supported formats are errors, not empty successful evidence. |
| Unknown/cross-server EvidenceId or instance mismatch | Verify inventory aliases and source associations at export. Regenerate derived outputs only from verified raw evidence, not by editing records. |

## Collection and resume

| Symptom | Action |
|---|---|
| Module/command unavailable | Confirm approved module versions and import the trusted toolkit. Live SSAS/SQL collectors need the separately approved Microsoft `SqlServer` module. |
| CIM/DMV/SQL access denied | Review approved target and least-privilege permissions. Do not grant administrator access simply to suppress a failure. |
| SSAS config/log summary is `Partial` or `Failed` | Check `collection-status.json` for the sanitized `SSASConfig` outcome, then confirm `DISCOVER_PROPERTIES` access, target file-read permissions, and the 4 MiB/16 MiB input bounds. Do not copy raw config/log files into the package to bypass a read failure. |
| Counter unavailable | Check the fixed English counter catalog against the approved Windows version/language. Unsupported paths are reported individually; remote Get-Counter uses the current identity. SSAS paths require the correct `-PerfMonInstanceName`. |
| Baseline takes much longer than ten minutes | Duration applies per counter; the baseline samples seven counters sequentially. Plan the total window using the performance-profile guide. Do not interpret waiting for Get-Counter as a hung job or restart into the same output directory. |
| Logman PerfMon capture fails | Use `-CaptureMethod Logman` only on the collector host, verify approved local Data Collector Set/counter permissions and that `logman.exe` and `relog.exe` are available. Cleanup errors block publication; have the Windows owner inspect the uniquely named set before retrying. Temporary BLG/CSV files are not package evidence. |
| Azure capture rejected | Check AzureVM platform, matching VM resource ID, explicit approval, in-memory token scope, metric window, and scoped read permissions. Never include a token in diagnostic output. |
| Existing one-server output | Choose a new approved output location. The one-server runner does not overwrite or resume a run. Preserve prior evidence. |
| Estate resume mismatch | Restore the original approved inventory/rules/run identity or start a separate run. Do not alter checkpoint hashes. |
| Unexpected in-progress estate artifacts | Preserve the tree for operator review. Do not delete unexpected files to force retry. |
| XEvents cleanup failure | Stop and involve an authorized DBA using the approved, version-specific recovery procedure. Publication is blocked; do not improvise broad DROP/KILL/restart actions. |
| Execution tracking: *Another process owns execution tracking* | Another run is writing that workflow. Wait for it to finish or use a different `RunId`; never delete the lock to force a start. |
| Execution tracking: *OperationalOutputRoot must be outside the evidence package* | Choose an access-controlled directory that is not inside, and does not contain `package.json`/`manifest.json` of, an evidence package. |
| Execution tracking: *failed to persist state* | Check free space and permissions on the operational root. Tracking stops for the run rather than being silently skipped; the original operational error, if any, is raised with it. Fix the cause and start a new attempt. |
| Execution tracking: *journal record N is corrupt* or *snapshot is ahead of the journal* | Preserve the workflow directory for review and start a new workflow (a different `RunId`, or move the directory away). Only an unterminated final record is repaired automatically. Do not edit the journal. |
| Workflow shows `Interrupted` | The process ended without recording an outcome (crash, logoff or power loss). End times stay `null`. Resume or rerun; the new attempt links to the interrupted one. |
| `execution.json` older than the journal | `Get-SsasHealthExecutionStatus` reports `SnapshotState = Stale` and still shows the current state from the journal; the next run rebuilds the snapshot. |

Cancellation is cooperative and cannot interrupt every in-flight call.
See the [direct runbook](direct-mode-runbook.md) for timeouts, bounds, and
verified partial-output retry behavior.

## Assessment and reporting

- **Incomplete triage:** compare the inventory and
  [required capabilities](data-model.md#required-capabilities) with successful
  collector outcomes. Missing, partial, failed, excluded, or unsupported required
  evidence cannot satisfy completeness.
- **Server is Incomplete although evidence is complete:** check the decision's
  `EvidenceComplete`/`TechnicalRulesEvaluated`. With reason code
  `NoTechnicalRulesEvaluated`, only evidence-quality rules ran; this is expected
  when the selected catalog has no applicable evaluated technical rule.
- **Healthy but operational concerns remain:** Healthy requires evaluated
  technical rules but covers only the rules in the catalog. Review the
  [report limitations](report-guide.md) and perform
  separately approved product-health analysis.
- **Unknown/stale freshness:** check explicit source timestamps and agreed
  policy. Filesystem times are not collection times. Freshness is separate from
  triage and does not automatically rescore it.
- **Report publication fails:** verify package integrity, normalized contracts,
  server associations, and write permissions for derived output/log folders.
  Rerun the baseline only against verified raw evidence.
- **Installation smoke test fails:** stop candidate acceptance. Record runtime,
  exact command and sanitized failure. Developer/scale suites are not needed
  for customer setup and are not shipped.

When escalating, provide the candidate identifier, runtime/tool versions,
opaque run/server aliases, sanitized failure codes, and affected operation.
Do not include credentials, tokens, target-bearing inventory, raw exceptions,
or customer evidence in public issues or source control.
