#requires -Version 7.2
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [ValidateSet('upload','format','lint','checkov','trivy','validate','test',
        'plan-checked','apply-approved','drift','compliance')]
    [string]$Action
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false
$root = Split-Path -Parent $PSScriptRoot
$settings = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'service.json') -Raw | ConvertFrom-Json -AsHashtable
if ($settings.provider -cnotmatch '^[a-z][a-z0-9-]{0,62}$') { throw 'Invalid provider.' }

function Invoke-CheckedNative {
    param([string]$Executable, [string[]]$Arguments)
    & $Executable @Arguments
    if ($LASTEXITCODE -ne 0) { throw "$Executable failed (exit $LASTEXITCODE)." }
}

Push-Location -LiteralPath $root
$templateRoot = $null
try {
    if ($Action -eq 'upload') {
        if ($env:BUILDKITE -ne 'true') { throw 'Pipeline upload requires Buildkite.' }
        $trustedMain = $env:BUILDKITE_BRANCH -ceq 'main' -and $env:BUILDKITE_PULL_REQUEST -ceq 'false'
        $mode = $env:PLATFORM_PIPELINE_MODE
        if ([string]::IsNullOrWhiteSpace($mode)) {
            $mode = if ($trustedMain) { 'deploy' } else { 'validate' }
        }
        if ($mode -cnotin @('validate','deploy','drift','compliance')) { throw 'Unknown pipeline mode.' }
        if (-not $trustedMain -and $mode -ne 'validate') { throw 'Privileged mode requires protected main.' }
        if ($mode -ne 'validate') {
            foreach ($name in @('VAULT_ADDR','VAULT_NAMESPACE','VAULT_ROLE_ID_SECRET_KEY','VAULT_SECRET_ID_SECRET_KEY')) {
                if ([string]::IsNullOrWhiteSpace([Environment]::GetEnvironmentVariable($name))) { throw "Missing $name." }
            }
            if ($env:VAULT_NAMESPACE -cnotmatch ('^DevOps/opentofu-services/' + [regex]::Escape($settings.provider) + '/(dev|prd)$')) {
                throw 'Vault namespace does not match this service.'
            }
            foreach ($name in @('VAULT_ROLE_ID_SECRET_KEY','VAULT_SECRET_ID_SECRET_KEY')) {
                if ([Environment]::GetEnvironmentVariable($name) -cnotmatch '^[A-Za-z0-9_-]+$') { throw "Invalid secret name: $name." }
            }
        }
        $files = switch ($mode) {
            'deploy' { @('.buildkite/validate.yml','.buildkite/deploy.yml') }
            default { ".buildkite/$mode.yml" }
        }
        # Multi-file upload requires Buildkite agent >= 3.104.0.
        Invoke-CheckedNative 'buildkite-agent' (@('pipeline','upload') + @($files))
        return
    }

    # The pin must be reviewed; do not fall back to a mutable branch.
    $repository = [string]$settings.templates_repository
    $commit = [string]$settings.templates_commit
    if ($repository -cne 'https://github.com/GurdipSCode/devops-buildkite-pipeline-templates.git') {
        throw 'Unapproved shared template repository. Review the allowlist if the repo is renamed.'
    }
    if ($commit -cnotmatch '^(?:[0-9a-f]{40}|[0-9a-f]{64})$') { throw 'Set templates_commit to the reviewed full Git SHA.' }
    $templateRoot = Join-Path ([IO.Path]::GetTempPath()) ('opentofu-templates-' + [guid]::NewGuid().ToString('N'))
    $env:GIT_TERMINAL_PROMPT = '0'
    Invoke-CheckedNative 'git' @('clone','--quiet','--no-checkout','--',$repository,$templateRoot)
    Invoke-CheckedNative 'git' @('-C',$templateRoot,'checkout','--quiet','--detach',$commit)
    $resolved = @(& git -C $templateRoot rev-parse HEAD)
    if ($LASTEXITCODE -ne 0 -or $resolved.Count -ne 1 -or $resolved[0].Trim() -cne $commit) { throw 'Template checkout mismatch.' }
    & (Join-Path $templateRoot 'scripts/run.ps1') -Action $Action -Provider $settings.provider -TemplateCommit $commit
}
finally {
    if ($templateRoot -and (Test-Path -LiteralPath $templateRoot)) { Remove-Item -LiteralPath $templateRoot -Recurse -Force }
    Pop-Location
}
