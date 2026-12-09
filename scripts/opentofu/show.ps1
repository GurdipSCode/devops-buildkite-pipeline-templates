function Export-TofuPlanJson {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$WorkingDirectory,

        [Parameter(Mandatory)]
        [string]$PlanPath,

        [Parameter(Mandatory)]
        [string]$OutputPath
    )

    $root = (Resolve-Path -LiteralPath $WorkingDirectory).Path

    $resolvedPlan = [System.IO.Path]::GetFullPath(
        $PlanPath,
        $root
    )

    $resolvedOutput = [System.IO.Path]::GetFullPath(
        $OutputPath,
        $root
    )

    if (-not (Test-Path -LiteralPath $resolvedPlan)) {
        throw 'OpenTofu plan file does not exist'
    }

    $parent = Split-Path -Parent $resolvedOutput

    New-Item `
        -ItemType Directory `
        -Path $parent `
        -Force | Out-Null

    $json = & tofu `
        "-chdir=$root" `
        show `
        -json `
        $resolvedPlan

    if ($LASTEXITCODE -ne 0) {
        throw 'OpenTofu plan conversion failed'
    }

    $json | Set-Content `
        -LiteralPath $resolvedOutput `
        -Encoding utf8NoBOM
}
