# Reusable SSAS Monitoring Guidance

## OnPremises and Azure VM

Retain bounded monitoring definitions for:

- Windows processor, available memory, page rate, processor queue
- Physical disk read/write latency and queue
- SSAS lock waits, memory/quota, processing rows and partitions
- SSAS query count, busy threads, job queue and reliability counters
- SQL Agent processing starts, outcomes and duration
- DMV session/command/lock snapshots only during approved windows

Use the reviewed `Baseline` (600 s, 15 s) and `DeepDive` profiles as collection
defaults. Monitoring platforms must preserve UTC and source-clock uncertainty.
Baseline counters are sampled sequentially, not in a synchronized window.
The [profile guide](../PerfMon-Collection-Profiles.md) distinguishes catalog
defaults, low-level commands, runner overrides and SSAS/logman opt-ins.

## Azure VM additions

Retain Azure Monitor Percentage CPU, network, disk bytes and disk operation
metrics with the approved VM resource identity. Do not replace host PerfMon with
Azure metrics; they are complementary and can have different frequency/delay.

## Azure Analysis Services

Use Azure resource metadata and Azure Monitor only through a validated adapter.
Windows host, local configuration, performance counters and SQL Agent are
`NotApplicable`. XMLA/DMV, metric and AAS `.xel` compatibility remain
`NotVerified` until live validation. Do not copy SSAS-on-VM assumptions.

## Alerting interpretation

Monitoring definitions report observations. Assessment thresholds, peer
baselines and root-cause inferences require reviewed rules and correlation.
Alerts should include source, window, unit, collection status and evidence
reference; absence of samples is not success.
