function Get-TofuVersion {
    $json = @(& tofu version -json 2>$null)
    if ($LASTEXITCODE -ne 0) { throw 'Unable to determine OpenTofu version.' }
    $document = ($json -join "`n") | ConvertFrom-Json -AsHashtable
    $version = if ($document.ContainsKey('tofu_version')) { $document['tofu_version'] } else { $document['terraform_version'] }
    if ($version -cnotmatch '^[0-9]+\.[0-9]+\.[0-9]+(?:[-+][A-Za-z0-9.-]+)?$') { throw 'Unknown OpenTofu version.' }
    return $version
}

function Publish-CheckedPlan {
    param([string]$RelativeDirectory,[string]$TemplateCommit,[hashtable]$Summary,[string]$Risk)
    $plan = "$RelativeDirectory/plan.tfplan"
    $manifestPath = "$RelativeDirectory/manifest.json"
    $manifest = [ordered]@{
        schema_version=1
        build_id=$env:BUILDKITE_BUILD_ID
        plan_job=$env:BUILDKITE_JOB_ID
        commit=(Get-PlatformCommit)
        namespace=$env:VAULT_NAMESPACE
        templates_commit=$TemplateCommit
        tofu_version=(Get-TofuVersion)
        lockfile_sha256=(Get-FileHash -LiteralPath '.terraform.lock.hcl' -Algorithm SHA256).Hash
        plan_sha256=(Get-FileHash -LiteralPath $plan -Algorithm SHA256).Hash
        summary=$Summary
        risk=$Risk
        checked_at_utc=[DateTimeOffset]::UtcNow.ToString('o')
    }
    $manifest | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $manifestPath -Encoding utf8NoBOM
    $approval = (Get-FileHash -LiteralPath $manifestPath -Algorithm SHA256).Hash
    # Only the plan encrypted by OpenTofu and the non-sensitive manifest are uploaded.
    $null = Invoke-PlatformCommand 'buildkite-agent' @('artifact','upload',$plan) -Quiet
    $null = Invoke-PlatformCommand 'buildkite-agent' @('artifact','upload',$manifestPath) -Quiet
    Set-BuildkiteValue -Key 'opentofu-plan-job' -Value $env:BUILDKITE_JOB_ID
    Set-BuildkiteValue -Key 'opentofu-plan-manifest-sha256' -Value $approval
    $body = @"
## OpenTofu plan checked

- Create: $($Summary.create)
- Update: $($Summary.update)
- Delete: $($Summary.delete)
- Replace: $($Summary.replacement)
- Risk: $Risk
- Policy checks: passed

Approval checksum (copy into the approval step):

    $approval
"@
    Write-PlatformAnnotation -Text $body -Context opentofu-plan -Style success
}

function Get-ApprovedPlan {
    param([string]$TemplateCommit)
    $job = Get-BuildkiteValue -Key 'opentofu-plan-job'
    $expected = Get-BuildkiteValue -Key 'opentofu-plan-manifest-sha256'
    $approved = Get-BuildkiteValue -Key 'approved-plan-checksum'
    if ($job -cnotmatch '^[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}$' -or
        $expected -notmatch '^[0-9a-f]{64}$' -or $approved -notmatch '^[0-9a-f]{64}$' -or $expected -ne $approved) {
        throw 'Plan approval missing, mismatched or stale; start a new deployment build.'
    }
    $relative = ".runtime/plan-artifacts/$job"
    # Never trust another job's local checkout artifacts.
    if (Test-Path -LiteralPath $relative) { throw 'Previous plan artifact directory exists; use a clean agent checkout.' }
    $null = New-Item -ItemType Directory -Path $relative -Force
    try {
        $plan = "$relative/plan.tfplan"
        $manifestPath = "$relative/manifest.json"
        foreach ($file in @($plan,$manifestPath)) {
            $null = Invoke-PlatformCommand 'buildkite-agent' @('artifact','download',$file,'.','--step',$job,'--build',$env:BUILDKITE_BUILD_ID) -Quiet
            if (-not (Test-Path -LiteralPath $file -PathType Leaf)) { throw 'Approved artifact missing.' }
        }
        if ((Get-FileHash -LiteralPath $manifestPath -Algorithm SHA256).Hash -ne $approved) { throw 'Manifest checksum does not match approval.' }
        $m = Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json -AsHashtable
        if ($m.schema_version -ne 1 -or $m.build_id -cne $env:BUILDKITE_BUILD_ID -or
            $m.plan_job -cne $job -or $m.commit -cne (Get-PlatformCommit) -or
            $m.namespace -cne $env:VAULT_NAMESPACE -or $m.templates_commit -cne $TemplateCommit -or
            $m.tofu_version -cne (Get-TofuVersion) -or
            $m.lockfile_sha256 -ne (Get-FileHash -LiteralPath '.terraform.lock.hcl' -Algorithm SHA256).Hash -or
            $m.plan_sha256 -ne (Get-FileHash -LiteralPath $plan -Algorithm SHA256).Hash) {
            throw 'Approved plan identity verification failed.'
        }
        $age = [DateTimeOffset]::UtcNow - [DateTimeOffset]::Parse($m.checked_at_utc)
        if ($age.TotalHours -gt 24 -or $age.TotalMinutes -lt -5) { throw 'Approval expired or plan timestamp invalid. Start a new build.' }
        # Recheck latest metadata to detect a plan retry after approval.
        if ((Get-BuildkiteValue 'opentofu-plan-job') -cne $job -or
            (Get-BuildkiteValue 'opentofu-plan-manifest-sha256') -ne $approved) { throw 'Plan changed after approval.' }
        return @{PlanPath=$plan; Directory=$relative; Checksum=$approved}
    }
    catch {
        Remove-Item -LiteralPath $relative -Recurse -Force -ErrorAction SilentlyContinue
        throw 'Unable to retrieve/verify approved plan; start a new deployment build.'
    }
}
