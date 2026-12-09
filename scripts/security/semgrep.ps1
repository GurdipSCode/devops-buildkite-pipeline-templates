function Invoke-Semgrep {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$WorkingDirectory,

        [Parameter(Mandatory)]
        [string]$ConfigPath
    )

    & semgrep scan `
        --config $ConfigPath `
        --metrics off `
        --error `
        $WorkingDirectory

    if ($LASTEXITCODE -ne 0) {
        throw 'Semgrep security scan failed'
    }
}
