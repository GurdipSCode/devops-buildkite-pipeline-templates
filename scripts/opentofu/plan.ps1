function Invoke-TofuPlan {
    param([Parameter(Mandatory)][string]$PlanPath)
    if (Test-Path -LiteralPath $PlanPath) { throw 'Refusing to overwrite a previous plan.' }
    $code = Invoke-PlatformCommand 'tofu' @('plan','-input=false','-no-color','-lock-timeout=60s','-detailed-exitcode',"-var-file=$env:TF_VAR_FILE","-out=$PlanPath") -AllowedExitCodes @(0,2) -Quiet
    if (-not (Test-Path -LiteralPath $PlanPath -PathType Leaf) -or (Get-Item -LiteralPath $PlanPath).Length -eq 0) { throw 'OpenTofu did not create the saved plan.' }
    Write-Host "[OK] Saved plan created (exit $code)."
}
