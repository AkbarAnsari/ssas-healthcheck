# ADR-0003: Versioned generic canonical evidence

- Status: Accepted
- Decision: Canonical v1 records stable evidence identity, provenance, source hash, parsing state, and JSON/CSV/XML payloads. Unknown formats remain indexed as metadata.
- Context: The first pilot needs a common representation without pretending raw artifacts from unimplemented collectors have domain-specific semantics.
- Consequence: Domain entities such as partitions, metrics, and processing history require subsequent schema versions/normalizers; provenance remains linked to raw EvidenceIds.
