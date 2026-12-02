# ADR-0007: Server-isolated assessment

- Status: Accepted
- Context: Multi-server packages share a manifest and normalized output
  directory, but each server's assessment must be independent. Filtering by
  `ServerId` without verifying the association allows malformed or edited
  downstream records to mix evidence, quality state, score inputs, or findings
  between servers.
- Decision: Verified canonical evidence is partitioned by the inventory
  `ServerId` and `InstanceId` before rule evaluation. Every server receives the
  same reviewed rule catalog. Rule results are accepted downstream only when
  the server/instance pair, `EvidenceIds`, observed values, pass state, and
  reason code exactly match that server's verified partition. Completeness and
  triage documents are deterministically recomputed and compared before use.
- Decision: Rule results use `EvidenceAssociation` to distinguish verified
  same-server evidence from a server-bound missing-evidence condition. An
  empty `EvidenceIds` array is accepted only with
  `ServerBoundMissingEvidence`, a valid server/instance partition, a failed
  result, and an incomplete server completeness result. Empty evidence is
  never a wildcard and legacy RuleResults without `ServerId` or the explicit
  association field are rejected rather than migrated.
- Decision: Server-associated findings and recommendations include both
  `ServerId` and `InstanceId` and must trace to a failed RuleResult in the same
  partition. Report and estate consumers revalidate rule results, completeness,
  triage, findings, and recommendations rather than trusting prior normalized
  output.
- Consequences: A malformed cross-server association fails closed for the
  package instead of borrowing evidence or changing a decision for another
  server. The server-local score, confidence, evidence references, findings,
  and triage state remain unchanged when evidence values for a different server
  change. Validation performs deterministic recomputation at downstream
  boundaries.
- Versions: RuleResult and Completeness use `1.1.0`; findings and
  recommendations use `1.1.0` after adding explicit instance ownership.
  TriageDecision remains `1.0.0` because its serialized shape was already
  server-bound, while its runtime verification is newly fail-closed.
