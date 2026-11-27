# ADR-0004: Minimal structured assessment logging

- Status: Accepted
- Decision: Offline baseline orchestration appends versioned JSONL lifecycle records under the package's `logs/assessment.jsonl`. Records contain only UTC time, run ID, a fixed event name, and a fixed status. Logging failures are surfaced.
- Context: Operators need a machine-readable audit of assessment progress without placing credentials, exception messages, input paths, or raw evidence in logs.
- Consequence: The log is operational output, not raw evidence or a signed audit trail. Run IDs must not contain secrets. Other collector and estate status files are separate and have not been migrated to JSONL.
