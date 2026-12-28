#requires -Version 7.4
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [ValidateSet('Start','ApplyPipelines','PreviewStandards','ApplyStandards','Verify')]
    [string]$Phase
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false

$slug = 'devops-platform-opentofu-sync'
$root = (Resolve-Path (Join-Path $PSScriptRoot '../..')).Path
$commit = [string]$env:BUILDKITE_COMMIT
$buildId = [string]$env:BUILDKITE_BUILD_ID
$jobId = [string]$env:BUILDKITE_JOB_ID
$uuid = '^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$'
$gitSha = '^(?:[0-9a-f]{40}|[0-9a-f]{64})$'
$phaseKeys = @{
    Start = 'platform-start'; ApplyPipelines = 'platform-pipelines-apply'
    PreviewStandards = 'platform-standards-preview'; ApplyStandards = 'platform-standards-apply'
    Verify = 'platform-verify'
}
if ($env:BUILDKITE -cne 'true' -or $env:BUILDKITE_PIPELINE_SLUG -cne $slug -or
    $env:BUILDKITE_BRANCH -cne 'main' -or $env:BUILDKITE_PULL_REQUEST -cne 'false' -or
    $env:BUILDKITE_STEP_KEY -cne $phaseKeys[$Phase] -or
    $commit -cnotmatch $gitSha -or $buildId -cnotmatch $uuid -or $jobId -cnotmatch $uuid) {
    throw 'Fleet sync is restricted to the expected protected-main Buildkite job.'
}

# Credentials are held in process memory and not forwarded to artifact commands.
$roleId = [string]$env:VAULT_APPROLE_ROLE_ID
$secretId = [string]$env:VAULT_APPROLE_SECRET_ID
Remove-Item Env:VAULT_APPROLE_ROLE_ID,Env:VAULT_APPROLE_SECRET_ID,Env:VAULT_TOKEN,Env:GH_TOKEN,Env:GITHUB_TOKEN,Env:GH_ENTERPRISE_TOKEN,Env:GITHUB_ENTERPRISE_TOKEN -ErrorAction SilentlyContinue

foreach ($helper in @('ci-common.ps1','platform-sync-artifacts.ps1','platform-sync-steps.ps1')) {
    $file = Join-Path $PSScriptRoot $helper
    if (-not (Test-Path -LiteralPath $file -PathType Leaf)) { throw "Missing maintenance helper: $helper" }
    . $file
}
foreach ($dependency in @('Get-CiMetadata','Invoke-CiBuildkite','Get-CiProviderSelection',
    'Get-CiEnvironmentSelection','Get-CiEligibleRows','Assert-CiPreviewRows','Get-CiChecksum',
    'Assert-CiChecksum','Set-CiGitHubCredential','Publish-PlatformArtifact','Receive-PlatformArtifact',
    'Get-PlatformArtifactName','Publish-PlatformNextSteps')) {
    if (-not (Get-Command $dependency -CommandType Function -ErrorAction SilentlyContinue)) {
        throw "Existing maintenance dependency missing: $dependency"
    }
}
foreach ($file in @('maintenance-common.ps1','update-service-pipelines.ps1','audit-template-versions.ps1',
    'standards-sync.py','platform-standards-engine.py')) {
    if (-not (Test-Path -LiteralPath (Join-Path $PSScriptRoot $file) -PathType Leaf)) {
        throw "Missing rollout engine: $file"
    }
}
$executables = @{}
foreach ($name in @('git','gh','python','buildkite-agent')) {
    $cmd = @(Get-Command $name -CommandType Application -ErrorAction SilentlyContinue)
    if ($cmd.Count -eq 0) { throw "Required executable '$name' is missing from agent PATH." }
    $executables[$name] = $cmd[0].Source
}
$head = @(& $executables.git -C $root rev-parse HEAD 2>$null)
if ($LASTEXITCODE -ne 0 -or $head.Count -ne 1 -or $head[0].Trim() -cne $commit) {
    throw 'Repository HEAD does not match the pinned Buildkite commit.'
}
& $executables.python -I -B -c 'import sys; sys.exit(0 if sys.version_info >= (3,10) else 1)'
if ($LASTEXITCODE -ne 0) { throw 'Python 3.10+ is required.' }

$work = Join-Path ([IO.Path]::GetTempPath()) ('platform-sync-' + [guid]::NewGuid().ToString('N'))
$null = New-Item -ItemType Directory -Path $work
$locationPushed = $false
$reportsDir = Join-Path $work 'reports'
$null = New-Item -ItemType Directory -Path $reportsDir
$bridge = Join-Path $PSScriptRoot 'platform-standards-engine.py'

function New-FleetIdentity {
    return @{
        schema_version=1; pipeline_slug=$slug; build_id=$buildId; template_commit=$commit
    }
}

function Connect-FleetGitHub {
    $access = if ($Phase -cin @('ApplyPipelines','ApplyStandards')) { 'write' } else { 'read' }
    Set-CiGitHubCredential -Access $access -WorkDirectory $work -RoleId $roleId -SecretId $secretId
    $script:roleId = $null
    $script:secretId = $null
}

function Clear-FleetGitHub {
    Remove-Item Env:GH_TOKEN,Env:GITHUB_TOKEN,Env:GH_ENTERPRISE_TOKEN,Env:GITHUB_ENTERPRISE_TOKEN -ErrorAction SilentlyContinue
}

function Get-FleetReportPath {
    param([Parameter(Mandatory)][string]$Kind)
    Join-Path $reportsDir (Get-PlatformArtifactName -Kind $Kind -JobId $jobId)
}

function Write-FleetReport {
    param([Parameter(Mandatory)][string]$Kind, [Parameter(Mandatory)]$Data)
    $path = Get-FleetReportPath -Kind $Kind
    ConvertTo-Json -InputObject $Data -Depth 60 -WarningAction Stop |
        Set-Content -LiteralPath $path -Encoding utf8NoBOM
    return $path
}

function Publish-FleetReport {
    param([Parameter(Mandatory)][string]$Kind, [Parameter(Mandatory)][string]$Path)
    if ($env:GH_TOKEN) { throw 'Refusing to invoke artifact CLI while GitHub token is loaded.' }
    Publish-PlatformArtifact -Agent $executables['buildkite-agent'] -BuildId $buildId -JobId $jobId `
        -Kind $Kind -Path $Path -WorkDirectory $work
}

function Get-FleetReport {
    param(
        [Parameter(Mandatory)][ValidateSet('pipeline-preview','pipeline-apply','standards-preview','standards-apply')][string]$Kind,
        [switch]$RequireApproval
    )
    $sourceJob = Get-CiMetadata -Key "platform-$Kind-job"
    if ($sourceJob -cnotmatch $uuid) { throw 'Invalid source report job ID.' }
    $checksum = (Get-CiMetadata -Key "platform-$Kind-sha256").ToLowerInvariant()
    if ($checksum -cnotmatch '^[0-9a-f]{64}$') { throw 'Invalid source report checksum.' }
    if ($RequireApproval) {
        $kindName = $Kind -replace '-preview$',''
        if ($kindName -ceq $Kind) { throw 'Only a preview can be approved.' }
        $approved = (Get-CiMetadata -Key "platform-$kindName-approved-checksum").ToLowerInvariant()
        if ($approved -cnotmatch '^[0-9a-f]{64}$' -or $approved -cne $checksum) {
            throw 'Approval checksum does not match the exact published preview.'
        }
    }
    $path = Receive-PlatformArtifact -Agent $executables['buildkite-agent'] -BuildId $buildId `
        -JobId $sourceJob -Kind $Kind -Checksum $checksum -WorkDirectory $work
    $data = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json -AsHashtable -Depth 60
    $jobField = if ($Kind.EndsWith('-preview')) { 'preview_job_id' } else { 'apply_job_id' }
    if ($data -isnot [System.Collections.IDictionary] -or $data.schema_version -ne 1 -or
        $data.pipeline_slug -cne $slug -or $data.build_id -cne $buildId -or
        $data.template_commit -cne $commit -or $data[$jobField] -cne $sourceJob -or
        -not $data.Contains('rows')) { throw 'Report identity does not match the current fleet build.' }
    return [pscustomobject]@{Data=$data; Path=$path; Checksum=$checksum; JobId=$sourceJob}
}

function Get-FleetRowNames {
    param([AllowEmptyCollection()][object[]]$Rows, [switch]$AllowEmpty)
    $seen = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($row in @($Rows)) {
        $name = [string]$row.Provider
        if ($name -cnotmatch '^[a-z][a-z0-9-]{0,62}$' -or -not $seen.Add($name) -or
            [string]$row.Repository -cne "GurdipSCode/devops-terraform-services-$name" -or
            [string]$row.TargetCommit -cne $commit) {
            throw 'Invalid, duplicate or foreign rollout repository.'
        }
        $name
    }
    if ($seen.Count -gt 100 -or (-not $AllowEmpty -and $seen.Count -eq 0)) {
        throw 'Fleet selection must contain between 1 and 100 providers. Use explicit batches.'
    }
}

function Assert-FleetNameSet {
    param([AllowEmptyCollection()][string[]]$Expected, [AllowEmptyCollection()][string[]]$Actual)
    $a = @($Expected | Sort-Object -Unique)
    $b = @($Actual | Sort-Object -Unique)
    if ($a.Count -ne $Expected.Count -or $b.Count -ne $Actual.Count -or
        ($a -join ',') -cne ($b -join ',')) {
        throw 'Provider set changed or contains duplicates.'
    }
}

function Invoke-FleetPipelineEngine {
    param(
        [Parameter(Mandatory)][ValidateSet('Audit','Update')][string]$Mode,
        [Parameter(Mandatory)]$Selection,
        [Parameter(Mandatory)][string[]]$Environment,
        [switch]$Apply,
        [System.Collections.IDictionary]$ExpectedBaseCommits
    )
    $file = if ($Mode -ceq 'Audit') { 'audit-template-versions.ps1' } else { 'update-service-pipelines.ps1' }
    $params = @{TemplateCommit=$commit; Owner='GurdipSCode'; Environment=$Environment}
    if ($Selection.All) { $params['All']=$true }
    else { $params['Provider']=[string[]]$Selection.Names }
    if ($Mode -ceq 'Update') {
        if ($Apply) { $params['Apply']=$true }
        if ($null -ne $ExpectedBaseCommits) { $params['ExpectedBaseCommits']=$ExpectedBaseCommits }
    }
    $rows = [System.Collections.Generic.List[object]]::new()
    $failed = $false
    $diagnostic = ''
    try {
        & (Join-Path $PSScriptRoot $file) @params | ForEach-Object { $rows.Add($_) }
    }
    catch {
        $failed = $true
        $diagnostic = if ($_.Exception.Message.StartsWith('[maintenance] ',[StringComparison]::Ordinal)) {
            $_.Exception.Message.Substring('[maintenance] '.Length)
        } else { 'Pipeline engine failed; check repository prerequisites and agent tools.' }
        Write-Warning $diagnostic
    }
    # A failed engine may have emitted partial rows. Keep them for diagnostics.
    [pscustomobject]@{Rows=$rows.ToArray(); Failed=$failed; Diagnostic=$diagnostic}
}

function New-FrozenSelection {
    param([Parameter(Mandatory)][string[]]$Names)
    [pscustomobject]@{All=$false; Names=@($Names | Sort-Object)}
}

function Get-FleetInputsFromPreview {
    param([Parameter(Mandatory)]$Preview)
    if ($Preview.preview_failed -ne $false -or $Preview.operation -cnotin @('sync','reconcile') -or
        $Preview.allow_incomplete -ne $false -or $Preview.mode -cne 'Update') {
        throw 'Pipeline preview was not an eligible fleet rollout.'
    }
    $names = @(Get-FleetRowNames -Rows @($Preview.rows))
    $expected = @($Preview.providers)
    Assert-FleetNameSet -Expected $expected -Actual $names
    $environment = @($Preview.environment)
    if ($environment.Count -lt 1 -or $environment.Count -gt 2 -or
        @($environment | Where-Object { $_ -cnotin @('dev','prd') }).Count -gt 0 -or
        @($environment | Sort-Object -Unique).Count -ne $environment.Count) {
        throw 'Invalid frozen environment selection.'
    }
    return [pscustomobject]@{
        Names=$names; Environment=$environment; Operation=[string]$Preview.operation
        Scope=[string]$Preview.reconcile_paths
    }
}

function Invoke-FleetStandardsEngine {
    param(
        [Parameter(Mandatory)][ValidateSet('scope','preview','apply')][string]$Action,
        [Parameter(Mandatory)][string]$Output,
        [ValidateSet('audit','sync','reconcile')][string]$Mode='audit',
        [string]$Scope='none',
        [string[]]$Names=@(),
        $Approved=$null
    )
    $engineWork = Join-Path $work ('standards-' + [guid]::NewGuid().ToString('N'))
    $null = New-Item -ItemType Directory -Path $engineWork
    $arguments = @('--commit',$commit,'--work',$engineWork,'--output',$Output,$Action)
    if ($Action -ceq 'apply') {
        if ($null -eq $Approved) { throw 'Missing approved standards report.' }
        $arguments += @('--approved',$Approved.Path,'--checksum',$Approved.Checksum,'--preview-job-id',$Approved.JobId)
    } else {
        $arguments += @('--mode',$Mode,'--reconcile-paths',$Scope)
        if ($Action -ceq 'preview') {
            if ($Names.Count -lt 1 -or $Names.Count -gt 100) { throw 'Invalid frozen standards provider list.' }
            $arguments += @('--providers',($Names -join ','))
        }
    }
    & $executables.python -I -B $bridge @arguments
    if ($LASTEXITCODE -ne 0) { throw 'Standards engine invocation failed. Check the existing engine and reconciliation scope.' }
    if ($Action -cne 'scope') {
        if (-not (Test-Path -LiteralPath $Output -PathType Leaf)) { throw 'Standards engine produced no report.' }
        Get-Content -LiteralPath $Output -Raw | ConvertFrom-Json -AsHashtable -Depth 60
    }
}

function Get-FleetStandardsNames {
    param([AllowEmptyCollection()][object[]]$Rows)
    $seen = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($row in @($Rows)) {
        $name = [string]$row.provider
        if ($name -cnotmatch '^[a-z][a-z0-9-]{0,62}$' -or -not $seen.Add($name) -or
            $row.repository -cne "GurdipSCode/devops-terraform-services-$name" -or
            $row.target_commit -cne $commit) { throw 'Invalid standards report repository.' }
        $name
    }
}

function Get-FleetEligibleStandards {
    param([Parameter(Mandatory)]$Preview)
    if ($Preview.preview_failed -ne $false -or $Preview.mode -cnotin @('sync','reconcile')) {
        throw 'Standards preview is not eligible for apply.'
    }
    @($Preview.rows | Where-Object { $_.status -ceq 'WouldCreatePR' })
}

function Get-FleetRowField {
    param([Parameter(Mandatory)]$Row, [Parameter(Mandatory)][string]$PipelineKey,
        [Parameter(Mandatory)][string]$StandardsKey)
    if ($Row -is [System.Collections.IDictionary]) {
        if ($Row.Contains($PipelineKey)) { return $Row[$PipelineKey] }
        if ($Row.Contains($StandardsKey)) { return $Row[$StandardsKey] }
        return $null
    }
    $property = $Row.PSObject.Properties[$PipelineKey]
    if ($property) { return $property.Value }
    return $null
}

function Show-FleetPreview {
    param([Parameter(Mandatory)][string]$Kind, [Parameter(Mandatory)]$Report, [Parameter(Mandatory)][string]$Hash)
    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add("## Fleet $Kind")
    $lines.Add("Template commit: $commit")
    $lines.Add("Artifact SHA-256: **$Hash**")
    $lines.Add("Artifact: $(Get-PlatformArtifactName -Kind $Kind -JobId $jobId)")
    $lines.Add('')
    foreach ($row in @($Report.rows)) {
        # Report contains non-secret reviewed path changes and status. Only
        # controlled provider names/statuses/PR URLs appear in the build annotation.
        $provider = [string](Get-FleetRowField -Row $row -PipelineKey Provider -StandardsKey provider)
        $status = [string](Get-FleetRowField -Row $row -PipelineKey Status -StandardsKey status)
        if ($provider -cnotmatch '^[a-z][a-z0-9-]{0,62}$' -or $status -cnotmatch '^[A-Za-z]+$') {
            throw 'Invalid preview row.'
        }
        $lines.Add("- **${provider}**: $status")
        Write-Host "${provider}: $status"
        # Full file changes and readiness issues remain in the JSON artifact.
    }
    $null = Invoke-CiBuildkite -Arguments @('annotate','--context',"platform-$Kind",'--style','info') `
        -InputText ($lines -join "`n")
}

function Assert-FleetMergedPullRequests {
    param([Parameter(Mandatory)][string[]]$Expected, [Parameter(Mandatory)][object[]]$Rows)
    $actual = @($Rows | ForEach-Object { [string](Get-FleetRowField -Row $_ -PipelineKey Provider -StandardsKey provider) })
    Assert-FleetNameSet -Expected $Expected -Actual $actual
    foreach ($row in $Rows) {
        $name = [string](Get-FleetRowField -Row $row -PipelineKey Provider -StandardsKey provider)
        if ($name -cnotmatch '^[a-z][a-z0-9-]{0,62}$') { throw 'Invalid rollout provider.' }
        $url = [string](Get-FleetRowField -Row $row -PipelineKey PullRequest -StandardsKey pull_request)
        $match = [regex]::Match($url, "^https://github\.com/GurdipSCode/devops-terraform-services-$name/pull/([1-9][0-9]*)$", [Text.RegularExpressions.RegexOptions]::IgnoreCase)
        if (-not $match.Success) {
            throw "No confirmed rollout pull request for $name. Review GitHub and start a fresh preview."
        }
        $number = $match.Groups[1].Value
        $json = @(& $executables.gh pr view $number --repo "GurdipSCode/devops-terraform-services-$name" `
            --json 'state,baseRefName,url' 2>$null)
        if ($LASTEXITCODE -ne 0 -or $json.Count -eq 0) { throw "Unable to check rollout PR for $name." }
        $pr = ($json -join "`n") | ConvertFrom-Json -AsHashtable
        if ($pr.state -cne 'MERGED' -or $pr.baseRefName -cne 'main' -or $pr.url -ne $url) {
            throw "Rollout PR for $name has not been merged into main. Merge the reviewed PR and retry this verification job."
        }
        Write-Host "[OK] Merged PR confirmed for $name"
    }
}

function Show-FleetPRs {
    param([Parameter(Mandatory)][string]$Kind,[Parameter(Mandatory)]$Report,[Parameter(Mandatory)][string]$Hash)
    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add("## Fleet $Kind")
    $lines.Add("Artifact SHA-256: $Hash")
    foreach ($row in @($Report.rows)) {
        $name = [string](Get-FleetRowField -Row $row -PipelineKey Provider -StandardsKey provider)
        $status = [string](Get-FleetRowField -Row $row -PipelineKey Status -StandardsKey status)
        if ($name -cnotmatch '^[a-z][a-z0-9-]{0,62}$' -or $status -cnotmatch '^[A-Za-z]+$') { throw 'Invalid result row.' }
        $url = [string](Get-FleetRowField -Row $row -PipelineKey PullRequest -StandardsKey pull_request)
        $link = if ($url -match "^https://github\.com/GurdipSCode/devops-terraform-services-$name/pull/[1-9][0-9]*$") {
            " — [Review PR]($url)"
        } else { '' }
        $lines.Add("- **${name}**: ${status}$link")
        Write-Host "${name}: ${status}$link"
    }
    $style = if ($Report.failed) { 'error' } else { 'info' }
    $null = Invoke-CiBuildkite -Arguments @('annotate','--context',"platform-$Kind",'--style',$style) `
        -InputText ($lines -join "`n")
}

function Convert-FleetData {
    param([Parameter(Mandatory)]$Data)
    # Normalize PowerShell objects to dictionaries for identical access in
    # newly produced reports and retrieved JSON reports.
    ConvertTo-Json -InputObject $Data -Depth 60 -WarningAction Stop | ConvertFrom-Json -AsHashtable -Depth 60
}

function Assert-PipelineApplyReceipt {
    param([Parameter(Mandatory)]$Preview,[Parameter(Mandatory)]$Receipt)
    $eligible = @(Get-CiEligibleRows -Rows @($Preview.rows))
    $names = @($eligible | ForEach-Object { [string]$_.Provider })
    if ($Receipt.failed -ne $false -or $Receipt.preview_job_id -cne $Preview.preview_job_id -or
        @($Receipt.rows | Where-Object { $_.Status -cnotin @('PRCreated','ExistingRolloutBranch') }).Count -gt 0) {
        throw 'Pipeline apply did not complete successfully.'
    }
    $actual = @(Get-FleetRowNames -Rows @($Receipt.rows))
    Assert-FleetNameSet -Expected $names -Actual $actual
    Assert-FleetMergedPullRequests -Expected $names -Rows @($Receipt.rows)
}

function New-FleetSummary {
    param(
        [Parameter(Mandatory)]$Inputs,
        [Parameter(Mandatory)]$Pipeline,
        [Parameter(Mandatory)]$Standards
    )
    $pipelineRows = @{}
    $standardsRows = @{}
    foreach ($row in @($Pipeline.Rows)) { $pipelineRows[[string]$row.Provider] = $row }
    foreach ($row in @($Standards.rows)) { $standardsRows[[string]$row.provider] = $row }
    $rows = @(
        foreach ($name in @($Inputs.Names | Sort-Object)) {
            $p = $pipelineRows[$name]
            $s = $standardsRows[$name]
            $pStatus = if ($p) { [string]$p.Status } else { 'Missing' }
            $sStatus = if ($s) { [string]$s.status } else { 'Missing' }
            $readiness = if ($p) { [string]$p.ReadinessIssues } else { 'Repository audit unavailable' }
            $pin = if ($p) { [string]$p.CurrentCommit } else { '' }
            $result = if ($pStatus -ceq 'Skipped' -and $sStatus -ceq 'Skipped') { 'Excluded' }
                elseif ($pStatus -cne 'Current' -or $pin -cne $commit -or $readiness -or
                    $sStatus -cnotin @('Current','Deferred')) { 'NeedsAttention' }
                elseif ($sStatus -ceq 'Deferred') { 'Deferred' }
                else { 'Current' }
            [ordered]@{
                provider=$name; repository="GurdipSCode/devops-terraform-services-$name"
                pipeline_status=$pStatus; pipeline_pin=$pin; target_commit=$commit
                pipeline_readiness_issues=$readiness; standards_status=$sStatus
                standards_deferred=if ($s) { @($s.deferred) } else { @() }
                result=$result
            }
        }
    )
    $identity = New-FleetIdentity
    $identity['report_job_id'] = $jobId
    $identity['operation'] = $Inputs.Operation
    $identity['environment'] = @($Inputs.Environment)
    $identity['failed'] = [bool]($Pipeline.Failed -or $Standards.preview_failed)
    $identity['requires_attention'] = @($rows | Where-Object { $_.result -ceq 'NeedsAttention' }).Count -gt 0
    $identity['counts'] = [ordered]@{
        total=$rows.Count
        current=@($rows | Where-Object { $_.result -ceq 'Current' }).Count
        deferred=@($rows | Where-Object { $_.result -ceq 'Deferred' }).Count
        needs_attention=@($rows | Where-Object { $_.result -ceq 'NeedsAttention' }).Count
        excluded=@($rows | Where-Object { $_.result -ceq 'Excluded' }).Count
    }
    $identity['rows'] = $rows
    $identity['pipeline_audit'] = $Pipeline
    $identity['standards_audit'] = $Standards
    return $identity
}

function Publish-FleetSummary {
    param([Parameter(Mandatory)]$Summary)
    $path = Write-FleetReport -Kind fleet-report -Data $Summary
    $hash = Publish-FleetReport -Kind fleet-report -Path $path
    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add('## OpenTofu fleet — repository verification')
    $lines.Add("Reviewed template: $commit")
    $lines.Add("Environment readiness: $($Summary.environment -join ', ')")
    $lines.Add("Current: $($Summary.counts.current); Deferred: $($Summary.counts.deferred); Requires attention: $($Summary.counts.needs_attention); Excluded: $($Summary.counts.excluded)")
    $lines.Add('')
    $lines.Add('| Provider | Pipeline | Standards | Result |')
    $lines.Add('|---|---|---|---|')
    foreach ($row in $Summary.rows) {
        $lines.Add("| $($row.provider) | $($row.pipeline_status) | $($row.standards_status) | $($row.result) |")
        Write-Host "$($row.provider): pipeline=$($row.pipeline_status); standards=$($row.standards_status); result=$($row.result)"
    }
    $lines.Add('')
    $lines.Add("Artifact: $(Get-PlatformArtifactName -Kind fleet-report -JobId $jobId)")
    $lines.Add("SHA-256: $hash")
    $lines.Add('Repository-level checks only; live Buildkite settings, Vault, state and infrastructure were not inspected.')
    $style = if ($Summary.failed) { 'error' } elseif ($Summary.requires_attention -or $Summary.counts.deferred -gt 0 -or $Summary.counts.excluded -gt 0) { 'warning' } else { 'info' }
    $null = Invoke-CiBuildkite -Arguments @('annotate','--context','platform-fleet-report','--style',$style) `
        -InputText ($lines -join "`n")
    if ($Summary.failed) { throw 'One or more repository audits failed. Review the fleet report.' }
    if ($Summary.operation -cne 'audit' -and $Summary.requires_attention) {
        throw 'Fleet sync completed with unresolved repository drift or readiness issues. Review the fleet report.'
    }
}

try {
    Push-Location -LiteralPath $root
    $locationPushed = $true
    Write-Host "[INFO] OpenTofu fleet sync phase: $Phase (template $commit)"
    switch ($Phase) {
        Start {
            $operation = Get-CiMetadata -Key 'platform-operation'
            if ($operation -cnotin @('audit','sync','reconcile')) { throw 'Invalid fleet operation.' }
            $selection = Get-CiProviderSelection -Value (Get-CiMetadata -Key 'platform-providers')
            $environment = @(Get-CiEnvironmentSelection -Value (Get-CiMetadata -Key 'platform-environment'))
            $scope = if ($operation -ceq 'reconcile') {
                Get-CiMetadata -Key 'platform-reconcile-paths'
            } else { 'none' }
            # Fail invalid governance replacement scopes before any pipeline PR is proposed.
            $null = Invoke-FleetStandardsEngine -Action scope -Output (Join-Path $work 'scope.json') -Mode $operation -Scope $scope

            Connect-FleetGitHub
            $mode = if ($operation -ceq 'audit') { 'Audit' } else { 'Update' }
            $pipeline = Invoke-FleetPipelineEngine -Mode $mode -Selection $selection -Environment $environment
            if ($pipeline.Failed) {
                Clear-FleetGitHub
                $partial = New-FleetIdentity
                $partial['preview_job_id']=$jobId; $partial['preview_failed']=$true
                $partial['operation']=$operation; $partial['mode']=$mode
                $partial['rows']=$pipeline.Rows; $partial['diagnostic']=$pipeline.Diagnostic
                $path = Write-FleetReport -Kind pipeline-preview -Data $partial
                $null = Publish-FleetReport -Kind pipeline-preview -Path $path
                throw 'Pipeline preview failed. No write jobs were uploaded; review the partial preview artifact.'
            }
            $names = @(Get-FleetRowNames -Rows $pipeline.Rows)
            if (-not $selection.All) { Assert-FleetNameSet -Expected @($selection.Names) -Actual $names }
            $inputs = [pscustomobject]@{Names=$names; Environment=$environment; Operation=$operation; Scope=$scope}
            if ($operation -ceq 'audit') {
                $standards = Invoke-FleetStandardsEngine -Action preview -Mode audit -Scope none `
                    -Names $names -Output (Join-Path $work 'standards-audit.json')
                Clear-FleetGitHub
                if (-not $standards.preview_failed) {
                    Assert-FleetNameSet -Expected $names -Actual @(Get-FleetStandardsNames -Rows @($standards.rows))
                }
                Publish-FleetSummary -Summary (New-FleetSummary -Inputs $inputs -Pipeline $pipeline -Standards $standards)
                break
            }
            Clear-FleetGitHub
            $plan = New-FleetIdentity
            $plan['preview_job_id']=$jobId; $plan['preview_failed']=$false
            $plan['operation']=$operation; $plan['mode']='Update'; $plan['allow_incomplete']=$false
            $plan['providers']=@($names); $plan['environment']=@($environment); $plan['reconcile_paths']=$scope
            $plan['rows']=$pipeline.Rows; $plan['diagnostic']=$pipeline.Diagnostic
            $path = Write-FleetReport -Kind pipeline-preview -Data $plan
            $hash = Publish-FleetReport -Kind pipeline-preview -Path $path
            Show-FleetPreview -Kind pipeline-preview -Report (Convert-FleetData -Data $plan) -Hash $hash
            $eligible = @(Get-CiEligibleRows -Rows $pipeline.Rows)
            Publish-PlatformNextSteps -Stage Pipelines -HasEligible ($eligible.Count -gt 0)
        }

        ApplyPipelines {
            $approved = Get-FleetReport -Kind pipeline-preview -RequireApproval
            $inputs = Get-FleetInputsFromPreview -Preview $approved.Data
            $eligible = @(Get-CiEligibleRows -Rows @($approved.Data.rows))
            if ($eligible.Count -eq 0) { throw 'No approved pipeline changes.' }
            $names = @($eligible | ForEach-Object { [string]$_.Provider })
            $bases = @{}
            foreach ($row in $eligible) { $bases[[string]$row.Provider] = [string]$row.BaseCommit }

            Connect-FleetGitHub
            $selected = New-FrozenSelection -Names $names
            $recheck = Invoke-FleetPipelineEngine -Mode Update -Selection $selected -Environment $inputs.Environment -ExpectedBaseCommits $bases
            if ($recheck.Failed) { throw 'Pipeline preview revalidation failed. Start a new build.' }
            Assert-CiPreviewRows -Approved $eligible -Current $recheck.Rows
            $result = Invoke-FleetPipelineEngine -Mode Update -Selection $selected -Environment $inputs.Environment `
                -ExpectedBaseCommits $bases -Apply
            Clear-FleetGitHub
            $receipt = New-FleetIdentity
            $receipt['apply_job_id']=$jobId; $receipt['preview_job_id']=$approved.JobId
            $receipt['rows']=$result.Rows; $receipt['diagnostic']=$result.Diagnostic
            $receipt['failed'] = [bool]($result.Failed -or $result.Rows.Count -ne $eligible.Count -or
                @($result.Rows | Where-Object { $_.Status -cnotin @('PRCreated','ExistingRolloutBranch') -or
                    [string]$_.PullRequest -notmatch '^https://github\.com/GurdipSCode/devops-terraform-services-[a-z][a-z0-9-]*/pull/[1-9][0-9]*$' }).Count -gt 0)
            $path = Write-FleetReport -Kind pipeline-apply -Data $receipt
            $hash = Publish-FleetReport -Kind pipeline-apply -Path $path
            Show-FleetPRs -Kind pipeline-apply -Report (Convert-FleetData -Data $receipt) -Hash $hash
            if ($receipt.failed) { throw 'Pipeline PR creation was incomplete. Review the apply artifact and GitHub before retrying.' }
        }

        PreviewStandards {
            $first = Get-FleetReport -Kind pipeline-preview
            $inputs = Get-FleetInputsFromPreview -Preview $first.Data
            $pipelineEligible = @(Get-CiEligibleRows -Rows @($first.Data.rows))
            $receipt = if ($pipelineEligible.Count -gt 0) { Get-FleetReport -Kind pipeline-apply } else { $null }

            Connect-FleetGitHub
            if ($null -ne $receipt) {
                Assert-PipelineApplyReceipt -Preview $first.Data -Receipt $receipt.Data
                $names = @($pipelineEligible | ForEach-Object { [string]$_.Provider })
                $check = Invoke-FleetPipelineEngine -Mode Audit -Selection (New-FrozenSelection -Names $names) -Environment $inputs.Environment
                if ($check.Failed) { throw 'Unable to verify merged pipeline changes.' }
                Assert-FleetNameSet -Expected $names -Actual @(Get-FleetRowNames -Rows $check.Rows)
                if (@($check.Rows | Where-Object { $_.Status -cne 'Current' -or $_.CurrentCommit -cne $commit }).Count -gt 0) {
                    throw 'Merged pipeline contents or template pin differ from the reviewed target. Start a new preview.'
                }
                Write-Host '[OK] Merged pipeline contents and template pins verified on main.'
            }
            $path = Get-FleetReportPath -Kind standards-preview
            $report = Invoke-FleetStandardsEngine -Action preview -Mode $inputs.Operation -Scope $inputs.Scope `
                -Names $inputs.Names -Output $path
            Clear-FleetGitHub
            $hash = Publish-FleetReport -Kind standards-preview -Path $path
            Show-FleetPreview -Kind standards-preview -Report $report -Hash $hash
            if ($report.preview_failed -ne $false) { throw 'Standards preview failed. No write jobs were uploaded.' }
            Assert-FleetNameSet -Expected $inputs.Names -Actual @(Get-FleetStandardsNames -Rows @($report.rows))
            $eligible = @(Get-FleetEligibleStandards -Preview $report)
            Publish-PlatformNextSteps -Stage Standards -HasEligible ($eligible.Count -gt 0)
        }

        ApplyStandards {
            $first = Get-FleetReport -Kind pipeline-preview
            $inputs = Get-FleetInputsFromPreview -Preview $first.Data
            $approved = Get-FleetReport -Kind standards-preview -RequireApproval
            Assert-FleetNameSet -Expected $inputs.Names -Actual @(Get-FleetStandardsNames -Rows @($approved.Data.rows))
            if ($approved.Data.mode -cne $inputs.Operation) { throw 'Standards mode differs from the frozen fleet selection.' }
            $eligible = @(Get-FleetEligibleStandards -Preview $approved.Data)
            if ($eligible.Count -eq 0) { throw 'No eligible approved standards changes.' }
            Connect-FleetGitHub
            # The existing Python engine independently verifies the exact approval
            # bytes, original provider bases, reconciliation scope and file digests.
            $path = Get-FleetReportPath -Kind standards-apply
            $report = Invoke-FleetStandardsEngine -Action apply -Approved $approved -Output $path
            Clear-FleetGitHub
            $hash = Publish-FleetReport -Kind standards-apply -Path $path
            Show-FleetPRs -Kind standards-apply -Report $report -Hash $hash
            if ($report.failed -ne $false -or @($report.rows).Count -ne $eligible.Count -or
                @($report.rows | Where-Object { $_.status -cnotin @('CreatedPR','ExistingPR') }).Count -gt 0) {
                throw 'Standards PR creation was incomplete. Review the apply artifact and GitHub before retrying.'
            }
        }

        Verify {
            $first = Get-FleetReport -Kind pipeline-preview
            $inputs = Get-FleetInputsFromPreview -Preview $first.Data
            $standardsPreview = Get-FleetReport -Kind standards-preview
            if ($standardsPreview.Data.mode -cne $inputs.Operation) { throw 'Standards preview operation mismatch.' }
            Assert-FleetNameSet -Expected $inputs.Names -Actual @(Get-FleetStandardsNames -Rows @($standardsPreview.Data.rows))
            $pipelineEligible = @(Get-CiEligibleRows -Rows @($first.Data.rows))
            $standardsEligible = @(Get-FleetEligibleStandards -Preview $standardsPreview.Data)
            $pipelineReceipt = if ($pipelineEligible.Count -gt 0) { Get-FleetReport -Kind pipeline-apply } else { $null }
            $standardsReceipt = if ($standardsEligible.Count -gt 0) { Get-FleetReport -Kind standards-apply } else { $null }

            Connect-FleetGitHub
            if ($null -ne $pipelineReceipt) {
                Assert-PipelineApplyReceipt -Preview $first.Data -Receipt $pipelineReceipt.Data
            }
            if ($null -ne $standardsReceipt) {
                if ($standardsReceipt.Data.failed -ne $false -or
                    $standardsReceipt.Data.mode -cne $standardsPreview.Data.mode -or
                    $standardsReceipt.Data.preview_job_id -cne $standardsPreview.JobId -or
                    @($standardsReceipt.Data.rows | Where-Object { $_.status -cnotin @('CreatedPR','ExistingPR') }).Count -gt 0) {
                    throw 'Standards apply did not complete successfully.'
                }
                $names = @($standardsEligible | ForEach-Object { [string]$_.provider })
                Assert-FleetMergedPullRequests -Expected $names -Rows @($standardsReceipt.Data.rows)
            }
            $pipeline = Invoke-FleetPipelineEngine -Mode Audit `
                -Selection (New-FrozenSelection -Names $inputs.Names) -Environment $inputs.Environment
            $standards = Invoke-FleetStandardsEngine -Action preview -Mode audit -Scope none `
                -Names $inputs.Names -Output (Join-Path $work 'standards-audit.json')
            Clear-FleetGitHub
            if (-not $pipeline.Failed) {
                Assert-FleetNameSet -Expected $inputs.Names -Actual @(Get-FleetRowNames -Rows $pipeline.Rows)
            }
            if (-not $standards.preview_failed) {
                Assert-FleetNameSet -Expected $inputs.Names -Actual @(Get-FleetStandardsNames -Rows @($standards.rows))
            }
            Publish-FleetSummary -Summary (New-FleetSummary -Inputs $inputs -Pipeline $pipeline -Standards $standards)
        }
    }
}
finally {
    $roleId = $null
    $secretId = $null
    foreach ($name in @('GH_TOKEN','GITHUB_TOKEN','GH_ENTERPRISE_TOKEN','GITHUB_ENTERPRISE_TOKEN',
        'VAULT_TOKEN','VAULT_APPROLE_ROLE_ID','VAULT_APPROLE_SECRET_ID')) {
        [Environment]::SetEnvironmentVariable($name,$null,'Process')
    }
    if ($locationPushed) { Pop-Location }
    if (Test-Path -LiteralPath $work) { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue }
}
