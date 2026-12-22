function Invoke-TofuApply {
    param([Parameter(Mandatory)][string]$PlanPath)
    if (-not (Test-Path -LiteralPath $PlanPath -PathType Leaf)) { throw 'Approved plan missing.' }
    $null = Invoke-PlatformCommand 'tofu' @('apply','-input=false','-no-color','-lock-timeout=60s',$PlanPath) -Quiet
    Write-Host '[OK] Approved plan applied.'
}
