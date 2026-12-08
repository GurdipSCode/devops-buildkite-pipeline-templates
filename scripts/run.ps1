param([Parameter(Mandatory)][ValidateSet('plan','apply')][string]$Action)
$ErrorActionPreference = 'Stop'
function Get-VaultField($Path, $Field) {
    $value = vault kv get "-field=$Field" $Path
    if ($LASTEXITCODE -ne 0 -or !$value) { throw "Vault retrieval failed: $Path ($Field)" }
    return ($value -join "`n").Trim()
}
if ($env:DEPLOY_ENV -notmatch '^[a-zA-Z0-9_-]+$') { throw 'Invalid DEPLOY_ENV' }
if ($env:TERRAFORM_PROVIDER -ne 'octopus' -or $env:TERRAFORM_BACKEND -ne 'lynx') { throw 'Unsupported provider or backend' }
try {
    . "$PSScriptRoot/backends/lynx.ps1"
    . "$PSScriptRoot/providers/octopus.ps1"
    tofu init -input=false
    if ($LASTEXITCODE -ne 0) { throw 'Init failed' }
    if ($Action -eq 'plan') {
        tofu plan -input=false -out=tfplan
    } else {
        tofu apply -input=false tfplan
    }
    if ($LASTEXITCODE -ne 0) { throw "OpenTofu $Action failed" }
} finally {
    foreach ($name in @('TF_HTTP_USERNAME','TF_HTTP_PASSWORD','OCTOPUS_APIKEY')) {
        Remove-Item "Env:$name" -ErrorAction SilentlyContinue
    }
}
