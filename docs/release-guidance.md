# Release and repository governance guidance

- Use semantic versioning for module releases and schema versions.
- Protect the default branch and require CI plus maintainer review.
- Release bundles must include the module, supported profiles, queries, schemas, docs, dependency lock, notices, and SHA-256 checksums; never include raw evidence.
- Sign release artifacts using an approved organizational signing workflow. Verify signatures and checksums out of band.
- Do not download or execute unpinned source during an assessment.
- The package workflow uses `tools/New-HandoverPackage.ps1` and the explicit `config/packaging/customer-package.json` allowlist. It verifies checksums in an extracted ZIP and does not include internal CI/audit assets or generated evidence. Signing and branch protection still require maintainer configuration; checksum verification is not signature verification.
- `docs/HOW_TO_USE.md` and `docs/PACKAGE_GUIDE.md` are the customer/CSA entry points. `HANDOVER.json` records blocked release status and whether source inputs were clean; dirty-source previews are not commit-bound release candidates.
- Owner licensing permission, independent review of the final candidate, and customer approval remain mandatory before distribution/live use. No 17-server, production Deep Dive, or operational acceptance is authorized.
