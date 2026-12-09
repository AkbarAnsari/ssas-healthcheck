# Customer source repository guide

## Delivery model

The Git repository is the deliverable. No toolkit ZIP, archive inventory,
packaging workflow or generated phase/audit report is required. ZIP **evidence
import** remains a supported product feature and is unrelated to source delivery.

The maintainer must approve and publish the reviewed commit on `main` before
sharing it. A development branch or a local commit is not automatically a
released version. Record the approved full commit SHA and customer authorization.
Live compatibility, signing, licensing and customer-host acceptance remain
separate decisions; see [known limitations](known-limitations.md).

## Obtain the approved source

Obtain repository access from the owner. After the approved version is published:

```powershell
$repositoryUrl = 'https://github.com/AkbarAnsari/ssas-healthcheck.git'
git clone --branch main $repositoryUrl
Set-Location .\ssas-healthcheck
git rev-parse HEAD
git status --short
```

Compare HEAD with the full SHA supplied through an authenticated channel.
If the approved commit differs from current `main`, use a fresh, clean clone
and select that exact commit:

```powershell
$approvedCommit = 'replace-with-the-approved-full-commit-sha'
git checkout --detach $approvedCommit
git rev-parse HEAD
git status --short
```

Do not discard local changes to force a match. If Git history or source
verification is unavailable on a disconnected machine, have the owner transfer
an approved source checkout through the customer's controlled process and
provide an independently authenticated commit/content record.

Git identifies content and history; an unsigned commit does not authenticate
the publisher. Do not equate repository access or a clean checkout with
production approval.

## Directory and file responsibilities

| Path | Required content and purpose |
|---|---|
| `README.md` | Project overview, prerequisites, quick start and guide index |
| `NOTICE.md`, `SECURITY.md` | Distribution/licensing constraints and security boundaries |
| `src\SSAS.HealthCheck` | Manifest, module loader, public commands and shared private helpers; preserve the relative layout |
| `activities`, `workflows` | Installed data-only activity catalog and workflow DAG definitions |
| `config\privacy` | Versioned privacy policy and retained-field allowlists |
| `config\platform` | Capability states, collector dependencies/permissions and platform decisions |
| `config\evidence-requirements.json` | Required-evidence capabilities and platform-specific source requirements |
| `config\perf`, `rules` | Sampling defaults, data-only rule catalog and approved canonical fields |
| Inventory CSV templates | Synthetic placeholders for private connection inventories; never store real targets or secrets in Git |
| `queries` | Fixed reviewed DMV, counter, SQL Agent and XEvent-reference catalogs |
| `schemas` | Runtime package, manifest, raw, canonical, rule, workflow and report contracts |
| `docs` | Customer setup, options, collection, architecture, data model, reports, privacy and limitations |
| `tools\Invoke-SsasHealthBaseline.ps1` | Offline CLI wrapper with explicit exit codes |
| `tools\New-SyntheticEvidence.ps1` | Synthetic smoke input; use `-SingleServer` for installation/development |
| `tools\Test-Dependencies.ps1` | Runtime-only, developer-tool or approved SqlServer package verification |
| `tools\Test-Contracts.ps1` | Schema/catalog checks and one-server synthetic contract validation |
| `tools\Test-SensitiveData.ps1` | Local selected-pattern source scan; no uploads |
| `tools\Invoke-RepositoryValidation.ps1` | Normal single-server development validation; full release validation only by explicit opt-in |
| `tests` | Product correctness, integrity, privacy, recovery and documentation tests; retain these with the source |
| `.github` | Source review ownership, issue templates and pinned CI |
| `dependencies.lock.json` | Runtime and optional collection/development dependency pins |

Editor settings, output folders, downloaded binaries, private inventories, the
local original blueprint and generated test/coverage artifacts are not source
deliverables. They are ignored or maintained outside the repository. Internal
phase reports and obsolete archive/audit tooling are removed, not prerequisites.

Do not delete schemas or private module helpers because they are not exported
commands: public operations load or reference them at runtime.

## JSON definitions versus generated results

The committed JSON files are definitions and test inputs, not saved customer
responses. File extension alone is not a reason to delete them.

| Location | Role | Keep in Git |
|---|---|---|
| `activities\catalog.json` | Installed activity types, permissions, retry/idempotency and ownership metadata | Yes; the workflow loader reads it |
| `workflows\*.workflow.json` | Installed workflow graphs and execution policies | Yes; job creation selects these dynamically by workflow name |
| `config\evidence-requirements.json` | Which source evidence is required for each platform | Yes; completeness reads it |
| `config\perf\*.json` | Sampling profiles | Yes; performance collectors read them |
| `config\platform\*.json` | Platform capabilities and collector compatibility | Yes; platform resolution reads them |
| `config\privacy\*.json` | Data-minimization policy and retained-field allowlists | Yes; collection and import depend on them, including policy-to-file references |
| `config\rules\*.json` | Shipped rules and approved canonical fields | Yes; assessment reads them |
| `dependencies.lock.json` | Runtime and dependency verification pins | Yes; dependency checks read it |
| `queries\dmv`, `perf`, `sql-agent` JSON | Fixed reviewed collection catalogs | Yes; collectors read them |
| `queries\xevents\ssas-event-file-template.json` | Non-deployable reference candidate, not an enabled capture profile | Yes; its schema and safety tests preserve the fail-closed boundary |
| `schemas\**\*.schema.json` | Validation contracts for inputs, configuration and outputs | Yes; these describe data shapes, not captured data |
| `tests\golden-evidence\missing-azure.expected.json` | Synthetic expected result for a regression test | Yes; this is a fixture, not customer evidence |

For example, `schemas\workflows\workflow.schema.json` validates version-2
workflow definitions; `workflow-v1.schema.json` supports the loader's explicit
legacy path. Both are required. The canonical `entities.schema.json` catalog is
used by contract tests; it is not the same document as the version-2 generated
entity-set schema. Assessment-log and journal-event schemas are also retained
for their producer/consumer contracts and tests, even where validation is not
performed at every append.

Generated JSON belongs outside the source checkout or under ignored `out`.
Examples include evidence `package.json`/`manifest.json`, collector outcomes,
`normalized` data, report JSON, `job.json`, `request.json`, execution snapshots
and validation results. They may be required to use or recover an assessment,
so do not delete them indiscriminately; retain them under the agreed customer
data policy and never check them in. Ignored `.vscode\settings.json` is local
editor configuration, not part of delivery.

The unconsumed historical collector-inventory JSON has been removed. The
runtime collector compatibility registry remains under `config\platform`;
deleting that registry would break platform decisions.

## Customer runtime verification

PowerShell 7.4+ is required; 7.6 LTS is recommended. From the approved source root:

```powershell
.\tools\Test-Dependencies.ps1 -RuntimeOnly
Import-Module .\src\SSAS.HealthCheck\SSAS.HealthCheck.psd1 -Force -ErrorAction Stop
Get-Command -Module SSAS.HealthCheck
```

Run the [one-server synthetic smoke test](HOW_TO_USE.md#3-run-a-synthetic-offline-assessment)
before approved collection. Pester, PSScriptAnalyzer and Azure modules are not
required for offline customer assessment. No tool downloads dependencies at
assessment time. Keep evidence, operational state and reports outside the clone.

## Developer and CI validation

Install the pinned development modules through an approved repository, then:

```powershell
.\tools\Invoke-RepositoryValidation.ps1 -OutputRoot .\out\development-check
```

This checks syntax, module import, dependencies, schemas, static analysis,
selected credential patterns, documented commands/links and focused
single-server tests. Push/pull-request CI uses this development scope on the
configured PowerShell 7.4 and 7.6 runtimes. It does not execute the 17-server
scenario, collect full-suite coverage or certify production readiness.

Full release validation is a separate, explicit operation on clean committed
source:

```powershell
.\tools\Invoke-RepositoryValidation.ps1 -Full `
    -ExpectedCommitSha $approvedCommit -OutputRoot .\out\release-check
```

`-Full` includes the complete suite and synthetic estate/scale scenarios,
requires zero failed/skipped/inconclusive/not-run tests, and preserves the
92% source command coverage threshold. It is not run by the normal development
command. CI allows the same opt-in using manual workflow dispatch. Choose a
fresh output directory for each run. Validation results stay under ignored
`out`, not in customer documentation.

## Before sharing repository access

- Review the exact commit diff and applicable CI results; publish only through
  the team's approved review/merge process.
- Inspect repository permissions, branches, tags, issues, artifacts and Git
  history for internal/customer material. Deleting a file from HEAD does not
  remove it from history. Do not rewrite shared history without an explicit
  owner-approved migration plan.
- Exclude private evidence, credentials, connection inventories and original
  internal design inputs from commits. Selected-pattern scanning is not a
  complete historical secret or data review.
- Obtain licensing/distribution approval and agree on supported release scope,
  live validation, signing and operational ownership.

Use the [user guide](HOW_TO_USE.md#10-upgrade-rollback-and-uninstall) for
side-by-side upgrades and rollback. Never overwrite source in use by an active
job or edit evidence/journals to force compatibility.
