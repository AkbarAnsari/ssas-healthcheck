# Permissions

Directory import requires read access only and does not rewrite evidence or the
manifest. Normalization/assessment additionally write `normalized/`, `reports/`
and `logs/`; completeness/report publication may regenerate derived outputs.
Manifest creation and the OfflineExport sealer need write access to package
metadata and the new package inventory; collection needs a new/empty output
root. ZIP import writes only its bounded quarantine tree and sidecar.
One-server direct collection still requires independent review and explicit
customer approval; this preparation authorizes no live target access.

The SSAS DMV collector requires the approved Microsoft SqlServer module and read-only SSAS access to the selected server/catalogs. The Windows host collector uses read-only CIM queries. Local collection uses the current user's local CIM permissions; remote CIM collection requires customer-approved remote WMI/CIM access and may use an in-memory credential. Remote performance counter collection uses the current Windows identity and requires the appropriate read access. Optional SQL Agent collection requires the approved Microsoft SqlServer module, a verified SQL Server Database Engine instance, access to the fixed SELECT queries against `msdb`, and permission to view job metadata/history. `-SqlAgentCredential` is passed only in memory. Do not grant broad administrator permissions by default.

## Azure VM and Monitor evidence

The one-server Azure collector requires a bearer token for `https://management.azure.com/` and read access scoped to the target VM resource. The required Azure RBAC actions are `Microsoft.Compute/virtualMachines/read`, `Microsoft.Compute/virtualMachines/instanceView/read`, and `Microsoft.Insights/metrics/read`. Confirm the exact provider operations and scope in the target Azure cloud before creating a custom role; do not grant subscription-wide Reader or Contributor access by default. The collector does not create role assignments or request tokens.

The collector uses the Compute Virtual Machines Get API `2026-04-01` with `?$expand=instanceView` and the Azure Monitor Metrics List API `2023-10-01`. It reads only the selected VM's location, size, OS type, provisioning state, and power-state code, plus the allowlisted CPU, network, and disk metrics. The metrics window is at most 24 hours with a fixed five-minute interval. The in-memory SecureString token must be supplied by the caller and is used only in the Authorization header; it is not logged, included in status, or persisted in package or estate resume files. Both one-server and estate collection require an explicit `-ApproveAzureEvidence` switch and `ShouldProcess` confirmation. For estate runs, Azure requests are issued only for inventory rows marked `AzureVM` with a validated `AzureResourceId`.

Official references: [Compute Virtual Machines - Get REST API](https://learn.microsoft.com/en-us/rest/api/compute/virtual-machines/get?view=rest-compute-2026-04-01), [Azure Monitor Metrics - List REST API](https://learn.microsoft.com/en-us/rest/api/monitor/metrics/list?view=rest-monitor-2023-10-01), [supported Azure VM metrics](https://learn.microsoft.com/en-us/azure/azure-monitor/reference/supported-metrics/microsoft-compute-virtualmachines-metrics), and [Azure Compute RBAC permissions](https://learn.microsoft.com/en-us/azure/role-based-access-control/permissions/compute).

## Optional instrumentation is not read-only

XEvents creates and removes temporary SSAS traces/SQL Server sessions and
requires separately reviewed engine privileges. Baseline read permissions do
not imply capture permissions. Do not grant administrator privileges simply
to bypass failures. Have an authorized DBA determine version-specific trace/
session permissions, approved window, and recovery procedure before capture.
Cleanup failure stops publication; automated remediation is not provided.

See [HOW TO USE](HOW_TO_USE.md) for the two-server lab approval boundary.
