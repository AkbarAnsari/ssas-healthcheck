# Changelog

## Unreleased

- Added offline-only handover HOW-TO/package guides, explicit customer bundle
  selection, source provenance, ZIP/file checksums and fail-closed bundle tests.
  Corrected stale collector/privacy/permission documentation and documented
  public/private function boundaries. Removed the unused superseded name-only
  XML redactor; the field-allowlist privacy path remains authoritative. No new
  collector/rule behavior or live authorization is introduced.
- Added server-partitioned assessment validation: completeness, RuleResults,
  triage, findings, recommendations, and reports now verify same-server
  `ServerId`/`InstanceId` associations and canonical EvidenceIds. Cross-server
  records fail closed, and deterministic recomputation prevents one server from
  changing another server's score, confidence, or triage decision. RuleResult
  empty-evidence behavior is explicit through `EvidenceAssociation`; changed
  completeness, rule-result, finding, and recommendation contracts use 1.1.0.
- Renamed the module, commands, schemas, packaging, and examples to customer-neutral identifiers. Existing scripts must use the new names, and packages with previous collector identifiers require new collection; raw evidence must not be rewritten.

## 0.1.0 - 2026-11-26

- Added Phase 0 package contracts, safety documentation, module/test foundation, and Windows CI.
- Added offline package validation, manifest hashing, completeness checks, canonical normalization, data-only rule evaluation, conservative triage, and CSV/JSON/HTML baseline reports.
- Added canonical entity schema catalog and deterministic evidence-ID, unlisted-file, tamper, traversal, incomplete-evidence, and Azure completeness checks.
- Added synthetic on-premises and Azure VM evidence fixture generation.
- Added a direct, read-only SSAS DMV collector with rowset discovery, explicit query allowlist, catalog-scoped TMSCHEMA collection, unsupported-rowset status, raw XML and normalized JSON/CSV outputs, sensitive-field redaction, and WhatIf/Confirm support.
- Added a read-only Windows host CIM collector with an explicit property allowlist, account/network identifier omission, per-component failures, and versioned host/storage evidence outputs.
- Added fixed one-second Windows performance counter sampling and an initial sequential one-server direct runner.
- Added optional SQL Agent job, schedule, and latest-outcome collection through fixed read-only `msdb` queries; job step commands, history messages, and owner identities are excluded.
- Added bounded ZIP archive staging into quarantine, with path/link/collision checks, expansion limits, hash-verified package validation, and rejected-archive status records.
- Tightened offline import to reject unlisted package files outside approved generated-output directories; expanded manifest-association, inventory-contract, archive-boundary, and reparse-point tests.
- Added explicit collector timestamp provenance, separate filesystem modification times, and a caller-threshold evidence freshness report independent of triage.
- Validated known raw host, storage, PerfMon, SQL Agent, DMV status, and direct-run artifacts against versioned schemas; excluded evidence now requires a reason and cannot satisfy completeness.
- Added sequential estate baseline orchestration with schema-validated checkpoints, exclusive run locking, artifact hash verification, and safe resume/retry behavior.
- Added descriptive multi-server comparison reports for verified host and model metrics, including completeness, missing-value accounting, manifest-linked provenance, schema validation, escaped HTML, and formula-safe CSV output.
- Added schema-validated, EvidenceId-linked findings and human-review recommendations for failed declarative rules, with escaped HTML and formula-safe CSV registers; recommendation text is never executed.
- Added explicitly approved, bounded Deep Dive Windows PerfMon time-series collection with UTC timestamps, cooperative cancellation, unique capture ownership, output limits, atomic publication, strict schema validation, and manifest verification.
- Added explicitly approved Azure VM and Azure Monitor collection through fixed read-only ARM GET endpoints, inventory-bound resource identity, in-memory token handling, bounded requests and metrics windows, strict schemas, provenance checks, and synthetic-only mocks. Estate collection now validates every AzureVM resource ID, passes the token only to AzureVM rows, propagates cancellation, and checkpoints cancelled partial artifacts for safe resume. Monitoring-pack generation remains pending its exact output format.
- Added offline descriptive analysis for verified Deep Dive PerfMon captures, with strict report schema, source provenance, same-server/same-run non-causal references, explicit missingness and statistics, and redacted JSON/CSV/HTML output.
- Added explicitly approved, bounded metadata-only SSAS and SQL Server XEvents capture using temporary ring-buffer sessions, fixed event allowlists, cooperative cancellation, unique ownership, finally-based cleanup, strict schemas, and synthetic-only mocks. Monitoring-pack generation remains pending the exact requested output format.
- Added a synthetic 17-server estate test covering isolated collection failure, tamper rejection before retry, verified package import, and repeat resume without recollecting successful servers. No live targets or performance benchmarks were used.
- Added descriptive, non-causal XEvents timestamp associations to Deep Dive PerfMon JSON reports, with verified provenance and explicit capture-loss indicators.
- Added minimal schema-defined baseline JSONL logging, nonblank canonical ID constraints, an example YAML profile, focused Phase 0 tests, and a local credential-pattern check in Windows CI.
