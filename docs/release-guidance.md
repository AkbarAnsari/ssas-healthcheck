# Release and repository governance guidance

- Use semantic versioning for module releases and schema versions.
- Protect the default branch and require CI plus maintainer review.
- Release bundles must include the module, supported profiles, queries, schemas, docs, dependency lock, notices, and SHA-256 checksums; never include raw evidence.
- Sign release artifacts using an approved organizational signing workflow. Verify signatures and checksums out of band.
- Do not download or execute unpinned source during an assessment.
- The package workflow is a first draft; signing and repository branch protection must be configured by maintainers.
