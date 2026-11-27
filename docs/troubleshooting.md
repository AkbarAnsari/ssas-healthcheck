# Troubleshooting

- **Unsupported package schema:** use a toolkit version that explicitly supports the package schema; do not edit the schema version manually.
- **Hash or size mismatch:** treat the package as changed or damaged. Re-export from the trusted source and regenerate the manifest only at the export origin.
- **Unsafe relative path:** reject the package; do not rename a manifest path to bypass validation.
- **Missing inventory/server evidence:** confirm inventory identifiers match the `runs/<RunId>/<ServerId>/` directory and required evidence groups.
- **Invalid JSON/XML:** retain the raw file; fix the export process and produce a new package. Normalization reports malformed supported formats as errors.
- **Incomplete triage:** missing evidence always blocks Healthy. Resolve evidence gaps or record them for CSA review.
- **Report generation fails:** verify the normalized v1.0.0 JSON outputs exist and package paths are writable.
