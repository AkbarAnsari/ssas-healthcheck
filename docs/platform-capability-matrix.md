# Platform Capability Matrix

| Capability | OnPremises | AzureVM | Azure Analysis Services |
|---|---:|---:|---:|
| XMLA connectivity | Supported | Supported | NotVerified |
| DMV access | Supported | Supported | NotVerified |
| Model metadata | Supported | Supported | NotVerified |
| Windows host | Supported | Supported | NotApplicable |
| Local SSAS configuration | Supported | Supported | NotApplicable |
| SQL Agent history | Supported | Supported | NotApplicable |
| Performance counters | Supported | Supported | NotApplicable |
| Azure resource metadata | NotApplicable | Supported | NotVerified |
| Azure Monitor metrics | NotApplicable | Supported | NotVerified |

Runtime permission, dependency, endpoint, and configuration checks can override
`Supported` with `PermissionDenied` or `Unavailable`.

`Supported` describes an implemented adapter decision, not a certified live
platform/version or least-privilege result. All live collection requires
representative validation. `Unsupported` means no adapter for that combination;
`NotVerified` means no adequate validation; neither a denied permission nor an
unavailable dependency is `NotApplicable`.
