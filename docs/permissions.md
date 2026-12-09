# Permissions

Directory import requires read access only and does not rewrite evidence or the
manifest. Normalization/assessment additionally write `normalized/`, `reports/`
and `logs/`; completeness/report publication may regenerate derived outputs.
Manifest creation and the OfflineExport sealer need write access to package
metadata and the new package inventory; collection needs a new/empty output
root. ZIP import writes only its bounded quarantine tree and sidecar.
Live collection requires independent review, explicit customer authorization,
and validated least-privilege access for the approved targets. Package delivery
does not itself authorize target access.

Run live collection using PowerShell 7.6 LTS on the approved Windows host.
See the [dependency guide](dependency-verification.md) for the `Invoke-ASCmd`
pin and preflight; passing it does not grant SSAS permissions.

The SSAS DMV collector requires the approved Microsoft SqlServer module and read-only SSAS access to the selected server/catalogs. The optional SSAS config/log collector reads `DataDir` and `LogDir` through a fixed SSAS properties query and needs read access to the corresponding configuration/log files; remote file reads use approved PowerShell remoting/WinRM and may use an in-memory `-WindowsCredential`. It reads at most 4 MiB of configuration and 16 MiB of log content and does not persist the raw text or paths. The Windows host collector uses read-only CIM queries. Local collection uses the current user's local CIM permissions; remote CIM collection requires customer-approved remote WMI/CIM access and may use an in-memory credential. Remote NUMA collection additionally requires approved PowerShell remoting/WinRM; the fixed remote code calls read-only Windows NUMA APIs and returns only node/group/count values. The W32Time source query uses the current Windows identity (the optional `-Credential` is not passed to `w32tm`); Microsoft documents elevated access for remote queries. If those optional queries are not authorized or available, their failures are reported and are not converted to successful evidence. The active power-plan CIM query is optional and its free-form plan name is reduced to a fixed category. Remote performance counter collection uses the current Windows identity and requires the appropriate read access. Optional SQL Agent collection requires the approved Microsoft SqlServer module, a verified SQL Server Database Engine instance, access to the fixed read-only SELECT queries against `msdb.dbo.sysjobs`, `sysjobsteps`, `sysjobschedules`, `sysschedules`, and `sysjobhistory`, and permission to view job metadata/history. Step commands and history messages are not read. History defaults to 30 SQL Server-local calendar dates and 5,000 rows per server; operators may supply an inclusive local-date range and a cap up to 10,000. `SqlAgentTimeZoneId` identifies the SQL Agent endpoint's time zone for normalized UTC history timestamps; it is not inferred from the collection host. `-SqlAgentCredential` is passed only in memory. Do not grant broad administrator permissions by default.

## Azure VM and Monitor evidence

The Azure collector requires a bearer token for `https://management.azure.com/` and read access scoped to the target VM and its referenced network interfaces. In addition to `Microsoft.Compute/virtualMachines/read`, `Microsoft.Compute/virtualMachines/instanceView/read`, and `Microsoft.Insights/metrics/read`, depth collection reads `Microsoft.Compute/virtualMachines/extensions/read` and `Microsoft.Network/networkInterfaces/read`. NICs may be in a different resource group from the VM; grant only the needed read operation at each approved resource scope. Confirm exact provider operations and scope in the target Azure cloud before creating a custom role; do not grant subscription-wide Reader or Contributor access by default. The collector does not create role assignments or request tokens.

The collector uses the Compute Virtual Machines Get API `2026-04-01` with `?$expand=instanceView`, the VM Extensions List API `2026-04-01`, Network Interface Get API `2026-03-01`, and Azure Monitor Metrics List API `2023-10-01`. It records reviewed VM fields; disk role, caching, size and managed-disk tier; NIC configuration booleans; extension publisher/type/version and provisioning state; and the allowlisted CPU, network, and disk metrics. It does not persist resource IDs, tags, IP addresses, extension names/settings, or raw response messages. The metrics window is at most 24 hours with a fixed five-minute interval. The in-memory SecureString token must be supplied by the caller and is used only in the Authorization header; it is not logged, included in status, or persisted in package or estate resume files. Both one-server and estate collection require an explicit `-ApproveAzureEvidence` switch and `ShouldProcess` confirmation. For estate runs, Azure requests are issued only for inventory rows marked `AzureVM` with a validated `AzureResourceId`.

Official references: [Compute Virtual Machines - Get REST API](https://learn.microsoft.com/en-us/rest/api/compute/virtual-machines/get?view=rest-compute-2026-04-01), [Virtual Machine Extensions - List REST API](https://learn.microsoft.com/en-us/rest/api/compute/virtual-machine-extensions/list?view=rest-compute-2026-04-01), [Network Interfaces - Get REST API](https://learn.microsoft.com/en-us/rest/api/virtualnetwork/network-interfaces/get?view=rest-virtualnetwork-2026-03-01), [Azure Monitor Metrics - List REST API](https://learn.microsoft.com/en-us/rest/api/monitor/metrics/list?view=rest-monitor-2023-10-01), [supported Azure VM metrics](https://learn.microsoft.com/en-us/azure/azure-monitor/reference/supported-metrics/microsoft-compute-virtualmachines-metrics), and [Azure Compute RBAC permissions](https://learn.microsoft.com/en-us/azure/role-based-access-control/permissions/compute).

## Optional instrumentation is not read-only

XEvents creates and removes temporary SSAS traces/SQL Server sessions and
requires separately reviewed engine privileges. Baseline read permissions do
not imply capture permissions. Do not grant administrator privileges simply
to bypass failures. Have an authorized DBA determine version-specific trace/
session permissions, approved window, and recovery procedure before capture.
Cleanup failure stops publication; automated remediation is not provided.

An approved PerfMon `Logman` Deep Dive creates, starts, stops, and deletes one
uniquely owned local Windows Data Collector Set and reads local performance
counters. The command is local-host-only and requires Windows permissions to
manage that set and read the selected counters. Have the Windows owner validate
those rights and the capture window; do not grant broad administrator access to
bypass a denied operation. `relog` converts the temporary BLG locally; neither
the BLG nor CSV is retained in the evidence package.

See the [user guide](HOW_TO_USE.md) for approval requirements and the
[direct runbook](direct-mode-runbook.md) for runner and low-level collector
approval switches. A read-only identity for one collector does not authorize
other targets or optional instrumentation.
