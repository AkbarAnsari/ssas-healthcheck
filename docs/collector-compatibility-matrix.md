# Collector Compatibility Matrix

| Collector | Platforms | Capability | Required inputs/dependencies | AAS decision |
|---|---|---|---|---|
| `Get-SsasHealthSSASDmvEvidence` | OnPremises, AzureVM, AAS | DmvAccess | XMLA endpoint, read permission, `Invoke-ASCmd` | NotVerified |
| `Get-SsasHealthWindowsHostEvidence` | OnPremises, AzureVM | WindowsHost | Computer name, CIM read access | NotApplicable |
| `Get-SsasHealthSSASConfigEvidence` | OnPremises, AzureVM | LocalConfiguration | Host access, config permissions | NotApplicable |
| `Get-SsasHealthWindowsPerfCounterEvidence` | OnPremises, AzureVM | PerformanceCounters | Host access, counter API | NotApplicable |
| `Get-SsasHealthSqlAgentEvidence` | OnPremises, AzureVM | SqlAgentHistory | SQL endpoint, read permission, `Invoke-Sqlcmd` | NotApplicable |
| `Get-SsasHealthAzureVMEvidence` | AzureVM | AzureResourceMetadata | VM resource ID, management token | Unsupported |
| `Get-SsasHealthAASAzureEvidence` (planned adapter) | AAS | AzureResourceMetadata | AAS resource ID, management token | NotVerified |

The JSON registry in `config/platform/collector-compatibility-v1.json` is the
runtime source; this table is a human-readable projection.

The planned AAS Azure collector is registry metadata, not an exported command;
do not attempt to invoke it. Live AAS evidence remains NotVerified. Inspect
`Get-Command -Module SSAS.HealthCheck` for installed commands and
`Get-SsasHealthPlatformCapability` for current decisions. A declared supported
platform does not certify live connectivity or permissions.
