# Offline evidence export and import

## Scope and preparation

Use a trusted toolkit and follow the [user guide](HOW_TO_USE.md) and
[repository guide](REPOSITORY_GUIDE.md) for source verification and approvals.
Use `Export-SsasHealthOfflineEvidence` to collect authorized evidence on a
customer collection host and seal it without assessment. Use
`New-SsasHealthOfflineEvidencePackage` only to seal already-staged compatible
outputs. The sealer does not collect or sanitize arbitrary third-party/SSMS
exports.

Obtain approval for the servers, evidence types, collection window, transfer,
and retention. Preserve original evidence unchanged. Hashes detect changes,
not exporter authenticity.

### Customer-run option: portable PowerShell 7.6 LTS

On an approved Windows host without PowerShell 7, stage the official portable
Windows runtime for the approved 7.6 LTS patch/architecture and an approved
source checkout through the customer's controlled transfer process. The
repository does not contain a runtime or bootstrap launcher. Keep runtime and
source outside evidence folders; obtain runtime, licensing and transfer approval.

On the staging or customer host, Windows PowerShell 5.1 or later is needed
only to use its built-in runtime checksum command. The toolkit itself requires
PowerShell 7.4+. Compare the approved runtime ZIP hash with Microsoft's
authenticated release checksum before executing it:

```powershell
Get-FileHash -LiteralPath $runtimeZip -Algorithm SHA256
```

Stop on a failure; request approved replacement media instead of changing an
expected hash. Extract the verified runtime into a new access-controlled
directory. Verify the runtime publisher signature under local policy and
launch the extracted `pwsh.exe` by absolute path with `-NoProfile`; do not
change the system PATH, install software, or bypass execution policy.
From PowerShell 7.6, verify the approved source identity and run the synthetic smoke
test in the [user guide](HOW_TO_USE.md) before approved live collection.
[Verify the optional SqlServer package](dependency-verification.md) separately
when the workflow calls `Invoke-ASCmd`. A 5.1-only host on which portable
PowerShell cannot run needs an approved 7.6 collection host instead.

## 1. Collect and export one server

On the approved collection host, import the verified module, supply approved
targets and choose a new output directory outside the toolkit:

```powershell
Export-SsasHealthOfflineEvidence `
    -Server 'synthetic-a.example.invalid\TABULAR' `
    -ComputerName 'synthetic-a.example.invalid' `
    -ServerId SYN-LAB-A -InstanceId instance-0001 -Platform OnPremises `
    -RunId export-001 -PackageRoot C:\SSAS-Work\ExportA -WhatIf
```

Replace placeholders only after authorization; remove `-WhatIf` for approved
collection. The exporter reuses the direct collector set, records sanitized
outcomes, aliases identities, seals SHA-256 hashes and verifies the package.
It does not run assessment or generate technical findings.

Inspect both returned `Status` (sealing/verification) and `CollectionStatus`
(collector outcomes). A verified seal does not prove complete collection. Run
`Test-SsasHealthEvidenceCompleteness` before accepting the scope. PowerShell
cmdlets return objects, not a process exit code; automation must explicitly
check these fields and errors.

Credentials/tokens stay in memory. SQL Agent and Azure VM opt-ins use the
runner-style parameters documented in the [direct runbook](direct-mode-runbook.md).
`MaximumOutputBytes` defaults to 1 GiB and is checked after collection, before
sealing; it is not a continuous disk quota. Plan free space and monitor the
destination. Collector-specific caps apply separately. No automatic transfer,
encryption or signing is performed.

### Alternatively stage compatible evidence

Place approved outputs under `runs\<RunId>\<ServerId>` using the supported
`host`, `ssas\dmv`, optional `ssas\config`, `jobs`, `perf`, or `azure` paths.

- Include original `host\collector-status.json` and
  `ssas\dmv\collector-status.json` alongside their payloads. Missing required
  outcome/privacy metadata is rejected; unsuccessful sources cannot satisfy
  completeness.
- Model metadata is approved TMSCHEMA XML under `ssas\dmv`, not fabricated
  `ssas\model` files.
- Optional `ssas\config\config-summary.json` is produced by
  `Get-SsasHealthSSASConfigEvidence`; do not copy `msmdsrv.ini` or log files
  into the evidence tree.
- AzureVM evidence requires versioned `azure\vm-inventory.json` and
  `azure\monitor-metrics.json`. Current direct captures also include optional
  `azure\disks.json`, `azure\network.json`, and `azure\extensions.json`; missing
  depth artifacts do not invalidate older packages, but present unsuccessful
  artifacts keep Azure completeness Incomplete.
- Evidence with earlier customer-specific collector names must be recollected
  using the current toolkit, not rewritten to match new schemas.

See the [data model](data-model.md) for status and source requirements.

## 2. Prepare the source inventory

Use exactly `ServerId,InstanceId,Platform`, with unique opaque server IDs,
nonempty instance IDs, and the intended platform. OnPremises and AzureVM
collection require separate validation; AAS is recognized but not live-verified.
Do not copy the target-bearing operator estate inventory into evidence.

With a separate source CSV, the sealer writes an aliased package inventory and
leaves the source unchanged. Raw artifact identities must already match the
expected aliases; sealing does not rewrite them. An inventory already inside
the package root must contain only the three permitted columns and opaque
`instance-####` aliases; it is not rewritten.

## 3. Seal at the trusted export origin

Import the trusted module, inspect the operation, then seal:

```powershell
Import-Module .\src\SSAS.HealthCheck\SSAS.HealthCheck.psd1 -Force -ErrorAction Stop
New-SsasHealthOfflineEvidencePackage -PackageRoot .\EvidencePack `
    -RunId assessment-001 -InventoryPath .\inventory.csv -WhatIf
New-SsasHealthOfflineEvidencePackage -PackageRoot .\EvidencePack `
    -RunId assessment-001 -InventoryPath .\inventory.csv
```

The command requires an existing staged run and refuses to overwrite package
metadata or a destination inventory. An already-present sanitized inventory
can be used in place. The command creates OfflineExport metadata and a
SHA-256 manifest, then verifies the package. It does not extract archives.
Review the minimized export before using the approved secure transfer channel.

### Optional offline SSAS configuration summary

Keep the original `msmdsrv.ini` and `msmdsrv.log` in an approved, access-
controlled input directory outside the package root. The command reads those
files without modifying them, retains only allowlisted numeric settings and
error/warning/timestamp counts, and writes the same schema as direct
collection:

```powershell
Get-SsasHealthSSASConfigEvidence `
    -IniPath .\approved-input\msmdsrv.ini `
    -LogPath .\approved-input\msmdsrv.log `
    -TimeZoneId 'UTC' `
    -ServerId SYN-LAB-A -InstanceId instance-0001 `
    -RunId assessment-001 -OutputRoot .\EvidencePack
```

`-TimeZoneId` is optional. Without a trusted zone, timezone-naive log times
remain null; ambiguous daylight-saving transitions are also left unconverted.
Blank or malformed configuration XML is reported as invalid; an available log
summary is still retained.
The source files must be outside `OutputRoot`, are size-checked, and are never
copied into a manifest or package.

## 4. Verify an existing directory

Directory import verifies in place and does not rewrite raw files or the
manifest. Completeness and assessment write derived outputs:

```powershell
$evidence = (Resolve-Path .\EvidencePack).Path
Import-SsasHealthOfflineEvidence -PackageRoot $evidence
Test-SsasHealthEvidenceCompleteness -PackageRoot $evidence
Invoke-SsasHealthBaseline -PackageRoot $evidence `
    -RulesPath .\config\rules\baseline.json
```

## 5. Import ZIP evidence through quarantine

Stage ZIP evidence in a dedicated access-controlled location. Do not execute
content from the archive or bypass the importer with blind extraction.

```powershell
Import-SsasHealthOfflineEvidenceArchive -ArchivePath .\EvidencePack.zip `
    -QuarantineRoot .\quarantine -WhatIf
$import = Import-SsasHealthOfflineEvidenceArchive -ArchivePath .\EvidencePack.zip `
    -QuarantineRoot .\quarantine
if ($import.Status -ne 'Succeeded') {
    throw 'Do not process rejected quarantine content.'
}
$evidence = $import.PackageRoot
Invoke-SsasHealthBaseline -PackageRoot $evidence `
    -RulesPath .\config\rules\baseline.json
```

Review the `quarantine-status.json` sidecar. Use the returned package path only
after success; rejected content remains isolated for review.

ZIP limits are 10,000 entries, 256 MiB per file, 1 GiB compressed and expanded
total, and a maximum 1,000:1 entry compression ratio. Traversal, unsafe Windows
path segments, links, duplicate/case-colliding paths, and file/directory
conflicts are rejected. Other archive formats are unsupported.

## 6. Check freshness when required

Agree on thresholds separately; these values are examples:

```powershell
Test-SsasHealthEvidenceFreshness -PackageRoot $evidence `
    -MaximumAgeHours 24 -MaximumClockSkewMinutes 5
```

Missing/legacy timestamps are `Unknown`, not inferred from file modification
times. Freshness does not modify completeness or triage.
For schema, privacy, hash, identity, or outcome errors, stop and preserve the
rejected package. Correct the export process at the source; never reseal an
untrusted package to conceal a failure.
