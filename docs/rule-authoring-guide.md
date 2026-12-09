# Rule authoring

## Contract and safety

Rules are JSON data, not scripts. The current catalog uses `SchemaVersion`
`2.0.0`; selected legacy `1.2.0` catalogs remain supported. Validate against
[rules.schema.json](../schemas/rules/rules.schema.json) and use only fields from
[canonical-fields-v1.json](../config/rules/canonical-fields-v1.json).
Do not edit either allowlist to bypass a rejection.

Required per-rule fields are `RuleId`, `Title`, `Severity`, `RuleClass`,
`HardTrigger`, `Hypothesis`, `EvidenceGap`, `Operator` and `Value`. For current
rules always provide `Category` and `Applicability`. Typed rules additionally
need `Entity` and `Field`. IDs must be unique case-insensitively and use the
schema's uppercase identifier pattern.

- Severity: Informational, Low, Medium, High, Critical.
- Rule class: EvidenceQuality, Documented, CustomerSla, EstateRelative.
- Categories: EvidenceQuality, Configuration, Model, Processing, Performance,
  OperationalRisk, EstateComparison.
- Applicability: Always, Platform, SupportedCapability, PeerGroup. Associated
  inputs are `Platforms`, `RequiredEntity` or `MinimumPeers`.
- Evidence gaps: None, Optional, Required.

Executable expressions, script blocks, `Fix`/`Expression` fields, unsupported
operators and unknown properties are rejected. Recommendation and validation
text are never executed.

## Operators

| Operator | Expected input |
|---|---|
| `EvidenceKindPresent` | Successful verified capability/kind string |
| `EvidenceCountAtLeast` | Nonnegative successful-artifact minimum |
| `Equals`, `NotEquals` | Type-appropriate scalar equality |
| `GreaterThan`, `GreaterThanOrEqual`, `LessThan`, `LessThanOrEqual` | Numeric scalar |
| `Between` | Inclusive lower/upper numeric values |
| `In`, `NotIn` | Allowed/disallowed value array |
| `Exists`, `Missing` | Approved field availability |
| `RatioGreaterThan`, `RatioGreaterThanOrEqual`, `RatioLessThan`, `RatioLessThanOrEqual` | Numeric numerator/approved `DenominatorField` and comparison value |
| `ThresholdGreaterThan`, `ThresholdGreaterThanOrEqual`, `ThresholdLessThan`, `ThresholdLessThanOrEqual` | Reviewed numeric threshold |
| `PeerGreaterThanRatio`, `PeerLessThanRatio` | Ratio to eligible peer measurements, with `MinimumPeers` |

Collection success, same-server identity and field allowlisting apply before
evaluation. Missing input and unusable denominators must not be interpreted as
a passing technical rule. Always inspect the generated `AssessmentStatus`,
`Applicability`, `Observed`, `Expected` and evidence references. Do not rely on
an aggregate label as proof that every row or peer cohort was correctly chosen;
custom rules require positive, negative, missing-data and boundary fixtures.

## Shipped scope

The [baseline catalog](../config/rules/baseline.json) contains four
EvidenceQuality rules plus `CONFIG-LOGICAL-PROCESSORS` and `MODEL-DEFAULT-MODE`.
The latter two use `Exists`; they do not establish sensible CPU sizing, model
design, processing performance or SLA compliance. CustomerSla and
EstateRelative rule classes have no shipped rules. Do not describe the catalog
as a comprehensive best-practice assessment.

## Complete example

This rule checks a measured value's availability, not its suitability:

```json
{
  "SchemaVersion": "2.0.0",
  "Rules": [{
    "RuleId": "CONFIG-LOGICAL-PROCESSORS",
    "Title": "Logical processor count was collected",
    "Severity": "Medium",
    "RuleClass": "Documented",
    "Category": "Configuration",
    "HardTrigger": false,
    "Hypothesis": false,
    "EvidenceGap": "None",
    "Applicability": "Platform",
    "Platforms": ["OnPremises", "AzureVM"],
    "Operator": "Exists",
    "Entity": "Configuration",
    "Field": "Attributes.ComputerSystem[0].NumberOfLogicalProcessors",
    "Value": true,
    "SourceReference": "Customer-approved evidence contract; existence only."
  }]
}
```

Save custom catalogs outside the toolkit and use `-RulesPath <reviewed file>`.
For every real threshold record an authoritative source, units, applicable
product/version/platform, customer context, validation method and owner
approval. Do not invent universal tuning limits.

`FindingDescription`, `Impact`, `RecommendationText` and `ValidationMethod`
provide static review content. A source reference is not proof that a threshold
has been calibrated.

## Traceability and change control

Every result is bound to an inventory ServerId/InstanceId and verified source
EvidenceIds. Empty evidence references are permitted only for an explicitly
bound missing-evidence result, not an estate-wide wildcard. Cross-server and
unknown associations are rejected.

Missing required evidence always overrides a Healthy result. EvidenceQuality
checks do not count as technical evaluation. Even when the current limited
catalog reports Healthy, retain its narrow scope in every customer conclusion.
See the [report guide](report-guide.md) for scores and interpretation.
