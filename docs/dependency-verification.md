# Dependency and source verification

## Runtime and collection dependencies

Offline assessment requires PowerShell 7.4 or later and its .NET runtime; no
additional PowerShell modules are required. PowerShell 7.4 is a compatibility
floor, not a deployment recommendation; use PowerShell 7.6 LTS for new
deployments. The Windows CI matrix checks both runtime lines. Windows PowerShell
5.1 cannot load the module. This is not a certified operating-system/runtime matrix.
The module checks JSON Schema conditional enforcement on import. If the check
fails, use an approved 7.6 LTS runtime and check for a shadowed `Test-Json`
command. Do not bypass the check.

### Optional Invoke-ASCmd collection

The [lock](../dependencies.lock.json) pins Microsoft `SqlServer` 22.4.5.1 for
live SSAS collectors using `Invoke-ASCmd`. This is not an offline assessment
dependency or a certification of SSAS/Windows compatibility. SQL Agent and
Database Engine XEvent workflows using `Invoke-Sqlcmd` still require separate
approval and lab validation. Nothing is downloaded or imported automatically.

On an approved connected staging host, acquire the exact `.nupkg` from the
[PowerShell Gallery release](https://www.powershellgallery.com/packages/SqlServer/22.4.5.1).
Retain the original package and publisher information. The pinned SHA-512
is the Gallery package digest. On both the staging and disconnected collection
hosts, verify the unchanged package before installing it:

```powershell
.\tools\Test-Dependencies.ps1 -SqlServerPackagePath .\SqlServer.22.4.5.1.nupkg
```

Use your approved offline module installation and publisher review process.
Before the authorized live SSAS run, repeat with `-VerifyInstalled`. That
switch also checks for the exact discoverable version; it does not attest
the installed bytes or which module a later command will resolve. In a clean
PowerShell 7.6 session, import the reviewed installation explicitly and
confirm `Invoke-ASCmd` resolves to the approved version and path:

```powershell
Import-Module -FullyQualifiedName @{ ModuleName = 'SqlServer'; RequiredVersion = '22.4.5.1' } -ErrorAction Stop
Get-Command Invoke-ASCmd | Select-Object Name, Version, Source, @{n='ModulePath'; e={$_.Module.Path}}
```

Do not install an unspecified latest version, bypass publisher policy, or
interpret these checks as permission to collect live evidence.

## Customer runtime check

```powershell
.\tools\Test-Dependencies.ps1 -RuntimeOnly
```

This validates the PowerShell minimum and lock/manifest contract without
requiring Pester or PSScriptAnalyzer. It does not connect to targets, download
dependencies, check live permissions or certify a customer operating system.
Use it before the [single-server smoke test](HOW_TO_USE.md#3-run-a-synthetic-offline-assessment).

## Development tools (source repository only)

[dependencies.lock.json](../dependencies.lock.json) pins:

| Tool | Required version | Purpose |
|---|---|---|
| Pester | 5.7.1 | Synthetic unit, contract, safety, and integration tests |
| PSScriptAnalyzer | 1.24.0 | Static PowerShell analysis |

Acquire modules through an approved repository or offline delivery process,
with publisher/signature/hash review. On an isolated validation workstation,
if the organization permits gallery installation:

```powershell
Install-Module Pester -RequiredVersion 5.7.1 -Scope CurrentUser
Install-Module PSScriptAnalyzer -RequiredVersion 1.24.0 -Scope CurrentUser
Import-Module Pester -RequiredVersion 5.7.1 -Force
Import-Module PSScriptAnalyzer -RequiredVersion 1.24.0 -Force
.\tools\Test-Dependencies.ps1
```

Use the approved offline process on disconnected workstations. Do not bypass
execution policy or publisher validation. The dependency check validates the
runtime and installed tool versions; it does not download them.

The source repository retains test suites, CI and contract-test runners.
Do not install development tools on a customer machine merely to use the module.

## Source reuse and supply chain

No Microsoft source asset is copied or adapted. Future reuse requires owner
approval and a record of the official repository, exact commit/tag, license,
maintenance state, technical fit, changes, and attribution in
[NOTICE.md](../NOTICE.md).

Assessment runs must never download or execute unpinned code. Authenticate
the source checkout and approved commit using the [repository guide](REPOSITORY_GUIDE.md).
