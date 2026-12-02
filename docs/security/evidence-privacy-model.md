# Evidence privacy model

## Trust boundary and policy

Raw source responses and customer-exported packages are untrusted. The
versioned policy in `config/privacy/privacy-policy-v1.json` and the rowset
allowlists in `config/privacy/rowset-field-allowlists-v1.json` are the
authoritative collection/privacy contract. Direct collectors select only
approved properties where the source query supports projection, then minimize
and structurally transform responses in memory before writing. Offline import
verifies the package commitment and artifact hashes before validating the same
allowlists, schemas, and content detectors. Unknown direct DMV fields are
removed; unknown offline fields and unsupported evidence paths fail closed.
Sensitive content in allowed fields fails validation or is replaced with the
non-reversible marker `[REDACTED]`. No raw source response is logged.

Each retained DMV field has a justification in the allowlist. `ReportFields`
and `LogFields` are explicit per-rowset permissions; they are empty for all
DMV fields. Reports may use only separately reviewed, minimized projections,
such as aggregate model counts. Logs contain fixed event/status data and
opaque IDs only. `ServerId` and `RunId` must be operator-assigned opaque
identifiers, not hostnames, customer names, or other source-system labels.
Instance and catalog identifiers are replaced with opaque aliases. SQL Agent
job IDs are mapped to aliases in memory. Credentials are accepted only in
memory for explicitly approved connections and are never serialized.

## Sensitive source types

The policy treats credentials, passwords, bearer tokens, JWT-like values,
client secrets, API/access keys, SAS tokens, private keys, credential-bearing
URLs, connection strings, usernames, email addresses, IPv4/IPv6 addresses, and
UNC paths as sensitive. It also excludes server/database endpoints, customer
object names, model/table/column/measure/partition names, query/command text,
DAX/MDX/SQL/XMLA expressions, job commands, free-form errors, file paths,
hostnames, IP/network identifiers, session identities, report/application
names, tags, and unexpected embedded secrets unless a reviewed requirement
specifically permits a minimized value.

The SSAS DMV contract retains only fields in the versioned allowlist. Catalog
names are used transiently to assign opaque aliases; names, expressions,
connection strings, command text, and unreviewed DMV columns are not written.
Windows host evidence is assembled from fixed CIM property lists. SQL Agent
queries no longer request job, category, or schedule names or step commands.
Azure evidence is projected to reviewed VM and metric fields; resource IDs,
tags, dimensions, response bodies, and request headers are not persisted.

## Leakage locations and threats

| Location | Threats considered | Control |
|---|---|---|
| Raw evidence and temporary files | Unexpected DMV columns, connection strings under misleading keys, query/command text, tags, paths, or exception payloads | Project at collection time; strict schemas and offline privacy validation; bounded temporary files are removed on failure |
| Manifests and package metadata | Sensitive command text, source identifiers, sensitive filenames, or invalid privacy claims | Store fixed command IDs, safe relative paths, hashes, opaque IDs, and policy/result/count metadata only; revalidate claims against content |
| Canonical data and reports | Raw payload copying, sensitive names, or free-form recommendations echoing source text | Canonical values are derived only from validated evidence; report fields come from reviewed projections; dynamic content is escaped |
| Logs and test output | Full exceptions, request/response bodies, synthetic canaries echoed in failures | Fixed error categories/reason codes; detectors report IDs and paths, never matched values; tests assert the same safe failure contract |
| CI outputs, archives, and uploads | A failed test or job publishes unsanitized evidence | Synthetic-only fixtures; repository scanner; allowlisted closure artifact upload only after validation; generated evidence is checked before use |
| Offline packages | Extra columns or unsupported evidence evade collector controls | Verify package commitment and hashes first, then require known paths/schemas, allowlists, and content checks; never execute imported files |
| Paths and names | Host/customer labels leak through directory or filename metadata | Run, server, instance, and catalog path segments use constrained opaque identifiers; path content is scanned |

Threat scenarios explicitly covered include a secret in an unexpected DMV
column, a connection string under an innocuous field name, credentials embedded
in a URL or query canary, an exception echoing a command, an unapproved offline
column, a manifest path or command field exposing source details, a report
rendering raw payload text, and a test failure printing a synthetic canary.
The scanner identifies only configured patterns; absence of a match is not
proof that arbitrary customer data is absent.

## Detection and failure behavior

Content detectors return stable detector IDs and severity. A validation error
includes the artifact-relative path when safe, the field path, detector ID, and
policy version; it excludes matched text. If a sensitive canary occurs in the
path itself, the path is omitted from the error. A rejected or malformed
artifact cannot receive `Succeeded`, satisfy evidence completeness, or lead to
`Healthy`. Privacy validation is repeated at package import, manifest
generation, and assessment output boundaries.

The scanner deliberately avoids treating every GUID or long string as a
secret. Configured content detectors are a secondary safeguard and do not
replace structural allowlists, least-privilege collection, or human review.
The privacy contract does not authenticate the evidence exporter, prevent a
privileged source from returning misleading values, or guarantee that all
possible secrets can be recognized.
