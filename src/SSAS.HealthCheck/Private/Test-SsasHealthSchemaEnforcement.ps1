function Test-SsasHealthSchemaEnforcement {
    [CmdletBinding()]
    param()

    $schema = '{"$schema":"https://json-schema.org/draft/2020-12/schema","if":{"const":false},"then":{"const":true}}'
    if (-not (Test-Json -Json 'true' -Schema $schema -ErrorAction Stop)) {
        throw 'PowerShell JSON Schema validator rejected the valid capability probe.'
    }

    try {
        $null = Test-Json -Json 'false' -Schema $schema -ErrorAction Stop
    }
    catch {
        if ($_.FullyQualifiedErrorId -like 'InvalidJsonAgainstSchema*,Microsoft.PowerShell.Commands.TestJsonCommand') {
            return
        }
        throw
    }
    throw 'PowerShell JSON Schema validator did not enforce the if/then capability probe. Use a supported PowerShell runtime.'
}
