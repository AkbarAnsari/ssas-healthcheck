# ADR-0005: Evidence capabilities and collection status

- Status: Accepted
- Decision: Raw evidence is the collector's persisted output, including approved
  redaction, or an offline export. Model rowsets under `ssas/dmv` are raw
  model evidence; `ModelInventory` is a derived canonical projection, not a
  separate raw artifact. Never fabricate `ssas/model` files.
- Verified evidence has a safe path, matching SHA-256, valid payload, known
  source identity and a non-contradictory collector outcome. Hashes establish
  integrity, not the authenticity of an exporter or its claims.
- Artifact states are `Succeeded`, `Partial`, `Failed`, `NotApplicable`, and
  `Excluded`. Success requires a completed collector and valid output. Partial
  denotes an incomplete collector or source; Failed denotes an unusable source.
  NotApplicable requires a supported, recorded reason; Excluded is an explicit
  scope decision and cannot satisfy required evidence.
- Contradictions fail closed: Failed takes precedence over Partial, Excluded,
  NotApplicable and Succeeded, in that order. Missing and malformed outcome
  metadata is not success. Manifest exclusions require `ExclusionReason`;
  NotApplicable artifacts require `StatusReason`. Missing is a computed
  completeness result, not an artifact status.
- `config/evidence-requirements.json` maps baseline capabilities to raw source
  rowsets or file roles. All and Any are the only operators. The model
  capability accepts an approved model, table or partition rowset; connectivity
  and operational state require the catalogs and properties rowsets. Host
  configuration is required for every server; Azure VM and metrics evidence
  are additionally required for AzureVM inventory entries.
- Completeness is computed per server from successful verified sources.
  Unsupported, excluded, partial, failed or missing required sources are
  incomplete, not Healthy. Optional NotApplicable and Excluded capability
  outcomes require an explicit policy; the baseline policy defines none.
- Canonical evidence is a deterministic projection linked to verified raw
  evidence. Status is copied from and checked against the manifest; rules use
  only successful sources. Direct and offline packages use the same source
  requirements and status checks. Offline exporters must include the source
  outcome metadata (`host/collector-status.json` and
  `ssas/dmv/collector-status.json`); older packages without it fail closed.
  These outcome documents record Direct collection even when transported by
  an OfflineExport package; they are not proof of exporter authenticity.
- The legacy `ssas/model` name remains a capability identifier for existing
  rule and completeness output compatibility. It is not a raw artifact kind.
  Evidence requirements are data, never executable commands.
