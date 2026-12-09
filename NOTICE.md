# Notices and attribution

No third-party source code or Microsoft sample code is currently copied or
adapted. Offline assessment uses PowerShell/.NET runtime APIs without additional
modules. Live SSAS/SQL collection requires a separately approved Microsoft
`SqlServer` module; use of its interfaces does not mean its source is included.
Development tools are pinned in
[dependencies.lock.json](dependencies.lock.json) and are not required for
offline evidence processing.

## Microsoft reference for the SSAS XEvents candidate

[AsXEventSample](https://github.com/microsoft/Analysis-Services/tree/39a0091711df3002bb1cfdefcba610b47f895bc2/AsXEventSample)
was reviewed at commit `39a0091711df3002bb1cfdefcba610b47f895bc2`.
Copyright (c) 2016 Microsoft; [MIT License](https://github.com/microsoft/Analysis-Services/blob/39a0091711df3002bb1cfdefcba610b47f895bc2/LICENSE).
The Azure Analysis Services sample demonstrates `event_stream`, not a bounded
SSAS `event_file` target or payload suppression. The toolkit candidate is an
independent implementation; no sample code, XMLA, or binaries are included.
[Microsoft's SSAS guide](https://learn.microsoft.com/analysis-services/instances/monitor-analysis-services-with-sql-server-extended-events)
names `event_file` but illustrates XMLA with `asynchronous_file_target`.
The candidate remains non-deployable until a supported SSAS build verifies
rollover enforcement and suppression of implicit fields such as `TextData`.

No open-source license has been selected. Do not redistribute the repository
or a toolkit package, or add adapted assets, until the repository owner approves
the licensing and attribution terms. See
[dependency verification](docs/dependency-verification.md) for source-reuse
and dependency controls.
