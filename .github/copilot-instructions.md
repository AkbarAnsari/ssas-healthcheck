# Repository instructions

- PowerShell 7.2+; follow existing advanced-function and comment-based help patterns.
- Keep evidence input read-only; never execute imported artifacts.
- Validate all evidence paths, hashes, schemas, and rule operators explicitly.
- Never infer Healthy when required evidence is absent or invalid.
- Rules are declarative data only; never use `Invoke-Expression` or execute fix text.
- Use only synthetic examples and keep customer evidence out of source control.
