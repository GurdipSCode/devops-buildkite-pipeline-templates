function Invoke-PlatformCommand {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Executable,
        [Parameter(Mandatory)][string[]]$Arguments,
        [int[]]$AllowedExitCodes = @(0),
        [switch]$Quiet
    )
    if ($Quiet) { & $Executable @Arguments *> $null }
    else { & $Executable @Arguments | Out-Host }
    $code = $LASTEXITCODE
    if ($code -notin $AllowedExitCodes) { throw "$Executable failed (exit $code)." }
    return $code
}

function Get-PlatformCommit {
    $lines = @(& git rev-parse HEAD 2>$null)
    if ($LASTEXITCODE -ne 0 -or $lines.Count -ne 1 -or $lines[0].Trim() -cnotmatch '^(?:[0-9a-f]{40}|[0-9a-f]{64})$') { throw 'Unable to resolve Git commit.' }
    return $lines[0].Trim()
}

function Get-BuildkiteValue {
    param([Parameter(Mandatory)][string]$Key)
    $lines = @(& buildkite-agent meta-data get $Key 2>$null)
    if ($LASTEXITCODE -ne 0 -or $lines.Count -ne 1 -or [string]::IsNullOrWhiteSpace($lines[0])) { throw "Missing Buildkite metadata: $Key." }
    return $lines[0].Trim()
}

function Set-BuildkiteValue {
    param([string]$Key, [string]$Value)
    $null = Invoke-PlatformCommand 'buildkite-agent' @('meta-data','set',$Key,$Value) -Quiet
}

function Assert-TrustedBuild {
    param([string]$Provider)
    if ($env:BUILDKITE -ne 'true' -or $env:BUILDKITE_BRANCH -cne 'main' -or $env:BUILDKITE_PULL_REQUEST -cne 'false') { throw 'Privileged workflow requires protected main in Buildkite.' }
    if ($env:VAULT_NAMESPACE -cnotmatch ('^DevOps/opentofu-services/' + [regex]::Escape($Provider) + '/(dev|prd)$')) { throw 'Vault namespace mismatch.' }
    if ((Get-PlatformCommit) -cne $env:BUILDKITE_COMMIT) { throw 'Build commit differs from checkout.' }
    foreach ($id in @($env:BUILDKITE_BUILD_ID,$env:BUILDKITE_JOB_ID)) {
        if ($id -cnotmatch '^[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}$') { throw 'Missing or invalid Buildkite IDs.' }
    }
}

function Assert-ReviewedLockfile {
    if (-not (Test-Path -LiteralPath '.terraform.lock.hcl' -PathType Leaf)) { throw 'Commit a reviewed .terraform.lock.hcl before running the pipeline.' }
    $null = Invoke-PlatformCommand 'git' @('ls-files','--error-unmatch','.terraform.lock.hcl') -Quiet
    $null = Invoke-PlatformCommand 'git' @('diff','--exit-code','HEAD','--','.terraform.lock.hcl') -Quiet
}
