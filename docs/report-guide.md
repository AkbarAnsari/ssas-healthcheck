# Report guide

## Interpretation boundary

The shipped catalog has four evidence-quality checks and two
configuration/model field-existence checks. It is not a comprehensive
SSAS tuning, best-practice, performance, or service-level assessment.
All conclusions require review by the assessment owner or a Cloud Solution
Architect (CSA). A successful operation or complete package is not a health
certification.

Read generated labels in the context of that narrow rule scope. A field being
present does not establish that its value is appropriate. The same
interpretation applies to scores and statuses in JSON, CSV and HTML.

## Baseline outputs

| Output under `reports` | Purpose |
|---|---|
| `assessment-summary.json` | Machine-readable assessment summary and server decisions |
| `assessment-review.html` | Human-readable review pack |
| `triage-register.csv` | Per-server state, score, confidence, and evidence context |
| `evidence-index.csv` | Raw artifact lineage |
| `findings-register.csv` | Failed-rule findings and evidence references |
| `recommendations-register.csv` | Static, human-review guidance linked to findings |
| `evidence-readiness.json`, `.csv`, `.html` | Verified package/server/capability readiness without health inference |
| `exception-register.csv`, `.html` | Finding backlog with recommendation, priority, impact, owner placeholder, validation method, status, and evidence |

Canonical evidence, completeness, rule results, triage, findings, and
recommendations are retained under `normalized\1.0.0`. Documents have
individual schema versions; see the [data model](data-model.md).
Server associations and source evidence are revalidated before publication.
HTML is escaped and formula-like CSV text is protected.

The readiness report copies per-server and per-capability statuses from
verified `completeness.json`. `Incomplete` and `NotApplicable` remain distinct;
neither is converted to Healthy. Exception entries carry severity-based
priority (`P1`-`P4`), `Unassigned` as an owner placeholder, a static validation
method, `HumanReviewRequired` status, and cited EvidenceIds. Owner context is
never copied from the operator inventory. These reports are generated
snapshots, not a persistent issue tracker; record ownership and resolution in
the team's approved work-management system. Protect and retain derived reports
under the same local access and retention controls as their evidence package.

## Model evidence readiness

`normalized\1.0.0\completeness.json` schema `1.2.0` includes a capability
matrix for `ssas/model`: observed server mode, known compatibility levels,
status, and a safe reason code where metadata is unsupported or incomplete.
Multidimensional models are `NotApplicable` with `UnsupportedModelType`;
Tabular models below compatibility level 1200 are `NotApplicable` with
`UnsupportedCompatibilityLevel`. Mixed compatibility levels and missing
compatibility metadata remain incomplete with an explicit reason when the
server mode is known.

Example capability entry:

```json
{
  "Id": "ssas/model",
  "Status": "NotApplicable",
  "ServerMode": "Multidimensional",
  "CompatibilityLevels": [],
  "ReasonCode": "UnsupportedModelType",
  "Reason": "TMSCHEMA model metadata is not supported for Multidimensional models.",
  "EvidenceIds": ["ev-synthetic-model-001"]
}
```

`NotApplicable` does not waive a required capability. The model capability
remains in `MissingKinds`, server completeness remains `Incomplete`, and triage
cannot classify that server as `Healthy`. No compatibility level or server
mode is inferred when evidence is absent. ASSL, TOM, and ADOMD fallbacks are not
implemented pending an owner decision and lab validation.

## Evidence completeness, assessment completeness and outcome

Four separate concepts are reported for each server (triage schema `1.3.0`):

| Field | Meaning |
|---|---|
| `EvidenceComplete` | Every applicable required evidence capability is satisfied by successful, verified sources |
| `TechnicalRulesEvaluated` | Number of evaluated rule results whose class is `Documented`, `CustomerSla` or `EstateRelative`; `EvidenceQuality` rules never count |
| `AssessmentComplete` | `EvidenceComplete` and at least one technical rule evaluated |
| `AssessmentOutcome` (`Status` is a retained alias) | `Healthy`, `Review`, `DeepDive` or `Incomplete` |

Evidence-quality checks measure coverage only and can never establish technical
health. A server with complete evidence but no evaluated technical rule is
`Incomplete` with score null, Low confidence and reason code
`NoTechnicalRulesEvaluated`. Failed rules still produce `Review` or `DeepDive`
as before, because a worse-than-Healthy outcome is conservative.

## Triage and scores

| State | Meaning |
|---|---|
| `Healthy` | A score of 0-4, complete applicable evidence and at least one evaluated technical rule; not a certification or guarantee that no lower-severity rule failed |
| `Review` | Complete evidence with failed rules requiring analyst review |
| `DeepDive` | Complete evidence with a score of at least 12 or an explicit hard-trigger failure; does not start or authorize collection |
| `Incomplete` | Required evidence is absent or ineligible, **or** no technical rule has been evaluated; no score and Low confidence |

HTML displays the machine state `DeepDive` as "Deep Dive".
Optional collector failures may coexist with complete required capabilities.
Always review collection outcomes and missingness, not only the headline label.

For complete evidence, the preliminary additive score starts at zero and sums
the points for failed rules:

| Severity | Base points | Recommendation review priority |
|---|---:|---|
| Informational | 1 | P4 |
| Low | 3 | P3 |
| Medium | 5 | P2 |
| High | 8 | P1 |
| Critical | 8 | P1 |

The score bands are `Healthy` 0-4 (only when `AssessmentComplete`), `Review` 5-11, and `DeepDive` 12 or more.
An explicitly marked hypothesis halves that rule's base points. Rules marked
with an optional evidence gap add 1 point; required gaps add 3. If all failed
rules are evidence-gap rules, triage is capped at `Review`, regardless of the
numeric score. A verified Tier-1 operator context adds 2 points when at least
one rule fails. Incomplete evidence always overrides the score: triage is
`Incomplete` and the score is null. A hard-trigger rule independently produces
`DeepDive`; 100% evidence completeness does not negate that trigger.

Scores/confidence are deterministic, preliminary coverage-review indicators,
not probabilities or calibrated health or performance measures. Live pilot
calibration remains pending. Recommendation priority remains severity-based;
it orders analyst attention and never authorizes configuration changes.
Recommendations are non-executable text. When no rules fail,
finding/recommendation arrays are empty.

Packages that record an `AssessmentContextSha256` require the original
operator inventory to apply the Tier-1 modifier during standalone assessment
or report generation. Supply it with `-AssessmentContextPath`; it must remain
outside the evidence package and match the recorded hash. For example:

```powershell
Invoke-SsasHealthBaseline -PackageRoot .\evidence `
    -RulesPath .\config\rules\baseline.json `
    -AssessmentContextPath .\operator-inventory.csv
```

Only the verified Tier-1 modifier is used; raw operator context is not copied
into evidence or reports. Do not send the external inventory with shareable
diagnostics.

## Estate comparison

Multi-server packages add `estate-comparison.json`, `.csv`, and `.html`.
These compare available host capacity and model-inventory counts, with
completeness/triage context, verified source references, and descriptive
outlier checks.

Unavailable values remain `null` and contribute to missing counts, not zero
measurements. Minimum/median/maximum summaries describe observed values only.
Peer groups require matching platform, operating-system version, model-mode
family, compatibility-level family, and model-table scale. The report uses the
captured OS version/build because the current evidence contract does not expose
the SSAS engine product version. Model-table scale bands are `0`, `1-9`,
`10-99`, `100-999`, and `1000+`.

Outlier checks use Tukey fences at 1.5 times the interquartile range, with
linearly interpolated quartiles, and require at least four available metric
values in a peer group. Missing peer dimensions, missing metrics, and smaller
cohorts remain `NotEvaluated` with a reason code;
they are never treated as zero. An `Outlier` is a comparison flag for human
review, not a fault, health verdict, recommendation, or cross-server score.

## Deep Dive PerfMon and XEvents

Verified PerfMon captures add:

- `deep-dive-perfmon-analysis.json`
- `deep-dive-perfmon-counters.csv`
- `deep-dive-perfmon-analysis.html`

Summaries include observation counts, minimum/median/mean/maximum, expected
and missing rounds, errors, UTC sample windows, and EvidenceId/SHA-256
provenance. Raw counter instance names and error details are omitted.
Packages without captures return `NotApplicable` and do not retain stale
Deep Dive report files.

References to triage/findings are restricted to the same server and run.
JSON also associates verified XEvents captures and counts observed event
timestamps within each inclusive PerfMon window, preserving capture status
and available loss indicators.

These are descriptive associations, not causal findings. Clock skew is not
corrected. Missing/partial captures cannot prove event absence, and sequential
collection may produce non-overlapping windows. No thresholds, diagnosis, or
health conclusion are applied.

## Executive, server and diagnostic reports

These are explicit follow-up commands, not automatic baseline outputs:

```powershell
$evidence = 'C:\SSAS-Work\EvidencePack'
Invoke-SsasHealthDiagnosticCorrelation -PackageRoot $evidence -ClockSkewSeconds 15
Publish-SsasHealthExecutiveSummary -PackageRoot $evidence
```

| Output under `reports` | Meaning |
|---|---|
| `diagnostic-correlation.json` | Converted processing windows, sessions/commands, waits/locks, resource summaries, overlaps, confidence and missing-data guidance |
| `executive-summary.json` | Counts, findings, caveats, evidence/assessment completeness and optional job execution status |
| `server-assessment-summary.json`, `.csv` | Server-level completeness, outcome, confidence and evidence links |

`ClockSkewSeconds` is a caller-provided uncertainty allowance, not a measured
clock adjustment. No processing records may mean timestamps could not be
converted or input history is absent. Wait observations do not prove blocking
direction. `LikelyBottleneck` is an inference, not a proven root cause.

To link a job status, pass both `-JobId` and `-OperationalOutputRoot` to the
executive publisher. Otherwise `ExecutionStatus` remains null. Reports are
snapshots; regenerate after a verified baseline, do not edit their inputs to
change conclusions.

## Separate freshness report

Run `Test-SsasHealthEvidenceFreshness` with agreed `-MaximumAgeHours` and
`-MaximumClockSkewMinutes` values. It writes JSON/CSV freshness outputs under
`normalized\1.0.0`.

Statuses are `Current`, `Stale`, `ClockSkew`, `Invalid`, `Unknown`, and
`NotApplicable`. Legacy, missing, or uninspected timestamps are Unknown;
excluded/failed artifacts are NotApplicable. File modification time is not
collection time. Freshness does not change completeness, triage, or scores.

## Sharing results

Review the complete evidence index, collection outcomes, completeness,
freshness where required, and findings before sharing conclusions. Preserve
source references and state limitations explicitly. Reports remain potentially
sensitive operational information; use approved access, transfer, and retention.

Excel, PDF, dashboard deployment, scheduled email and automated remediation are
not provided. CSV can be opened in an approved spreadsheet tool; retain
evidence IDs and the original JSON for traceability.
