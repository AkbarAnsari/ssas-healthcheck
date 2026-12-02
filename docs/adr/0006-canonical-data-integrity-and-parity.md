# ADR-0006: Canonical data integrity and parity

- Status: Accepted
- Context: Canonical evidence and model inventory are generated outputs, not
  independent sources of truth. A valid package manifest alone does not detect
  edits to normalized files created after import.
- Decision: Canonical evidence has a strict typed schema and retains its
  manifest EvidenceId, source hash, status, and collection provenance.
  Consumers first verify the package, then compare canonical provenance with
  the manifest and re-derive each payload from the corresponding verified raw
  artifact. Server-associated records must match both the manifest association
  and the inventory server/instance identity. Run-level artifacts may have no
  server association.
- Decision: Model inventory remains a derived projection. Before estate reports
  use it, it is recomputed from verified canonical evidence and compared with
  the persisted projection; mismatches fail closed.
- Decision: Direct and offline modes retain different collection provenance,
  but paired synthetic fixtures must produce equal semantic evidence after
  collection-mode metadata is excluded. No live target is required for parity
  tests.
- Consequences: Editing normalized canonical payloads or identity metadata
  cannot change rule or report inputs without detection. Revalidation adds
  parsing work at consumer boundaries. SHA-256 commitments detect modification
  but do not authenticate the evidence exporter.
