#requires -Version 7.2

param(
    [Parameter(Mandatory)]
    [ValidateSet('plan','apply')]
    [string]$Action
)

$ErrorActionPreference = 'Stop'

foreach ($file in @(
    'vault/auth',
    'vault/secrets',
    'vault/revoke',
    'backends/lynx/lynx',
    'opentofu/init',
    'opentofu/validate',
    'opentofu/plan',
    'opentofu/apply'
)) {
    . (Join-Path $PSScriptRoot "$file.ps1")
}

$manifest = Get-Content -Raw .buildkite/secrets.json |
    ConvertFrom-Json

$injected = [System.Collections.Generic.List[string]]::new()
$sessionToken = $null

try {
    $sessionToken = Connect-DeploymentVault

    Import-DeploymentSecrets $manifest $injected

    Assert-LynxBackend

    Invoke-TofuInit

    if ($Action -eq 'plan') {
        Invoke-TofuValidate
        Invoke-TofuPlan
    }
    else {
        Invoke-TofuApply
    }
}
finally {
    Disconnect-DeploymentVault $sessionToken

    foreach ($name in $injected) {
        Remove-Item "Env:$name" -ErrorAction SilentlyContinue
    }
}
