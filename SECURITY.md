# Security policy

This repository is private and processes operational evidence that may contain sensitive infrastructure details.

- Never commit credentials, secrets, customer data, query text, real server names, or exported customer evidence.
- Use synthetic-only fixtures for tests.
- Preserve raw evidence and verify hashes before analysis.
- Treat reports and manifests as sensitive if they contain customer identifiers.
- Report suspected vulnerabilities privately to the repository maintainers; do not include evidence or secrets in a public issue.

Directory and bounded ZIP imports never execute content from an evidence package. The local CI credential-pattern check is limited and does not replace human review or managed secret scanning.
