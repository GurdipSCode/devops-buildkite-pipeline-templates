function Invoke-TofuFormat {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$WorkingDirectory
    )

    & tofu `
        "-chdir=$WorkingDirectory" `
        fmt `
        -check `
        -recursive `
        -diff

    if ($LASTEXITCODE -ne 0) {
        throw 'OpenTofu formatting validation failed'
    }
}
