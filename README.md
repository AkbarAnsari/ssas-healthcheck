# SSAS Health Check

A PowerShell toolkit for collecting, validating, and reviewing SQL Server
Analysis Services (SSAS) evidence. It supports offline assessment, one-server
collection, and sequential multi-server collection with checkpointed resume.
Reports provide evidence-quality checks, limited value-based checks and descriptive diagnostics, not
product-health certification or automated remediation.

**Delivery:** reviewed source from an approved commit on `main`, not a toolkit
ZIP. The current development state is not production-certified. Customer
sharing requires owner licensing approval and review of repository history and
access. Live use additionally requires authorization and representative
validation. Passing synthetic tests does not establish production readiness.

## Documentation

| Guide | Purpose |
|---|---|
| [User guide](docs/HOW_TO_USE.md) | Installation, verification, first assessment, and operating workflow |
| [Repository guide](docs/REPOSITORY_GUIDE.md) | Source layout, Git-based delivery, customer setup and development/release validation |
| [Direct collection runbook](docs/direct-mode-runbook.md) | One-server and estate collection, optional captures, and resume |
| [Offline evidence guide](docs/offline-export-guide.md) | Seal compatible exports and safely import directories or ZIP files |
| [Report guide](docs/report-guide.md) | Outputs, triage states, scoring limits, and diagnostic interpretation |
| [Permissions](docs/permissions.md) and [safety](docs/safety.md) | Access requirements and operational controls |
| [Architecture](docs/architecture.md) and [data model](docs/data-model.md) | Processing flow, evidence contracts, and server isolation |
| [Privacy model](docs/security/evidence-privacy-model.md) | Data minimization and validation boundaries |
| [Rule authoring](docs/rule-authoring-guide.md) | Supported declarative rules |
| [Troubleshooting](docs/troubleshooting.md) | Validation and collection failure guidance |
| [Dependency verification](docs/dependency-verification.md) | Runtime requirements and approved tool versions |
| [Platform capabilities](docs/platform-capability-matrix.md) and [collector compatibility](docs/collector-compatibility-matrix.md) | Available collectors, dependencies and AAS boundaries |
| [Performance profiles](docs/PerfMon-Collection-Profiles.md) | Sampling options, duration and collection limits |
| [Known limitations](docs/known-limitations.md) | Unsupported features and outstanding operational validation |

## Requirements

- PowerShell 7.4 is the compatibility floor; use PowerShell 7.6 LTS for new
  deployments. Windows PowerShell 5.1 is not supported.
- Windows for live Windows/SSAS collection.
- No additional modules for offline assessment.
- A separately approved Microsoft `SqlServer` module for SSAS/SQL collection.
  No live-compatible version or platform matrix is certified by this toolkit.
- No Pester, PSScriptAnalyzer, Git, Azure modules or internet connection is
  required to run an offline customer assessment after obtaining the source. Developer tool pins in
  [dependencies.lock.json](dependencies.lock.json) apply to the source repository.

## Quick start: synthetic offline assessment

Run from the root of a trusted toolkit copy. Choose an output directory that
does not already contain evidence. These commands do not contact live systems.

```powershell
Import-Module .\src\SSAS.HealthCheck\SSAS.HealthCheck.psd1 -Force -ErrorAction Stop
.\tools\Test-Dependencies.ps1 -RuntimeOnly
.\tools\New-SyntheticEvidence.ps1 -OutputRoot C:\SSAS-Work\SyntheticReview -SingleServer
$assessment = Invoke-SsasHealthBaseline -PackageRoot C:\SSAS-Work\SyntheticReview `
    -RulesPath .\config\rules\baseline.json
$assessment | Select-Object Status,Completeness
```

Review the generated JSON, CSV, and HTML files under
`C:\SSAS-Work\SyntheticReview\reports`. Keep output outside the verified toolkit.
Synthetic values are examples, not customer
measurements. Follow the [user guide](docs/HOW_TO_USE.md) before processing
customer evidence or planning any live collection.

## Supported capabilities

- Verify sealed evidence directories and import ZIP evidence through bounded
  quarantine without executing imported content.
- Normalize verified JSON, CSV, and XML; derive a limited Tabular model inventory.
- Check required evidence per server, evaluate four evidence-quality rules and
  two configuration/model field-existence rules, and produce evidence-linked
  findings and human-review recommendations.
- Export authorized evidence on a collection host without assessment, then
  verify and assess it offline through the same canonical pipeline.
- Collect fixed SSAS DMV rowsets, Windows CIM properties, and baseline Windows
  performance counters. SQL Agent metadata requires an explicit Database Engine
  target.
- Collect Azure VM/Monitor evidence for explicitly approved, inventory-bound VMs.
- Capture bounded Deep Dive PerfMon samples and metadata-only SSAS/SQL Server
  XEvents only with separate approval. XEvents create and remove temporary
  instrumentation and are **not read-only**.
- Resume sequential estate runs after verifying input and artifact hashes.
- Track execution end to end (workflow, server, action, activity, subactivity)
  with status, timing, progress and sanitized failure reasons in an optional,
  access-controlled operational folder outside the evidence package.
- Produce descriptive estate comparisons and optional PerfMon/XEvents summaries
  without inferring causality.

## Important limitations

- The baseline rules assess evidence coverage and a limited set of technical
  configuration/model checks, not comprehensive SSAS tuning, workload
  performance, service-level objectives, or configuration best practices.
  `Healthy` requires complete applicable evidence **and** at least one
  evaluated technical (non-`EvidenceQuality`) rule; evidence coverage alone
  yields `Incomplete` with reason `NoTechnicalRulesEvaluated`. A `Healthy`
  result with the shipped field-existence checks is not evidence that memory,
  processing, performance, or SLA settings were technically assessed. Required
  missing or unsuccessful evidence forces `Incomplete` with no score.
- Live collectors and estate behavior have synthetic/mock-based validation,
  not a certified live-platform, capacity, or production acceptance result.
- Freshness is a separate check with caller-supplied policy; it does not change
  completeness, triage, or scores.
- The offline sealer accepts compatible, privacy-minimized collector outputs,
  not arbitrary SSMS exports. ZIP is the only supported archive format.
- Monitoring-pack generation, processing dependency graphs, representative-query
  analysis, and unified root-cause timelines are not implemented.
- Product tests and CI remain in the source repository. Normal development
  validation is single-server; full release/scale validation is explicit.
  Use documented parameters and reviewed runtime catalogs, not obsolete profiles.

## Compatibility, licensing, and data handling

The public module is `SSAS.HealthCheck`, with `SsasHealth` command names.
Scripts using earlier customer-specific names must be updated. Evidence with
legacy collector identifiers must be recollected using the current toolkit;
do not rewrite original evidence to bypass schema validation.

No open-source license has been selected. Obtain repository-owner permission
before redistribution. Keep customer evidence and credentials out of source
control, and treat reports as sensitive operational information.
See [notices](NOTICE.md) and [security policy](SECURITY.md). Contributor and
release procedures are maintained separately in the source repository.
