# Package guide: architecture, contents, and trust boundaries

## Purpose and current readiness

SSAS.HealthCheck is a PowerShell module for evidence validation, limited
collection, normalization, evidence-coverage rules, conservative triage, and
review reports. It does not remediate resources. The current handover artifact
is an **offline review candidate**, not an authorized customer release.
Independent review, owner permission to redistribute, and customer approval
are pending. No approval is implied by previous CI results or a ZIP.

Use [HOW_TO_USE.md](HOW_TO_USE.md) for executable offline steps. Detailed
contracts remain in [architecture](architecture.md), [data model](data-model.md),
[safety](safety.md), [permissions](permissions.md), and
[privacy](security/evidence-privacy-model.md).

## Source versus customer/CSA distribution

| Directory/file | Purpose | Customer review ZIP |
|---|---|---|
| `src/SSAS.HealthCheck/` | Manifest, module loader, public commands, private helpers | Included, layout unchanged |
| `queries/` | Reviewed DMV/counter/query-ID catalogs, not arbitrary scripts | Included |
| `config/privacy/`, `config/rules/`, `config/evidence-requirements.json` | Data-only policy, minimization, source eligibility, four coverage rules | Included |
| Inventory and example profiles | Operator CSV header and illustrative JSON/YAML | Included; profiles are not runtime settings |
| `schemas/canonical`, `config`, `manifest`, `raw`, `reports`, `rules` | Runtime schemas and target entity catalog | Included |
| `docs/`, root README/NOTICE/SECURITY/CHANGELOG | Usage, safety, limitations, ADRs, legal notices | Included |
| Product tests and golden expected JSON | Synthetic collectors, integrity, privacy, server isolation, logging | Included |
| `tools/New-SyntheticEvidence.ps1`, baseline wrapper, contract/dependency/scanner checks, bundle verifier | Offline smoke test and verification | Included |
| `.github/`, CONTRIBUTING | Development governance and workflows | Source only |
| `config/closure`, `schemas/closure`, Gate1 tools/test, coverage audit | Commit-bound closure tooling; requires Git and review context | Source only |
| `config/packaging`, bundle builder/test | Review bundle allowlist and build validation | Source only |
| `out/`, `dist/`, caches, downloaded CI artifacts, session files | Generated/disposable or evidence-bearing local data | Never copied as inputs |

All maintained safety/ADR/runbook files stay in source. No source file is
deleted merely for being Markdown. Internal closure assets stay available for
reviewers rather than being presented as runnable customer commands.

`HANDOVER.json` records source SHA, module version, whether the source worktree
was clean, exact selected files, and blocked-release status. A dirty-source
build is explicitly an uncommitted preview, not validation of its baseline SHA.
`SHA256SUMS.txt` covers every other extracted file including `HANDOVER.json`.
An adjacent ZIP checksum covers the archive. Neither is a signature; authenticate
the delivery and expected checksum independently.

## Build and verification

Repository maintainers use a trusted checkout and a new output directory:

```powershell
.\tools\New-HandoverPackage.ps1 -OutputDirectory .\dist\offline-review -WhatIf
$bundle = .\tools\New-HandoverPackage.ps1 -OutputDirectory .\dist\offline-review
$bundle | Select-Object ArchivePath,Sha256,SourceCommit,SourceWorktreeClean,ReleaseStatus
```

The builder selects only Git-tracked files matching
`config/packaging/customer-package.json`, rejects missing inputs and linked
files, scans the staged tree, creates checksums, builds a ZIP, extracts it into
temporary local verification staging, and invokes the same bundle verifier.
It never overwrites an existing output directory. Review and remove a failed
local build explicitly; there is no success-shaped fallback.

Unpack the ZIP on a fresh isolated validation workstation, verify trusted
checksums, run `tools/Test-HandoverPackage.ps1`, then the pinned product tests and
synthetic assessment in the HOW-TO guide. This requires neither Git metadata nor
a connection to any SSAS/SQL/Windows/Azure target.

## Module and execution flow

The manifest exports 21 advanced functions. The module loader dot-sources only
its own installed `Private/*.ps1` and `Public/*.ps1` files in name order. Keep
the distribution tree intact: helpers resolve policies/schemas relative to the
module, not from downloaded evidence.

| Public command | Role |
|---|---|
| `Import-SsasHealthOfflineEvidence` | Verify a sealed directory in place |
| `Import-SsasHealthOfflineEvidenceArchive` | Bounded ZIP quarantine and verification |
| `New-SsasHealthOfflineEvidencePackage` | Seal compatible staged evidence |
| `New-SsasHealthEvidenceManifest` | Create artifact hashes/status/privacy metadata at origin |
| `Test-SsasHealthEvidenceCompleteness` | Per-server required capability checks |
| `Test-SsasHealthEvidenceFreshness` | Separately chosen timestamp/freshness policy |
| `ConvertTo-SsasHealthCanonicalEvidence` | Derive canonical/model projections |
| `Invoke-SsasHealthRuleEvaluation` | Server-partitioned declarative coverage rules |
| `Get-SsasHealthTriageStatus` | Verified completeness-gated scores and decisions |
| `Publish-SsasHealthHealthReport` | Verified derived JSON/CSV/HTML reports |
| `Invoke-SsasHealthBaseline` | Complete offline assessment |
| `Invoke-SsasHealthDirectBaseline` | Explicit one-server collector/assessment runner |
| `Invoke-SsasHealthEstateBaseline` | Sequential multi-server runner/checkpoint resume |
| `Get-SsasHealthSSASDmvEvidence` | Privacy-minimized DMV collection |
| `Get-SsasHealthWindowsHostEvidence` | Selected CIM host/storage fields |
| `Get-SsasHealthWindowsPerfCounterEvidence` | One-second baseline counters |
| `Get-SsasHealthSqlAgentEvidence` | Optional read-only SQL Agent metadata |
| `Get-SsasHealthAzureVMEvidence` | Explicit Azure VM/metrics GETs |
| `Get-SsasHealthWindowsDeepDivePerfMonEvidence` | Separately approved bounded time series |
| `Get-SsasHealthSSASXEventEvidence` | Separately approved owned SSAS trace |
| `Get-SsasHealthSqlServerXEventEvidence` | Separately approved owned SQL event session |

```text
Explicit operator targets                  Approved pre-collected evidence
         |                                               |
         v                                               v
Collectors (opt-in where required)           Offline sealer / ZIP quarantine
         |                                               |
         +---------> inventory + package + manifest <-----+
                                  |
                      paths / hashes / schemas / privacy
                                  |
                  canonical evidence + model projection
                                  |
            verified server partition + status-aware completeness
                                  |
                    server-bound coverage RuleResults
                                  |
                completeness gate -> score / confidence / triage
                                  |
                findings / recommendations -> review reports
```

Direct runners seal collector outputs and reuse the offline assessment. The
offline sealer only wraps compatible staged artifacts; it cannot safely
sanitize an arbitrary customer export or infer trustworthy source outcomes.
Directory import reads raw inputs without executing or rewriting them. ZIP
import performs bounded extraction into quarantine and returns only a verified
package path; rejected content remains isolated for review.

### Collectors and orchestration

- DMV: supported-rowset discovery, privacy allowlisted SELECT columns,
  reviewed property-name filter, opaque catalog aliases; query identifiers are
  not executable input. Unused rowsets are explicitly excluded.
- Windows CIM: fixed class/property allowlists; identifiers/accounts/network
  addresses omitted. Empty required classes and errors are recorded.
- Baseline counters: fixed English paths, two samples one second apart;
  final cooked value retained. Current identity used remotely.
- SQL Agent: optional explicit Database Engine target; fixed read-only `msdb`
  queries; job aliases replace IDs, names and step commands are not persisted.
- Azure: opt-in, validated target VM/resource response, fixed ARM GET endpoints
  and seven metrics, bounded requests/window/output, caller-held SecureString.
- PerfMon Deep Dive: separate bounded sampling opt-in, no new health rules.
- XEvents: separately approved temporary SSAS trace/SQL session mutation;
  fixed metadata allowlists, owned cleanup in `finally`, no remediation.

One-server direct runs need new/empty output and cannot resume. Estate runs
checkpoint each server and verify snapshots before skipping/retrying. Retry can
reset verified partial server output; package seals are reopened only by that
workflow. This is not global write-once storage or transactional rollback.
Synchronous calls cannot all be interrupted immediately.

### Evidence, identity, and status

The package contract is `package.json` schema `1.0.0`; its SHA-256 binds manifest
`1.1.0`. EvidenceIds derive from package-relative path plus content hash.
ServerId/RunId must be opaque operator-assigned identifiers. Instance/catalog/job
aliases avoid source names in persisted artifacts; aliases are run/package
local, not a guaranteed cross-run identity registry.

Privacy policy and rowset allowlists are `1.1.0`. Unknown direct fields are
removed in memory before persistence. Unknown offline fields/paths, malformed
XML, missing provenance, sensitive values, hashes, or contradictory status are
rejected. Allowlists and regex detectors do not guarantee arbitrary secrets or
customer data can never occur; human export review remains necessary.

Artifact precedence is Failed > Partial > Excluded > NotApplicable > Succeeded.
Missing is computed, not a successful file status. Required sources with any
ineligible outcome cannot satisfy completeness just because files exist.
Baseline policy does not allow NotApplicable to waive required capabilities.
`ssas/model` is a capability satisfied by approved TMSCHEMA rowsets under
`ssas/dmv`, not a raw folder to fabricate.

### Canonical integrity, server isolation, rules, and triage

The `normalized/1.0.0` directory contains canonical schema `1.0.0`; it can also
contain completeness/rule-result/finding/recommendation schemas `1.1.0`.
Triage and model-inventory schemas remain `1.0.0`. Directory version and each
document's contract version are not interchangeable. Never edit version fields
to bypass rejection.

Canonical payload/provenance is re-derived from verified raw evidence at
consumer boundaries. Model inventory is a limited five-rowset projection,
not every domain entity listed in the target schema catalog.

Every result/decision is explicitly bound to inventory ServerId/InstanceId.
Each nonempty EvidenceId must match that server's successful evidence.
Cross-server, unknown, duplicate, or mixed associations fail closed.
`ServerBoundMissingEvidence` permits empty EvidenceIds only for an explicitly
bound failed condition supported by incomplete same-server evidence. Empty
lists are never wildcards.

Four declarative coverage rules use only `EvidenceKindPresent` and
`EvidenceCountAtLeast`. Rules are data; `Fix`, expressions, and arbitrary code
are rejected. Completeness gates scores: Incomplete means null score and Low
confidence. Existing severity penalties determine Healthy/Review/DeepDive only
after validation. A Healthy label is not an SSAS health certification.

Findings/recommendations preserve owner/rule/EvidenceIds; recommendations are
static review guidance, not commands. Reports aggregate validated server
decisions; descriptive estate ranges do not rescore other servers. Deep Dive
statistics/timestamp associations are non-causal, with explicit missingness.

### Output permissions and security boundaries

- Import needs read access to raw inputs; baseline adds normalized/report/log
  files. Sealing/collection additionally writes inventory and metadata.
- Raw evidence is not executed. Installed toolkit code and locally approved
  configuration are trusted dependencies and must be checksum-reviewed.
- Hash commitments detect modification but do not authenticate exporters.
- Logs use fixed JSONL lifecycle fields; operational checkpoints are outside
  the evidence hash chain. Treat all exported outputs as potentially sensitive.
- No remediation/process/cache/service/SQL Agent/model operations are allowed
  by baseline. XEvents are a documented instrumentation exception, not
  read-only or authorized by this handover.

## Validation and release boundary

Repository CI runs pinned Pester 5.7.1, PSScriptAnalyzer 1.24.0, parsing/import,
contracts/dependencies, selected credential checks, synthetic reruns and closure
evidence. The full source suite includes CI/audit and package-build tests not
needed for customer execution. Customer product tests still cover the original
privacy, integrity, parity, status and isolation invariants without skips.

Audit generation and hosted results are evidence for their exact recorded
commit, not approval of later edits. Handover needs revalidation of the final
candidate and independent review, plus separate legal/customer authorization.
No live compatibility is inferred from mock-based passing tests.

Explicitly deferred: product-health/SLA/BPA rules, calibrated health scoring,
human overrides, additional collectors/coverage, DMV time series, processing
graphs, representative queries, causal UTC timelines, production Deep Dive,
17-server validation, deployment, and operational handoff.
