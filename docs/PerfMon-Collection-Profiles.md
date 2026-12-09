# Performance collection profiles

The runtime catalog is
[sampling-profiles-v1.json](../config/perf/sampling-profiles-v1.json).
Profiles are collection defaults, not health thresholds.

| Profile | Duration | Interval | Declared maximum JSON size |
|---|---:|---:|---:|
| Baseline | 600 s | 15 s | 8 MiB |
| ShortDiagnostic | 120 s | 5 s | 4 MiB |
| DeepDive | 600 s | 15 s | 8 MiB |

## Baseline counter series

`Get-SsasHealthWindowsPerfCounterEvidence` reads seven Windows CPU, memory,
queue and disk counters. It retains the full returned series rather than two
one-second snapshots. Use `SamplingProfile`, `DurationSeconds` (2-3600) and
`SampleIntervalSeconds` (1-60); interval must divide duration.

**Counters are collected sequentially. Duration applies per counter.** With
the default profile a live baseline can take approximately an hour or more;
it is not a synchronized ten-minute view across all counters. Direct baseline
and exporter entry points currently do not expose baseline profile overrides.
For explicitly approved short experiments use the low-level collector in an
appropriate staging run, not edits to global policy.

The baseline collector does not enforce the profile's `MaximumOutputBytes` as
a continuous disk limit or apply `IncludeSSASCounters`. It uses Windows
counters only. Plan free space and run window before approved live use.

## Deep Dive

`Get-SsasHealthWindowsDeepDivePerfMonEvidence` requires an existing unsealed
Direct staging package, matching inventory, `-ApproveDeepDive` and confirmation.
`-WhatIf` still validates staging inputs. See the [direct runbook](direct-mode-runbook.md#bounded-exception-driven-deep-dive).

- Low-level `Get-Counter`: profile defaults above; explicit duration 2-3600 s,
  interval 1-60 s, JSON output cap 64 KiB-8 MiB.
- SSAS counters require `-IncludeSSASCounters -PerfMonInstanceName <instance>`.
  The catalog's inclusion flag alone does not turn them on.
- `-CaptureMethod Logman`: local host only; requires `PerfMonInstanceName`,
  includes SSAS counters and uses temporary BLG/CSV conversion. Its helper
  permits at most 300 seconds, so override the 600-second profile default
  explicitly, for example `-DurationSeconds 30 -SampleIntervalSeconds 1`.
- Direct-baseline `DeepDive*` options retain their shorter defaults: 30 s,
  1-second interval, 1 MiB output, maximum duration 300 seconds.

Individual measurements retain UTC observation times, counter identity, unit,
value and source status; missing/failed samples remain visible. Captures are
not proof that resource pressure was absent.

Cancellation is cooperative between synchronous reads and waits. It does not
pre-empt an in-flight provider call. Owned logman cleanup runs in `finally`;
cleanup errors prevent publication. English counter paths and remote behavior
require representative Windows/SSAS lab validation.
