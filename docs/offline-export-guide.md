# Offline evidence export and import

See [HOW TO USE](HOW_TO_USE.md) for the blocked-release gate, trusted delivery,
and synthetic validation. This wrapper seals compatible evidence; it does not
collect or sanitize arbitrary third-party exports.

1. Obtain customer approval for the specific servers, evidence types, and collection window.
2. Place approved read-only outputs under `runs/<RunId>/<ServerId>/host`, `ssas/dmv`, `jobs`, `perf`, or `azure`. Include the original `host/collector-status.json` and `ssas/dmv/collector-status.json` outcome metadata alongside their payloads. SSAS model metadata is collected as DMV/TMSCHEMA XML under `ssas/dmv`; do not manufacture `ssas/model` files. AzureVM evidence uses `azure/vm-inventory.json` and `azure/monitor-metrics.json`, both with the versioned raw schemas. Missing required privacy/outcome metadata causes rejection; unsuccessful required sources cannot satisfy completeness. Hashes verify integrity, not exporter authenticity. Packages with collector identifiers from the earlier customer-specific release do not match the current schemas: retain the original evidence unchanged and collect a new package with the current version.
3. Prepare a separate three-column inventory with unique opaque `ServerId`, non-empty `InstanceId`, and `Platform` set to `OnPremises` or `AzureVM`. The sealer creates an aliased package copy without changing the source CSV; raw artifacts must already use matching aliases. An existing package-root inventory must already contain opaque `instance-####` aliases and only these three columns. Do not copy the target-bearing operator estate inventory into evidence.
4. From a trusted toolkit copy, create and verify the OfflineExport package:

   ```powershell
   New-SsasHealthOfflineEvidencePackage -PackageRoot .\EvidencePack -RunId assessment-2026-01 -InventoryPath .\inventory.csv -WhatIf
   New-SsasHealthOfflineEvidencePackage -PackageRoot .\EvidencePack -RunId assessment-2026-01 -InventoryPath .\inventory.csv
   ```

   The command requires an existing staged run with evidence beneath it, refuses to overwrite package metadata or inventory, and hashes every package artifact. It does not collect evidence or extract archives.
5. Transfer the verified package using the customer-approved secure channel. Keep source evidence files unchanged.
6. On the assessment workstation, stage ZIP archives in a dedicated access-controlled location:

   ```powershell
   Import-SsasHealthOfflineEvidenceArchive -ArchivePath .\EvidencePack.zip -QuarantineRoot .\quarantine -WhatIf
   $import = Import-SsasHealthOfflineEvidenceArchive -ArchivePath .\EvidencePack.zip -QuarantineRoot .\quarantine
   $import.PackageRoot
   ```

   Review the `quarantine-status.json` sidecar and use the returned package path only when status is `Succeeded`. Rejected content remains isolated in quarantine for review; do not process it.
7. For extracted directories, or after successful ZIP verification, run `Import-SsasHealthOfflineEvidence`, then `Test-SsasHealthEvidenceCompleteness`. If freshness is required, separately choose and supply policy thresholds:

   ```powershell
   Test-SsasHealthEvidenceFreshness -PackageRoot $import.PackageRoot -MaximumAgeHours 24 -MaximumClockSkewMinutes 5
   ```

   Missing or legacy timestamps are reported as `Unknown`; the command does not change completeness or triage.
8. Process only a verified package with `Invoke-SsasHealthBaseline`.

ZIP import enforces limits of 10,000 entries, 256 MiB per file, 1 GiB compressed and expanded total, and a 1,000:1 maximum entry compression ratio. It rejects traversal, unsafe Windows path segments, links, duplicate/case-colliding paths, and file/directory conflicts. Other archive formats are unsupported; imported files are never executed.
