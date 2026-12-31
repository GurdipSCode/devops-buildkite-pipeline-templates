#requires -Version 7.4
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [ValidateSet('Format','Validate','Lint','Checkov','Tfsec','Trivy')]
    [string]$Action
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false

function Invoke-ModuleTool {
    param([Parameter(Mandatory)][string]$Name,
          [Parameter(Mandatory)][string[]]$Arguments)
    $tool = Get-Command -Name $Name -CommandType Application -ErrorAction Stop | Select-Object -First 1
    Write-Host "[INFO] Running $Name"
    & $tool.Source @Arguments
    if ($LASTEXITCODE -ne 0) { throw "$Name failed (exit $LASTEXITCODE)." }
}

$root = (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot '..')).Path
if (@(Get-ChildItem -LiteralPath $root -File | Where-Object { $_.Extension -in @('.tf','.tofu') }).Count -eq 0) {
    throw 'No root reusable module .tf or .tofu files found.'
}
# Do not inherit service credentials or arbitrary OpenTofu CLI overrides.
# The worker itself must also be isolated from privileged deployment jobs.
foreach ($item in @(Get-ChildItem Env:)) {
    if ($item.Name -match '^(VAULT_|TF_CLI_ARGS(?:_|$)|TF_HTTP_|TF_VAR_|TF_TOKEN_|TOFU_ENCRYPTION$|TF_ENCRYPTION$)') {
        Remove-Item -LiteralPath "Env:$($item.Name)" -ErrorAction Stop
    }
}
$env:TF_IN_AUTOMATION = 'true'
$env:TF_INPUT = 'false'
$dataDirectory = Join-Path ([IO.Path]::GetTempPath()) ('module-tofu-' + [guid]::NewGuid().ToString('N'))
Push-Location -LiteralPath $root
try {
    switch ($Action) {
        Format { Invoke-ModuleTool -Name tofu -Arguments @('fmt','-check','-recursive') }
        Validate {
            $env:TF_DATA_DIR = $dataDirectory
            Invoke-ModuleTool -Name tofu -Arguments @('init','-backend=false','-input=false','-no-color')
            Invoke-ModuleTool -Name tofu -Arguments @('validate','-no-color')
        }
        Lint {
            Invoke-ModuleTool -Name tflint -Arguments @('--recursive','--init')
            Invoke-ModuleTool -Name tflint -Arguments @('--recursive')
        }
        Checkov { Invoke-ModuleTool -Name checkov -Arguments @('-d','.','--framework','terraform') }
        Tfsec { Invoke-ModuleTool -Name tfsec -Arguments @('.','--no-color') }
        Trivy { Invoke-ModuleTool -Name trivy -Arguments @('fs','--scanners','secret,misconfig','--severity','HIGH,CRITICAL','--exit-code','1','.') }
    }
    Write-Host "[OK] Module $Action completed."
}
finally {
    Pop-Location
    if (Test-Path -LiteralPath $dataDirectory) {
        Remove-Item -LiteralPath $dataDirectory -Recurse -Force
    }
    Remove-Item Env:TF_DATA_DIR -ErrorAction SilentlyContinue
}
