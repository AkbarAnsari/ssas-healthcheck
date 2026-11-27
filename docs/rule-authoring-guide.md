# Rule authoring

Rules are JSON data only. The initial evaluator accepts `EvidenceKindPresent` and `EvidenceCountAtLeast`; all IDs must be unique, and only `Informational`, `Low`, `Medium`, `High`, and `Critical` severities are accepted by triage.

Executable expressions, script blocks, PowerShell, SQL/XMLA, `Fix` fields, and remediation text are not supported. Add new operators only with explicit input validation, negative/security tests, and a documented meaning for severity and EvidenceId linkage.
