function Invoke-Conftest {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$PlanPath,

        [Parameter(Mandatory)]
        [string]$PolicyPath
    )

    if (-not (Test-Path -LiteralPath $PlanPath)) {
        throw 'Plan JSON file does not exist'
    }

    & conftest test `
        $PlanPath `
        --policy $PolicyPath

    if ($LASTEXITCODE -ne 0) {
        throw 'Infrastructure policy validation failed'
    }
}
