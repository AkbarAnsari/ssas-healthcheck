# Security policy

The toolkit processes operational evidence that may contain sensitive
infrastructure details. Treat evidence, reports, manifests, and operational
state as potentially sensitive even after data minimization.

- Never commit credentials, secrets, customer data, query text, real server names, or exported customer evidence.
- Use synthetic-only fixtures for tests.
- Preserve raw evidence and verify hashes before analysis.
- Restrict access, transfer, and retention to the customer-approved scope.
- Report suspected vulnerabilities privately to the repository maintainers; do not include evidence or secrets in a public issue.

Directory and bounded ZIP imports never execute content from an evidence
package. Hashes detect modification but do not authenticate the exporter.
The local credential-pattern check detects selected patterns only and does
not replace human review or managed secret scanning.

Baseline collection is read-only. Optional XEvents and logman captures
create/remove temporary instrumentation and require separate authorization and
privileges. See
[safety](docs/safety.md) and the
[evidence privacy model](docs/security/evidence-privacy-model.md) for controls
and limitations.
