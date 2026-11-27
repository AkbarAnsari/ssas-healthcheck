# Dependency and source verification

Assessment-time dependencies are empty in v0.1.0; the module runs on PowerShell 7.2+ and its .NET runtime. Pester 5.7.1 and PSScriptAnalyzer 1.24.0 are development-only and pinned in `dependencies.lock.json`; CI installs those exact versions.

No Microsoft source asset is copied or adapted. Any future reuse must record the official repository, exact commit/tag, license, maintenance state, technical fit, changes, and attribution in `NOTICE.md` before implementation. Assessment runs must never download or execute unpinned code.
