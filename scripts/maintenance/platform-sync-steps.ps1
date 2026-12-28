#requires -Version 7.4

function New-PlatformCommandStep {
    param(
        [Parameter(Mandatory)][ValidateSet('ApplyPipelines','PreviewStandards','ApplyStandards','Verify')][string]$Phase,
        [Parameter(Mandatory)][string]$Dependency
    )
    $settings = switch ($Phase) {
        ApplyPipelines { @{Key='platform-pipelines-apply'; Label=':github: Create reviewed pipeline PRs'; Access='write'} }
        PreviewStandards { @{Key='platform-standards-preview'; Label=':mag: Verify pipeline rollout and preview standards'; Access='read'} }
        ApplyStandards { @{Key='platform-standards-apply'; Label=':github: Create reviewed standards PRs'; Access='write'} }
        Verify { @{Key='platform-verify'; Label=':bar_chart: Verify merged changes and report fleet status'; Access='read'} }
    }
    $prefix = "devops_terraform_services_pipeline_maintenance_$($settings.Access)"
    $step = [ordered]@{
        label = $settings.Label
        key = $settings.Key
        'if' = 'build.branch == "main" && build.pull_request.id == null'
        depends_on = $Dependency
        agents = @{queue='OpenTofu'}
        secrets = @{
            VAULT_APPROLE_ROLE_ID = "${prefix}_roleid"
            VAULT_APPROLE_SECRET_ID = "${prefix}_secretid"
        }
        command = "pwsh -NoProfile -NonInteractive -File scripts/maintenance/invoke-platform-sync.ps1 -Phase $Phase"
        timeout_in_minutes = 60
    }
    if ($settings.Access -ceq 'write') {
        $step['concurrency'] = 1
        $step['concurrency_group'] = 'devops-platform-pipeline-maintenance'
    }
    return $step
}

function Get-PlatformNextSteps {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][ValidateSet('Pipelines','Standards')][string]$Stage,
        [Parameter(Mandatory)][bool]$HasEligible
    )
    $isPipelines = $Stage -ceq 'Pipelines'
    $parent = if ($isPipelines) { 'platform-start' } else { 'platform-standards-preview' }
    $next = if ($isPipelines) { 'PreviewStandards' } else { 'Verify' }
    if (-not $HasEligible) {
        New-PlatformCommandStep -Phase $next -Dependency $parent
        return
    }

    $kind = if ($isPipelines) { 'pipeline' } else { 'standards' }
    $approvalKey = "platform-$kind-approval"
    $mergeKey = "platform-$kind-merge"
    $writePhase = if ($isPipelines) { 'ApplyPipelines' } else { 'ApplyStandards' }
    $write = New-PlatformCommandStep -Phase $writePhase -Dependency $approvalKey

    [ordered]@{
        block = ":lock: Approve reviewed $kind PR creation"
        key = $approvalKey
        'if' = 'build.branch == "main" && build.pull_request.id == null'
        depends_on = $parent
        prompt = "Review the platform-$kind-preview artifact and the exact file changes, conflicts and exclusions. Enter its annotated SHA-256. This creates PRs only."
        fields = @(@{
            text = 'Preview SHA-256'
            key = "platform-$kind-approved-checksum"
            required = $true
            format = '^[0-9a-fA-F]{64}$'
        })
        submit = 'Approve PR creation'
    }
    $write
    [ordered]@{
        block = ":git: Review and merge $kind PRs in GitHub"
        key = $mergeKey
        'if' = 'build.branch == "main" && build.pull_request.id == null'
        depends_on = $write.key
        prompt = 'Review every PR and let required checks pass. Merge using your normal GitHub process. Proceed only after all rollout PRs have merged into main. The next job independently checks GitHub.'
        submit = 'PRs merged'
    }
    New-PlatformCommandStep -Phase $next -Dependency $mergeKey
}

function Publish-PlatformNextSteps {
    param(
        [Parameter(Mandatory)][ValidateSet('Pipelines','Standards')][string]$Stage,
        [Parameter(Mandatory)][bool]$HasEligible
    )
    $document = @{steps = @(Get-PlatformNextSteps -Stage $Stage -HasEligible $HasEligible)}
    $json = ConvertTo-Json -InputObject $document -Depth 20 -Compress
    $null = Invoke-CiBuildkite -Arguments @('pipeline','upload','--no-interpolation') -InputText $json
}
