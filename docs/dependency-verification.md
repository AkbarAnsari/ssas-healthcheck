# Dependency and source verification

Assessment-time dependencies are empty in v0.1.0; the module runs on PowerShell 7.2+ and its .NET runtime. Pester 5.7.1 and PSScriptAnalyzer 1.24.0 are development-only and pinned in `dependencies.lock.json`; CI installs those exact versions.

This means offline assessment has no additional module dependency. Live
SSAS/SQL commands depend on Microsoft SqlServer, which is not pinned in this
lock file and has no certified compatibility matrix here. The next CSA must
obtain an approved version and validate it in a representative lab before
live use; do not install an unspecified latest version or claim the development
lock proves live compatibility. See [HOW TO USE](HOW_TO_USE.md).

No Microsoft source asset is copied or adapted. Any future reuse must record the official repository, exact commit/tag, license, maintenance state, technical fit, changes, and attribution in `NOTICE.md` before implementation. Assessment runs must never download or execute unpinned code.
