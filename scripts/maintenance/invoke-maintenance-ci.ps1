#requires -Version 7.4
[CmdletBinding()]
param(
    [Parameter(Mandatory)][ValidateSet('Audit','Initialize','Update')][string]$Mode,
    [Parameter(Mandatory)][ValidateSet('Audit','Preview','Apply')][string]$Phase
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false
. (Join-Path $PSScriptRoot 'ci-common.ps1')

if (($Mode -eq 'Audit') -ne ($Phase -eq 'Audit')) {
    throw 'Invalid maintenance mode and phase.'
}

# Capture AppRole material only in PowerShell memory before invoking any
# native command. Transient GitHub credentials must come from Vault.
$roleId = [string]$env:VAULT_APPROLE_ROLE_ID
$secretId = [string]$env:VAULT_APPROLE_SECRET_ID
Remove-Item Env:VAULT_APPROLE_ROLE_ID,Env:VAULT_APPROLE_SECRET_ID,Env:VAULT_TOKEN,Env:GH_TOKEN,Env:GITHUB_TOKEN,Env:GH_ENTERPRISE_TOKEN,Env:GITHUB_ENTERPRISE_TOKEN -ErrorAction SilentlyContinue

$repositoryRoot = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
$commit = Assert-CiBuildContext -Mode $Mode -Root $repositoryRoot
$work = Join-Path ([IO.Path]::GetTempPath()) ('maintenance-ci-' + [guid]::NewGuid().ToString('N'))
$null = New-Item -ItemType Directory -Path $work
$locationPushed = $false

function Invoke-CiRollout {
    param(
        [Parameter(Mandatory)]$Selection,
        [ValidateSet('service','module')][string]$RepositoryType = 'service',
        [Parameter(Mandatory)][string[]]$Environment,
        [switch]$AllowIncomplete,
        [switch]$Apply,
        [System.Collections.IDictionary]$ExpectedBaseCommits
    )
    $entryPoints = @{
        Audit = 'audit-template-versions.ps1'
        Initialize = 'initialize-service-repository.ps1'
        Update = 'update-service-pipelines.ps1'
    }

    $arguments = @{
        TemplateCommit = $commit
        Owner = 'GurdipSCode'
        Environment = $Environment
    }
    if ($Mode -ne 'Initialize') { $arguments['RepositoryType'] = $RepositoryType }
    if ($Selection.All) {
        $arguments['All'] = $true
    }
    elseif ($Mode -eq 'Initialize') {
        $arguments['Provider'] = [string]$Selection.Names[0]
    }
    else {
        $arguments['Provider'] = [string[]]$Selection.Names
    }
    if ($Mode -ne 'Audit') {
        if ($AllowIncomplete) { $arguments['AllowIncomplete'] = $true }
        if ($Apply) { $arguments['Apply'] = $true }
        if ($null -ne $ExpectedBaseCommits) { $arguments['ExpectedBaseCommits'] = $ExpectedBaseCommits }
    }

    $rows = [System.Collections.Generic.List[object]]::new()
    $failed = $false
    $diagnostic = ''
    try {
        # Buildkite jobs must see the actual executable through their service
        # account PATH. Do not rely on an interactive administrator's PATH.
        foreach ($tool in @('git', 'gh')) {
            $available = @(Get-Command -Name $tool -CommandType Application -ErrorAction SilentlyContinue)
            if ($available.Count -eq 0) {
                throw "[maintenance] Required executable '$tool' was not found in the Buildkite agent PATH. Install it on the agent and restart its service."
            }
            Write-Host "[OK] Required executable available: $tool"
        }

        & (Join-Path $PSScriptRoot $entryPoints[$Mode]) @arguments | ForEach-Object {
            # Preserve the maintenance scripts' structured, sanitized report rows.
            $rows.Add($_)
        }
    }
    catch {
        $failed = $true
        $diagnostic = if ($_.Exception.Message.StartsWith('[maintenance] ', [StringComparison]::Ordinal)) {
            $_.Exception.Message.Substring('[maintenance] '.Length)
        } else {
            # Keep the underlying exception message, invocation text, full
            # paths and native stderr out of logs. They may contain secrets.
            $errorType = $_.Exception.GetType().Name
            $category = [string]$_.CategoryInfo.Category
            $locations = @(
                foreach ($match in [regex]::Matches(
                    [string]$_.ScriptStackTrace,
                    '(?i)(?<file>maintenance-common|audit-template-versions|initialize-service-repository|update-service-pipelines|invoke-maintenance-ci|ci-common)\.ps1:\s*line\s+(?<number>[0-9]{1,7})'
                )) {
                    "$($match.Groups['file'].Value).ps1:$($match.Groups['number'].Value)"
                }
            )
            $where = if ($locations.Count -gt 0) {
                ($locations | Select-Object -First 4) -join ' -> '
            } else { 'source location unavailable' }

            "Unexpected maintenance failure. Type: $errorType; category: $category; location: $where."
        }
        Write-Warning $diagnostic
    }
    [pscustomobject]@{ Rows = $rows.ToArray(); Failed = $failed; Diagnostic = $diagnostic }
}

function Publish-CiReport {
    param([string]$Name, [Parameter(Mandatory)]$Data)
    $path = Join-Path $work $Name
    ConvertTo-Json -InputObject $Data -Depth 20 |
        Set-Content -LiteralPath $path -Encoding utf8NoBOM
    # Upload exactly this file, not an entire workspace or raw API response.
    $null = Invoke-CiBuildkite -Arguments @('artifact', 'upload', $Name)
    return $path
}

function Show-CiResult {
    param([AllowEmptyCollection()][object[]]$Rows, [string]$Context, [string]$Checksum = '')
    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add("### Pipeline maintenance: $Context")
    $lines.Add('')
    $lines.Add("Template commit: $commit")
    if ($Checksum) { $lines.Add("Approval checksum (SHA-256): **$Checksum**") }
    $lines.Add('')
    $lines.Add('| Repository | Status | Pull request |')
    $lines.Add('|---|---|---|')
    foreach ($row in $Rows) {
        $provider = [string]$row.Provider
        $status = [string]$row.Status
        if ($provider -cnotmatch '^[a-z][a-z0-9-]{0,62}$' -or $status -cnotmatch '^[A-Za-z]+$') {
            throw 'Invalid result row.'
        }
        $repository = [string]$row.Repository
        if ($repository -cnotmatch '^GurdipSCode/devops-terraform-(services|modules)-[a-z][a-z0-9-]{0,62}$') {
            throw 'Invalid result repository.'
        }
        $pr = [string]$row.PullRequest
        $link = if ($pr -cmatch '^https://github\.com/GurdipSCode/devops-terraform-(?:services|modules)-[a-z0-9-]+/pull/[0-9]+$') {
            "[Review PR]($pr)"
        } else { '' }
        $lines.Add("| $repository | $status | $link |")
        Write-Host "$provider : $status"
    }
    $lines.Add('')
    $lines.Add('See the JSON artifact for base commits, changed files, readiness issues and diagnostics.')
    $null = Invoke-CiBuildkite -Arguments @('annotate', '--style', 'info', '--context', "maintenance-$Context") -InputText ($lines -join "`n")
}

try {
    Push-Location -LiteralPath $work
    $locationPushed = $true

    if ($Phase -eq 'Apply') {
        # Validate the approved artifact BEFORE retrieving any GitHub write token.
        $approvedChecksum = Get-CiMetadata -Key 'maintenance-approved-checksum'
        $previewJobId = Get-CiMetadata -Key 'maintenance-preview-job'
        if ($previewJobId -notmatch '^[0-9a-f-]{36}$') { throw 'Invalid preview job identity.' }

        $null = Invoke-CiBuildkite -Arguments @(
            'artifact','download','--step',$previewJobId,'--build',$env:BUILDKITE_BUILD_ID,
            '--include-retried-jobs','maintenance-preview.json','.'
        )
        $planPath = Join-Path $work 'maintenance-preview.json'
        $planInfo = Get-Item -LiteralPath $planPath
        if ($planInfo.PSIsContainer -or $planInfo.Length -gt 10MB) {
            throw 'Invalid preview artifact.'
        }
        Assert-CiChecksum -Path $planPath -Expected $approvedChecksum
        $plan = Get-Content -LiteralPath $planPath -Raw | ConvertFrom-Json -AsHashtable -Depth 30
        if ($plan.schema_version -ne 1 -or $plan.mode -cne $Mode -or
            $plan.pipeline_slug -cne $env:BUILDKITE_PIPELINE_SLUG -or
            $plan.build_id -cne $env:BUILDKITE_BUILD_ID -or
            $plan.preview_job_id -cne $previewJobId -or
            $plan.template_commit -cne $commit -or
            $plan.allow_incomplete -isnot [bool] -or
            $plan.preview_failed -ne $false) {
            throw 'Preview is not from this pipeline, build, mode and template commit.'
        }
        $repositoryType = [string]$plan.repository_type
        if ($repositoryType -cnotin @('service','module') -or ($Mode -eq 'Initialize' -and $repositoryType -cne 'service')) { throw 'Invalid approved repository type.' }
        $prefix = if ($repositoryType -eq 'module') { 'devops-terraform-modules-' } else { 'devops-terraform-services-' }
        $environment = @($plan.environment)
        if ($environment.Count -lt 1 -or $environment.Count -gt 2 -or
            @($environment | Where-Object { $_ -cnotin @('dev','prd') }).Count -gt 0 -or
            @($environment | Sort-Object -Unique).Count -ne $environment.Count) {
            throw 'Invalid approved environment selection.'
        }
        $allowIncomplete = [bool]$plan.allow_incomplete
        $approvedRows = @(Get-CiEligibleRows -Rows @($plan.rows) -AllowIncomplete:$allowIncomplete)
        if ($approvedRows.Count -eq 0) { throw 'No approved repositories are eligible for PR creation.' }
        $names = @($approvedRows | ForEach-Object { [string]$_.Provider } | Sort-Object -Unique)
        if ($names.Count -ne $approvedRows.Count -or ($Mode -eq 'Initialize' -and $names.Count -ne 1)) {
            throw 'Invalid or duplicate approved providers.'
        }
        $selection = [pscustomobject]@{ All = $false; Names = $names }
        $baseCommits = @{}
        foreach ($row in $approvedRows) {
            if ($row.Repository -cne "GurdipSCode/$prefix$($row.Provider)" -or
                $row.TargetCommit -cne $commit) {
                throw 'Approved repository or template identity does not match.'
            }
            $baseCommits[[string]$row.Provider] = [string]$row.BaseCommit
        }

        Set-CiGitHubCredential -Access write -WorkDirectory $work -RoleId $roleId -SecretId $secretId
        $roleId = $null; $secretId = $null
        $recheck = Invoke-CiRollout -Selection $selection -RepositoryType $repositoryType -Environment $environment `
            -AllowIncomplete:$allowIncomplete -ExpectedBaseCommits $baseCommits
        if ($recheck.Failed) {
            Remove-Item Env:GH_TOKEN -ErrorAction SilentlyContinue
            $null = Publish-CiReport -Name 'maintenance-recheck.json' -Data $recheck
            throw 'Revalidation failed. No PR creation started.'
        }
        Assert-CiPreviewRows -Approved $approvedRows -Current $recheck.Rows

        Write-Host '[OK] Approved SHA, target set, provider base commits and readiness verified.'
        $result = Invoke-CiRollout -Selection $selection -RepositoryType $repositoryType -Environment $environment `
            -AllowIncomplete:$allowIncomplete -ExpectedBaseCommits $baseCommits -Apply
        Remove-Item Env:GH_TOKEN -ErrorAction SilentlyContinue
        $null = Publish-CiReport -Name 'maintenance-apply.json' -Data $result
        Show-CiResult -Rows $result.Rows -Context 'apply'
        if ($result.Failed -or $result.Rows.Count -ne $approvedRows.Count -or
            @($result.Rows | Where-Object { $_.Status -cnotin @('PRCreated','DraftPRCreated','ExistingRolloutBranch') }).Count -gt 0) {
            throw 'Not every approved operation completed. Some PRs may already exist; inspect the report before rerunning.'
        }
        return
    }

    $repositoryType = if ($Mode -eq 'Update') {
        Get-CiMetadata -Key 'maintenance-repository-type'
    } elseif ($Mode -eq 'Audit' -and $env:MAINTENANCE_AUDIT_REPOSITORY_TYPE) {
        $env:MAINTENANCE_AUDIT_REPOSITORY_TYPE
    } else { 'service' }
    if ($repositoryType -cnotin @('service','module')) { throw 'Invalid repository type.' }
    Write-Host "[INFO] Repository type: $repositoryType"
    if ($Phase -eq 'Audit') {
        $selectionText = if ($env:MAINTENANCE_AUDIT_PROVIDERS) { $env:MAINTENANCE_AUDIT_PROVIDERS } else { 'all' }
        $environmentText = if ($env:MAINTENANCE_AUDIT_ENVIRONMENT) { $env:MAINTENANCE_AUDIT_ENVIRONMENT } else { 'prd' }
        $selection = Get-CiProviderSelection -Value $selectionText
        $environment = @(Get-CiEnvironmentSelection -Value $environmentText)
        $allowIncomplete = $false
    }
    else {
        $selection = Get-CiProviderSelection -Value (Get-CiMetadata -Key 'maintenance-providers') `
            -Single:($Mode -eq 'Initialize')
        $environment = @(Get-CiEnvironmentSelection -Value (Get-CiMetadata -Key 'maintenance-environment'))
        $incomplete = Get-CiMetadata -Key 'maintenance-incomplete'
        if ($incomplete -cnotin @('block','draft')) { throw 'Invalid incomplete-provider selection.' }
        $allowIncomplete = $incomplete -ceq 'draft'
    }

    Set-CiGitHubCredential -Access read -WorkDirectory $work -RoleId $roleId -SecretId $secretId
    $roleId = $null; $secretId = $null
    $result = Invoke-CiRollout -Selection $selection -RepositoryType $repositoryType -Environment $environment -AllowIncomplete:$allowIncomplete
    Remove-Item Env:GH_TOKEN -ErrorAction SilentlyContinue
    if ($Phase -eq 'Audit') {
        $report = [ordered]@{ template_commit = $commit; repository_type = $repositoryType; environment = $environment; failed = $result.Failed; diagnostic = $result.Diagnostic; rows = $result.Rows }
        $null = Publish-CiReport -Name 'maintenance-audit.json' -Data $report
        Show-CiResult -Rows $result.Rows -Context 'audit'
        if ($result.Failed) { throw 'Audit reported one or more repository errors.' }
        return
    }

    # Expand "all" only in preview. Apply never discovers additional providers.
    $plan = [ordered]@{
        schema_version = 1
        mode = $Mode
        repository_type = $repositoryType
        pipeline_slug = $env:BUILDKITE_PIPELINE_SLUG
        build_id = $env:BUILDKITE_BUILD_ID
        preview_job_id = $env:BUILDKITE_JOB_ID
        template_commit = $commit
        environment = $environment
        allow_incomplete = $allowIncomplete
        preview_failed = $result.Failed
        diagnostic = $result.Diagnostic
        rows = $result.Rows
    }
    $planPath = Publish-CiReport -Name 'maintenance-preview.json' -Data $plan
    $hash = Get-CiChecksum -Path $planPath
    Show-CiResult -Rows $result.Rows -Context 'preview' -Checksum $hash

    if ($result.Failed) { throw 'Preview reported failures. No apply is permitted.' }
    $eligible = @(Get-CiEligibleRows -Rows $result.Rows -AllowIncomplete:$allowIncomplete)
    if ($eligible.Count -eq 0) {
        if (@($result.Rows | Where-Object { $_.Status -cin @('Blocked','EmptyRepository','UseUpdate') }).Count -gt 0) {
            throw 'No eligible changes because prerequisites are missing or the wrong maintenance mode was selected.'
        }
        Write-Host '[OK] No eligible changes; no approval or write job uploaded.'
        return
    }
    $null = Invoke-CiBuildkite -Arguments @('meta-data','set','maintenance-preview-job',$env:BUILDKITE_JOB_ID)
    Write-Host "Review $($eligible.Count) eligible repository change(s). Approval checksum: $hash"

    $approvalFile = if ($Mode -eq 'Initialize') { 'initialize-approved.yml' } else { 'sync-approved.yml' }
    $approvalPath = Join-Path $repositoryRoot ".buildkite/maintenance/$approvalFile"
    if (-not (Test-Path -LiteralPath $approvalPath -PathType Leaf)) { throw 'Approval pipeline template is missing.' }
    # Record the approval/apply steps only when the dry run has eligible work.
    $null = Invoke-CiBuildkite -Arguments @('pipeline','upload',$approvalPath)
}
finally {
    $roleId = $null; $secretId = $null
    # All GitHub/Vault credentials are process-scoped. The agent launches
    # a fresh pwsh process per step.
    foreach ($name in @('GH_TOKEN','VAULT_TOKEN','VAULT_APPROLE_ROLE_ID','VAULT_APPROLE_SECRET_ID')) {
        [Environment]::SetEnvironmentVariable($name, $null, 'Process')
    }
    if ($locationPushed) { Pop-Location }
    if (Test-Path -LiteralPath $work) {
        Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
    }
}
