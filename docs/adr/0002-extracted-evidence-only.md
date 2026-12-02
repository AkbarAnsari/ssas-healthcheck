# ADR-0002: Extract evidence archives into quarantine before import

- Status: Superseded by the bounded ZIP quarantine importer.
- Decision: Directory import remains available. ZIP packages may be extracted only by `Import-SsasHealthOfflineEvidenceArchive`, which validates paths and resource limits, rejects links and collisions, stages content in an isolated quarantine directory, and invokes the existing package verifier. Other archive formats are not supported.
- Context: Blind extraction can enable traversal, link following, file replacement, and resource exhaustion. The importer therefore performs a complete metadata preflight and bounded streaming extraction before any package is trusted.
- Consequence: Extracted packages remain in quarantine; rejected packages are retained with a sidecar status record and are not processed. Operators must use a fresh, access-controlled quarantine location and review successful package metadata before assessment.
