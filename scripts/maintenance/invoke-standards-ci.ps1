#requires -Version 7.4
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [ValidateSet('Preview', 'Apply')]
    [string]$Phase
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false

$root = (Resolve-Path (Join-Path $PSScriptRoot '../..')).Path
$slug = 'devops-platform-opentofu-standards-sync'
$commit = [string]$env:BUILDKITE_COMMIT
if ($env:BUILDKITE -cne 'true' -or $env:BUILDKITE_BRANCH -cne 'main' -or
    $env:BUILDKITE_PULL_REQUEST -cne 'false' -or $env:BUILDKITE_PIPELINE_SLUG -cne $slug -or
    $commit -cnotmatch '^(?:[0-9a-f]{40}|[0-9a-f]{64})$' -or
    $env:BUILDKITE_BUILD_ID -cnotmatch '^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$' -or
    $env:BUILDKITE_JOB_ID -cnotmatch '^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$') {
    throw 'Standards sync is restricted to the registered Buildkite pipeline on protected main.'
}

$helper = Join-Path $PSScriptRoot 'ci-common.ps1'
if (-not (Test-Path -LiteralPath $helper -PathType Leaf)) {
    throw 'Missing existing maintenance helper: scripts/maintenance/ci-common.ps1'
}
. $helper
$artifactHelper = Join-Path $PSScriptRoot 'standards-artifacts.ps1'
if (-not (Test-Path -LiteralPath $artifactHelper -PathType Leaf)) {
    throw 'Missing maintenance dependency: scripts/maintenance/standards-artifacts.ps1'
}
. $artifactHelper
foreach ($name in @('Get-CiMetadata','Invoke-CiBuildkite','Get-CiChecksum','Assert-CiChecksum','Set-CiGitHubCredential','Get-CiProviderSelection','Get-StandardsArtifactName','Publish-StandardsReport','Receive-StandardsPreview')) {
    if (-not (Get-Command $name -CommandType Function -ErrorAction SilentlyContinue)) {
        throw "Missing maintenance dependency: $name"
    }
}
$executables = @{}
foreach ($name in @('git','gh','python','buildkite-agent')) {
    $commands = @(Get-Command $name -CommandType Application -ErrorAction SilentlyContinue)
    if ($commands.Count -eq 0) { throw "Required executable '$name' not found on agent PATH." }
    $executables[$name] = $commands[0].Source
}
$head = @(& $executables['git'] -C $root rev-parse HEAD 2>$null)
if ($LASTEXITCODE -ne 0 -or $head.Count -ne 1 -or $head[0].Trim() -cne $commit) {
    throw 'Repository HEAD differs from the Buildkite commit.'
}
& $executables['python'] -I -B -c 'import sys; sys.exit(0 if sys.version_info >= (3,10) else 1)'
if ($LASTEXITCODE -ne 0) { throw 'Python 3.10 or later is required.' }

$roleId = [string]$env:VAULT_APPROLE_ROLE_ID
$secretId = [string]$env:VAULT_APPROLE_SECRET_ID
$work = Join-Path ([IO.Path]::GetTempPath()) ("standards-" + [guid]::NewGuid().ToString('N'))
$reportDir = Join-Path $work 'reports'
# Do not pass Vault credentials into Buildkite artifact subprocesses.
Remove-Item Env:VAULT_APPROLE_ROLE_ID,Env:VAULT_APPROLE_SECRET_ID,Env:VAULT_TOKEN -ErrorAction SilentlyContinue
$engine = Join-Path $PSScriptRoot 'standards-sync.py'
$locationPushed = $false
try {
    $null = New-Item -ItemType Directory -Path $work
    Push-Location $root
    $locationPushed = $true
    $null = New-Item -ItemType Directory -Path $reportDir -Force
    Write-Host "[INFO] Standards phase: $Phase"
    if ($Phase -eq 'Preview') {
        Write-Host '[INFO] Reading Buildkite rollout inputs.'
        $mode = Get-CiMetadata -Key 'standards-mode'
        if ($mode -cnotin @('audit','sync','reconcile')) { throw 'Invalid standards mode.' }
        $repositoryType = Get-CiMetadata -Key 'standards-repository-type'
        if ($repositoryType -cnotin @('service','module')) { throw 'Invalid repository type.' }
        $selection = Get-CiProviderSelection -Value (Get-CiMetadata -Key 'standards-providers')
        $providers = if ($selection.All) { 'all' } else { $selection.Names -join ',' }
        $scope = if ($mode -ceq 'reconcile') {
            try {
                Get-CiMetadata -Key 'standards-reconcile-paths'
            }
            catch {
                throw "Reconcile requires the submitted standards-reconcile-paths field. Do not default to all. Start a NEW main build, select Reconcile, enter the scope, and unblock the selection step. $($_.Exception.Message)"
            }
        }
        else { 'none' }
        Write-Host "[OK] Validated required rollout metadata for mode: $mode"
        $report = Join-Path $reportDir (Get-StandardsArtifactName -Phase Preview -JobId $env:BUILDKITE_JOB_ID)
        $argsList = @('--repository-type',$repositoryType,'--commit',$commit,'--work',$work,'--output',$report,'preview','--mode',$mode,'--providers',$providers,'--reconcile-paths',$scope)
        $access = 'read'
    }
    else {
        Write-Host '[INFO] Reading approved preview identity and checksum.'
        $previewJob = Get-CiMetadata -Key 'standards-preview-job'
        if ($previewJob -cnotmatch '^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$') { throw 'Invalid preview job ID.' }
        $approvedChecksum = (Get-CiMetadata -Key 'standards-approved-checksum').ToLowerInvariant()
        $downloadDir = Join-Path $work 'approved'
        if ($approvedChecksum -cnotmatch '^[0-9a-f]{64}$') { throw 'Invalid approved SHA-256.' }
        Write-Host '[INFO] Downloading the exact approved preview artifact.'
        $approvedPath = Receive-StandardsPreview -Agent $executables['buildkite-agent'] `
            -BuildId $env:BUILDKITE_BUILD_ID -PreviewJobId $previewJob `
            -Destination $downloadDir -WorkDirectory $work
        Assert-CiChecksum -Path $approvedPath -Expected $approvedChecksum
        $approved = Get-Content -LiteralPath $approvedPath -Raw | ConvertFrom-Json -AsHashtable
        if ($approved.mode -cnotin @('sync','reconcile') -or $approved.preview_failed -ne $false -or
            $approved.pipeline_slug -cne $slug -or $approved.build_id -cne $env:BUILDKITE_BUILD_ID -or
            $approved.template_commit -cne $commit -or $approved.preview_job_id -cne $previewJob) {
            throw 'The approved preview belongs to a different or unsuccessful build.'
        }
        $repositoryType = [string]$approved.repository_type
        if ($repositoryType -cnotin @('service','module')) { throw 'Invalid approved repository type.' }
        $eligibleCount = @($approved.rows | Where-Object { $_.status -ceq 'WouldCreatePR' }).Count
        if ($eligibleCount -eq 0) { throw 'No eligible approved changes.' }
        $report = Join-Path $reportDir (Get-StandardsArtifactName -Phase Apply -JobId $env:BUILDKITE_JOB_ID)
        $argsList = @('--repository-type',$repositoryType,'--commit',$commit,'--work',$work,'--output',$report,'apply','--approved',$approvedPath,'--checksum',$approvedChecksum,'--preview-job-id',$previewJob)
        $access = 'write'
    }

    Write-Host '[INFO] Required Buildkite metadata and artifact checks completed.'
    Set-CiGitHubCredential -Access $access -WorkDirectory $work -RoleId $roleId -SecretId $secretId
    $roleId = $null
    $secretId = $null
    & $executables['python'] -I -B $engine @argsList
    $exitCode = $LASTEXITCODE
    Remove-Item Env:GH_TOKEN -ErrorAction SilentlyContinue
    if ($exitCode -ne 0 -or -not (Test-Path -LiteralPath $report -PathType Leaf)) {
        throw 'Standards engine failed before generating a report.'
    }

    Publish-StandardsReport -Agent $executables['buildkite-agent'] -Path $report `
        -BuildId $env:BUILDKITE_BUILD_ID -JobId $env:BUILDKITE_JOB_ID -WorkDirectory $work
    $result = Get-Content -LiteralPath $report -Raw | ConvertFrom-Json -AsHashtable
    $rows = @($result.rows)
    $annotation = [System.Collections.Generic.List[string]]::new()
    $annotation.Add("## Repository standards $Phase ($repositoryType)")
    $annotation.Add('')
    if ($result.Contains('mode')) { $annotation.Add("Operation: **$($result.mode)**") }
    if ($result.Contains('reconcile_paths') -and @($result.reconcile_paths).Count -gt 0) {
        $annotation.Add("Reconciliation scope: $($result.reconcile_paths -join ', ')")
    }
    if ($result.diagnostic) { $annotation.Add([string]$result.diagnostic) }
    foreach ($row in $rows) {
        $annotation.Add("- **$($row.provider)** : $($row.status)")
        Write-Host "$($row.provider) : $($row.status)"
        if ($row.Contains('files')) {
            foreach ($change in @($row.files)) {
                $annotation.Add("  - $($change.action): $($change.path)")
                if ($change.Contains('reconcile_reason')) {
                    $annotation.Add("    - Replaces conflicting managed content: $($change.reconcile_reason)")
                    Write-Host "  $($change.action): $($change.path)"
                }
            }
            foreach ($item in (@($row.conflicts) + @($row.deferred))) {
                $annotation.Add("  - $($item.path): $($item.reason)")
            }
        }
        if ($row.Contains('pull_request') -and $row.pull_request) {
            $annotation.Add("  - $($row.pull_request)")
        }
        if ($row.Contains('message') -and $row.message) {
            $annotation.Add("  - $($row.message)")
        }
    }
    $annotation.Add('')
    $annotation.Add("Artifact: $([IO.Path]::GetFileName($report))")

    if ($Phase -eq 'Preview') {
        $hash = Get-CiChecksum -Path $report
        $annotation.Add("Preview SHA-256: **$hash**")
        $failed = $result.preview_failed
        $eligible = @($rows | Where-Object { $_.status -ceq 'WouldCreatePR' })
    }
    else {
        $failed = $result.failed -or $rows.Count -ne $eligibleCount -or
            @($rows | Where-Object { $_.status -cnotin @('CreatedPR','ExistingPR') }).Count -gt 0
    }
    $style = if ($failed) { 'error' } elseif ($Phase -eq 'Preview' -and ($mode -ceq 'reconcile' -or
        @($rows | Where-Object { $_.status -cin @('Conflict','Deferred','EmptyRepository') -or @($_.deferred).Count -gt 0 }).Count -gt 0)) { 'warning' } else { 'info' }
    $null = Invoke-CiBuildkite -Arguments @('annotate','--context',"standards-$Phase",'--style',$style) -InputText ($annotation -join [Environment]::NewLine)
    if ($failed) { throw 'Standards operation reported errors. Review the artifact before retrying.' }
    if ($Phase -eq 'Preview' -and $mode -cin @('sync','reconcile') -and $eligible.Count -gt 0) {
        # Exercise the complete download and checksum handoff BEFORE approval.
        $verificationPath = Receive-StandardsPreview -Agent $executables['buildkite-agent'] `
            -BuildId $env:BUILDKITE_BUILD_ID -PreviewJobId $env:BUILDKITE_JOB_ID `
            -Destination (Join-Path $work 'verified-preview') -WorkDirectory $work
        Assert-CiChecksum -Path $verificationPath -Expected $hash
        Write-Host '[OK] Preview artifact round-trip SHA-256 verified.'
        $null = Invoke-CiBuildkite -Arguments @('meta-data','set','standards-preview-job',$env:BUILDKITE_JOB_ID)
        $null = Invoke-CiBuildkite -Arguments @('pipeline','upload','.buildkite/maintenance/standards-approved.yml')
    }
    elseif ($Phase -eq 'Preview') {
        Write-Host '[OK] Read-only audit or no eligible changes. No write step uploaded.'
    }
}
finally {
    $roleId = $null
    $secretId = $null
    foreach ($name in @('GH_TOKEN','VAULT_TOKEN','VAULT_APPROLE_ROLE_ID','VAULT_APPROLE_SECRET_ID')) {
        [Environment]::SetEnvironmentVariable($name, $null, 'Process')
    }
    if ($locationPushed) { Pop-Location }
    if (Test-Path -LiteralPath $work) {
        Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
    }
}
