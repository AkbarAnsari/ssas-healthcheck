# Architecture and implementation plan

## Current delivery plan

1. Establish package, inventory, evidence, and canonical contracts; document threat boundaries and add test/CI foundations.
2. Deliver a synthetic two-server offline pilot: create/verify manifests, check completeness, normalize, apply reviewed data-only rules, determine conservative triage, and render reports.
3. Implement approved live collectors and their mocks/safety tests.
4. Extend diagnostics with offline, descriptive Deep Dive PerfMon summaries, explicitly approved bounded metadata-only XEvents collection, and non-causal timestamp associations.
5. Add advanced analysis, report pack, estate-scale behavior, and release handoff.

Direct collection currently supports SSAS DMV rowsets, Windows host CIM evidence, a one-second Windows performance counter snapshot, optional bounded Deep Dive PerfMon time-series capture, optional SQL Agent metadata from fixed read-only `msdb` queries, opt-in Azure VM/Monitor evidence, and explicitly approved SSAS and SQL Server XEvents. XEvents use fixed event allowlists, temporary ring buffers, bounded duration and output, metadata-only persisted fields, cooperative cancellation, unique session ownership, and explicit cleanup failure reporting. Azure capture uses fixed ARM GET endpoints, a seven-metric allowlist, a resource ID that must match the AzureVM inventory row, explicit approval, and an in-memory SecureString token. Azure VM and metric artifacts have strict schemas and are cross-checked against package provenance during import. Both one-server and estate runners support Azure capture; estate collection selects only AzureVM rows, validates every resource ID and the metrics window before starting, and never writes the token to package or resume state. ZIP archive import stages package contents in quarantine and verifies them before returning a package path. The sequential one-server runner requires explicit targets to enable SQL Agent or XEvents. The estate runner processes inventory rows sequentially through the baseline collector set, records server-level checkpoints, and creates one final manifest and assessment.

## Data flow

```text
Customer-approved read-only exports
          |
          v
EvidencePack (raw files unchanged) --> manifest.json (relative path + SHA-256)
          |
          v
Offline package validation --> completeness (incomplete cannot be Healthy)
          |
          v
Verified raw evidence --> canonical evidence 1.0.0 --> explicit server partitions --> server-bound rules --> findings/recommendations --> triage
          |
          v
CSV / JSON / HTML reports (Deep Dive also verifies raw captures)
```

## Repository layout

- `src/SSAS.HealthCheck/Public/` contains the module's collector, orchestration, ingestion, normalization, rule, triage, and reporting entry points; `Private/` contains shared implementation, including correlation.
- `queries/`, `profiles/`, and `config/` hold reviewed query catalogs, an illustrative YAML profile, inventory templates, and declarative rule data. Neither example profile is currently loaded by the runtime.
- `schemas/` holds versioned package, canonical, rule, raw-evidence, and report contracts. `tests/` contains unit, safety, contract, and synthetic golden-evidence tests alongside existing integration tests.
- `docs/`, `tools/`, and `.github/workflows/` hold operational guidance, local checks, and Windows CI.

The logical package layout is `package.json`, `manifest.json`, `inventory.csv`, `runs/<RunId>/<ServerId>/`, `normalized/<SchemaVersion>/`, `reports/`, and `logs/`. Baseline orchestration appends minimal JSONL records under `logs/`; these are operational output excluded from the evidence manifest. The JSONL records have no free-text, paths, credentials, exception details, or raw payloads.

The direct runner invokes the approved SSAS, Windows host, and Windows performance counter collectors for one explicit server, optionally adds bounded Deep Dive PerfMon capture when explicitly approved, optionally invokes SQL Agent against a separately specified SQL Server instance, and optionally reads Azure VM/Monitor evidence for an inventory-matched AzureVM. Azure requests use per-call timeouts and cancellation checks between requests; the token is not written to evidence, manifests, status, or errors. The estate runner applies the baseline collector sequence to each inventory row and assesses the combined evidence once. With Azure approval, it passes the token only to AzureVM rows and propagates cancellation between servers; a cancelled in-progress server is checkpointed with its verified artifact snapshot so resume can safely reset it. Its `logs/estate-state.json` checkpoint records input hashes, per-server states, and artifact snapshots; it is operational metadata excluded from the evidence manifest. Resume requires unchanged RunId, inventory, rules, and server set. Successful server artifacts are skipped only after path, size, and hash verification. Partial or failed server trees are retried only after their snapshots verify; before retry, the existing manifest commitment is verified and removed, then the manifest is regenerated after collection. Unrecognized artifacts from an interrupted in-progress server are rejected rather than overwritten. An exclusive file lock prevents concurrent writers.

For multi-server packages, report publication adds a descriptive estate comparison derived from schema-validated canonical evidence, completeness, model inventory, and triage outputs. Canonical payloads and provenance are rechecked against manifest-verified raw files at each consumer boundary; the model inventory is recomputed from that canonical source before use. Source EvidenceIds and SHA-256 values must match the verified manifest, and each server-associated artifact must match its inventory server and instance alias. Direct and offline synthetic fixtures must produce equivalent semantic canonical records after collection-mode provenance is excluded. The report marks unavailable measurements as null and does not introduce thresholds, health conclusions, or recommendations. Single-server report behavior is unchanged.

Failed declarative rules generate evidence-linked findings and static recommendation text from the reviewed rule catalog. Rule operators remain a fixed allowlist; additional rule text is validated as string data, HTML-encoded in reports, protected against formula execution in CSV, and never interpreted as a command. Recommendations require human review and do not alter triage scores.

Assessment consumers verify an explicit partition for every inventory server before evaluating rules. Completeness, RuleResults, triage, findings, and recommendations carry server identity and are deterministically checked against that partition's successful evidence and inventory instance alias. Rule results must contain the same reviewed rule set for every server. A cross-server EvidenceId, instance mismatch, missing server association, or changed downstream score fails closed before report publication. Scores, confidence, findings, and triage for one server are derived only from that server's verified partition.

An empty RuleResult `EvidenceIds` array is server-bound only when `EvidenceAssociation` is explicitly `ServerBoundMissingEvidence`, the referenced server is incomplete, and the rule did not pass. Legacy results without this explicit association or without `ServerId` are rejected, not interpreted as estate-wide findings. Completeness and evidence quality are verified before scores, confidence, Healthy decisions, or publishable triage.

Offline import validates the package-to-manifest commitment, every listed artifact association/hash/size, and rejects unlisted package files other than package metadata and generated `normalized/`, `reports/`, and `logs/` outputs. ZIP import performs bounded preflight and extraction into a unique quarantine folder; the package verifier receives only the extracted package subdirectory. A verified result remains quarantined until the operator explicitly processes its returned `PackageRoot`.

## Boundaries

- Offline assessment processes an extracted verified directory; ZIP import first stages and verifies it in quarantine. Neither path executes imported content.
- Evidence inputs are treated as untrusted data and never executed.
- The package import path is validated, and every artifact hash/size is checked before normalization.
- The report is a candidate assessment for CSA review, not certification or remediation.
- Direct collection is limited to the implemented SSAS DMV, Windows host, baseline PerfMon, bounded Deep Dive PerfMon, optional SQL Agent, opt-in Azure VM/Monitor, and explicitly approved SSAS/SQL Server XEvents collectors plus the single-server and sequential estate runners. Deep Dive sampling is synchronous and cooperative cancellation cannot interrupt a running `Get-Counter` call. Azure REST requests are read-only, individually bounded to 30 seconds, and an in-flight request is not interrupted by the cancellation token. XEvents use fixed metadata-only event allowlists, 1 MiB in-memory targets, a five-minute capture cap, 30-second query timeouts, and finally-based cleanup of only the unique session created by that collector; in-flight calls are not interrupted by cancellation. Estate checkpoints do not make a run transactional: an interrupted in-progress server tree with unexpected output requires operator review.
- Deep Dive reports are computed offline from manifest-verified raw captures. They expose descriptive statistics, same-server/same-run references, and XEvents counts in inclusive PerfMon windows. These associations do not compensate for clock skew, prove absence when captures are missing or partial, infer thresholds, diagnose health, or imply causality. Sequential direct collection may produce non-overlapping windows.

## ADRs

- [ADR-0001: Module-first PowerShell interface](adr/0001-module-first-interface.md)
- [ADR-0002: Extracted evidence directories only](adr/0002-extracted-evidence-only.md)
- [ADR-0003: Versioned generic canonical evidence](adr/0003-canonical-evidence-v1.md)
- [ADR-0004: Minimal structured assessment logging](adr/0004-assessment-logging.md)
- [ADR-0005: Evidence capabilities and collection status](adr/0005-evidence-contract-and-status.md)
- [ADR-0006: Canonical data integrity and parity](adr/0006-canonical-data-integrity-and-parity.md)
- [ADR-0007: Server-isolated assessment](adr/0007-server-isolated-assessment.md)
