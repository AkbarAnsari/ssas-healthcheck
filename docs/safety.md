# Safety and threat model

## Assets and threats

- Evidence files and reports may expose topology, configuration, workload patterns, or personally identifiable identifiers.
- Package paths and documents are untrusted; malformed JSON/XML, path traversal, hash substitution, duplicate IDs, and unsafe rule expressions are considered.
- A future live collector could cause production impact if it mutates services, starts jobs, runs processing, or leaves temporary instrumentation active.

## Controls in this release

- Directory import reads existing files in place. ZIP import performs path, link, collision, and expansion-limit checks before extracting regular files into a unique quarantine directory, then invokes only the package verifier; it never executes imported files.
- Failed ZIP packages remain isolated in quarantine with a sidecar status record. Archive extraction limits cap entries, individual and total expanded sizes, and compression ratio.
- Manifest paths must be relative and remain inside the package root; package-to-manifest hash, artifact sizes, and SHA-256 values are checked. The hash chain is not a digital signature.
- Known raw artifacts are validated against versioned schemas during import. Recognized explicit collection timestamps are retained separately from file modification time; freshness requires caller-supplied thresholds, and absent or invalid evidence is never inferred to be current.
- Privacy policy `1.1.0` and per-field rowset allowlists under `config/privacy/` govern collector output and offline verification. SSAS queries request only approved columns, and unused rowsets are excluded. Direct DMV collection removes unknown fields before writing; offline packages with unknown fields, unsupported evidence paths, missing privacy provenance, or detected sensitive content are rejected. See [the evidence privacy model](security/evidence-privacy-model.md).
- Catalog-scoped SSAS artifacts use opaque `catalog-####` path aliases. Package inventories contain only the allowlisted `ServerId`, `InstanceId`, and `Platform` fields; offline sealing aliases source instance values in the package copy and does not modify the source inventory.
- Raw evidence and source inventory are treated as immutable inputs after collection. Manifest creation, import, normalization, and reporting verify or derive from them without rewriting their contents; SHA-256 commitments detect changes but do not prevent them.
- XML resolution is disabled during normalization.
- Rule operators are allowlisted; `Fix` and `Expression` properties are rejected. No expression evaluator exists.
- Missing required evidence forces `Incomplete`, never `Healthy`.
- Excluded evidence requires a reason and cannot satisfy completeness. Freshness output is separate from triage and health status.
- Baseline reports require normalized records; the Deep Dive report additionally reads only manifest-verified raw captures.
- The project has no assessment-time module dependencies and no adapted Microsoft assets.

## Operational requirements

- Live use remains blocked pending independent review and customer authorization. Use customer-approved, least-privilege identities only for separately approved targets/windows; offline package preparation is not approval.
- Keep raw evidence immutable and restrict access to packages/reports.
- Never store secrets in config, logs, manifests, test fixtures, CI variables, or reports.
- Baseline assessment JSONL records contain only a UTC timestamp, non-secret run ID, and allowlisted lifecycle event/status. They exclude exception messages, paths, credentials, and raw evidence; failures to write the log are surfaced. Other operational status files remain separate.
- The CI sensitive-data check scans repository text for selected credential formats without printing matched values. It cannot detect every secret or customer identifier and does not replace review or managed secret scanning.
- Baseline collection must not run processing, remediation, service restarts, cache clearing, SQL Agent changes, or model changes. Explicitly approved XEvents use temporary instrumentation and are not a read-only operation.
- Deep Dive PerfMon capture requires the explicit `-ApproveDeepDivePerfMon` opt-in and `ShouldProcess`, uses only reviewed counters, caps duration at five minutes and serialized output at 8 MiB, records a unique CaptureId, and validates a temporary file before atomically publishing it. Cancellation is checked between synchronous counter reads and interval waits; it cannot interrupt a running `Get-Counter` call. Temporary files are removed in `finally`.
- SSAS and SQL Server XEvents require `-ApproveXEventCapture` and `ShouldProcess`, use fixed event allowlists and temporary 1 MiB ring buffers, and cap capture at five minutes. They persist only SSAS event names/timestamps or SQL wait metadata/timestamps; raw target responses are parsed in memory and never written. Each collector uses a unique session identifier and removes only the session it created in `finally`; cleanup failures are surfaced and prevent artifact publication. Cancellation is checked during the capture wait, while an in-flight XMLA/SQL request has a 30-second query timeout and cannot be interrupted by the cancellation token. XEvent evidence is schema-validated and capped at 1 MiB.
- Deep Dive analysis is offline and reads only manifest-verified, schema-valid captures. Reports omit raw instance names and error details, preserve source hashes and explicit missingness, and apply no thresholds or causal/health interpretation. JSON is schema-validated before staged reports are published; dynamic HTML is encoded and CSV text is formula-protected.
- Azure VM/Monitor capture requires `-ApproveAzureEvidence` and `ShouldProcess`, a strict inventory-matching VM resource ID, and an in-memory SecureString token. It sends only fixed GET requests to the Compute VM Get and Monitor Metrics List APIs, reads a fixed seven-metric allowlist, limits the metrics window to 24 hours, applies a 30-second per-request timeout and an 8 MiB output cap, and checks cancellation between requests. The in-flight REST request cannot be interrupted by the cancellation token. Estate collection validates all AzureVM targets before starting, passes the token only to those rows, and never writes it to checkpoint state. Tokens, response bodies, dimensions, and exception messages are not persisted; only sanitized exception types are recorded. The VM and metrics artifacts are schema-validated and published under the new run without overwriting existing evidence.
- Review every candidate triage and recommendation with a CSA; do not treat output as an automatic fix or certificate.
