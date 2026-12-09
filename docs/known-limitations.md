# Known limitations

1. Live SSAS on-premises and Azure VM pilot evidence is absent.
2. Controlled 17-server live validation has not run.
3. AAS is NotVerified; VM compatibility is never reused as AAS proof.
4. SSAS event_file `.xel` parser and live capture are not validated.
5. Publisher signing and signature verification are not implemented. Git commit
   identity alone does not authenticate a publisher.
6. A portable runtime can be independently hash-verified, but the collection
   workflow has not been field-tested on a locked-down host.
7. No installer/upgrade/uninstall automation has executed against a customer host.
8. Performance baselines need locale/remote and long-window validation.
9. Correlation is non-causal and limited by sample frequency, clock skew and gaps.
10. Several configuration/performance/processing rules await authoritative
    thresholds and customer context.
11. Hosted CI has not necessarily executed the current commit until a remote run
    succeeds; local validation is not equivalent to hosted validation.
12. Repository sharing is a source review handover, not production approval.
13. Shipped configuration/model rules test field existence, not tuning
    thresholds; Healthy is not a comprehensive technical assessment.
14. Baseline performance duration applies per counter, sequentially. A default
    run can exceed an hour and is not one synchronized ten-minute window.
15. Exporter total-byte checks occur after collection; there is no continuous
    disk quota, automatic impact-based abort or preflight free-space guarantee.
16. Job execution is synchronous/cooperative, not a persistent service,
    scheduler or pre-emptive cancellation mechanism.
17. Deleting internal files from the current source does not remove older
    content from Git history, other branches, issues or CI artifacts. Repository
    history/access review and licensing approval are required before sharing.
