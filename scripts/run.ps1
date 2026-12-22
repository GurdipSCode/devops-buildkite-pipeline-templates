#requires -Version 7.2
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [ValidateSet('format','lint','checkov','trivy','validate','test','plan-checked','apply-approved','drift','compliance')]
    [string]$Action,
    [Parameter(Mandatory)][ValidatePattern('^[a-z][a-z0-9-]{0,62}$')][string]$Provider,
    [Parameter(Mandatory)][ValidatePattern('^(?:[0-9a-f]{40}|[0-9a-f]{64})$')][string]$TemplateCommit
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false
$templateRoot = Split-Path -Parent $PSScriptRoot
foreach ($file in @(
    'ci/native','vault/auth','vault/secrets','vault/revoke','backends/lynx/lynx',
    'security/tflint','security/checkov','security/trivy','security/mondoo',
    'opentofu/init','opentofu/validate','opentofu/test','opentofu/encryption',
    'opentofu/plan','opentofu/apply','opentofu/drift','opentofu/verify-plan',
    'policy/conftest','policy/policy-tests','policy/assess-risk',
    'reporting/annotate','reporting/plan-summary','reporting/kosli','observability/axiom'
)) { . (Join-Path $PSScriptRoot "$file.ps1") }

# Don't inherit ambient debug settings or injected OpenTofu CLI arguments.
Get-ChildItem Env: | Where-Object { $_.Name -match '^(TF_LOG(?:_.*)?|TF_CLI_ARGS(?:_.*)?)$' } |
    ForEach-Object { Remove-Item "Env:$($_.Name)" -ErrorAction SilentlyContinue }
$env:TF_IN_AUTOMATION='true'
$env:TF_INPUT='false'
# Static steps never log in to Vault. Run on isolated unprivileged agents;
# do not expose cloud/provider credentials through machine or agent hooks.
switch ($Action) {
    'format' { $null=Invoke-PlatformCommand 'tofu' @('fmt','-check','-recursive'); return }
    'lint' { Invoke-TFLint; return }
    'checkov' { Invoke-Checkov; return }
    'trivy' { Invoke-Trivy; return }
    'validate' { Invoke-TofuInit -WithoutBackend; Invoke-TofuValidate; return }
    'test' { Invoke-TofuMockTests -Provider $Provider -TemplateRoot $templateRoot; return }
}

Assert-TrustedBuild -Provider $Provider
$environment = ($env:VAULT_NAMESPACE -split '/')[-1]
$policyPath = Join-Path $templateRoot 'policies/opentofu'
$profile = Join-Path $templateRoot "config/policy-profiles/$Provider/$environment.json"
if (-not (Test-Path -LiteralPath $profile -PathType Leaf)) { throw 'No trusted policy profile for this deployment target.' }
$features = Get-Content -LiteralPath (Join-Path $templateRoot 'config/features.json') -Raw | ConvertFrom-Json -AsHashtable
foreach ($feature in @('mondoo','kosli','axiom')) {
    if ($features[$feature] -isnot [bool]) { throw 'Invalid platform feature configuration.' }
}

$injected = [System.Collections.Generic.List[string]]::new()
$token = $null
$artifactDir = $null
$phase = 'Vault authentication'
$passed = $false
$integrations = $null
try {
    if ($env:VAULT_ADDR -like 'http://*') { Write-Warning 'Vault uses unencrypted lab HTTP. Do not send production secrets over it.' }
    $token = Connect-DeploymentVault
    # Login removes AppRole credentials from the environment; scan before
    # provider/backend variables are injected. The Vault token is not exported.
    if ($Action -eq 'compliance' -and $features.mondoo) {
        $phase='Mondoo source scan'
        Invoke-MondooConfigurationScan
    }
    $phase='Vault variable injection'
    Import-DeploymentSecrets -Token $token -Injected $injected
    Assert-LynxBackend
    if (-not (Test-Path -LiteralPath $env:TF_VAR_FILE -PathType Leaf)) { throw 'Missing environment tfvars.' }
    $phase='Plan encryption configuration'
    # Plan encryption for all saved-plan workflows. No state encryption migration.
    if ($Action -ne 'drift') {
        Enable-PlanEncryption -Token $token -Injected $injected
    }
    $phase='OpenTofu initialization'
    Invoke-TofuInit
    $phase='OpenTofu validation'
    Invoke-TofuValidate -Quiet

    if ($Action -eq 'drift') {
        $phase='Drift detection'
        Invoke-TofuDrift
    }
    elseif ($Action -eq 'apply-approved') {
        $phase='Plan approval and integrity'
        $approved = Get-ApprovedPlan -TemplateCommit $TemplateCommit
        $artifactDir = $approved.Directory
        # Re-evaluate the exact plan using the same pinned guardrails.
        Invoke-OpenTofuPolicyCheck -PlanPath $approved.PlanPath -PolicyPath $policyPath -PolicyDataPath $profile -Environment $environment
        if ((Get-BuildkiteValue 'approved-plan-checksum') -ne $approved.Checksum -or
            (Get-BuildkiteValue 'opentofu-plan-manifest-sha256') -ne $approved.Checksum) { throw 'Approval changed before apply.' }
        $phase='Apply'
        Invoke-TofuApply -PlanPath $approved.PlanPath
        Write-PlatformAnnotation -Text '## Approved plan applied successfully' -Context opentofu-apply -Style success
    }
    else {
        $phase='Policy tests'
        Invoke-PlatformPolicyTests -TemplateRoot $templateRoot
        $newArtifactDir = ".runtime/plan-artifacts/$env:BUILDKITE_JOB_ID"
        if (Test-Path -LiteralPath $newArtifactDir) { throw 'Existing plan directory; use a clean checkout.' }
        $null = New-Item -ItemType Directory -Path $newArtifactDir -Force
        $artifactDir = $newArtifactDir
        $plan = "$artifactDir/plan.tfplan"
        $phase='Plan generation'
        Invoke-TofuPlan -PlanPath $plan
        $phase='OPA policy checks'
        Invoke-OpenTofuPolicyCheck -PlanPath $plan -PolicyPath $policyPath -PolicyDataPath $profile -Environment $environment
        $summary = Get-SanitizedPlanSummary -PlanPath $plan
        $risk = Get-PlanRisk -Summary $summary -Environment $environment
        if ($Action -eq 'plan-checked') {
            $phase='Encrypted artifact publication'
            Publish-CheckedPlan -RelativeDirectory $artifactDir -TemplateCommit $TemplateCommit -Summary $summary -Risk $risk
        }
        else {
            $phase='Compliance reporting'
            Write-PlatformAnnotation -Text "## Compliance passed`nOPA policy tests and plan checks passed. Risk: $risk. No apply was performed." -Context compliance -Style success
        }
    }
    $passed = $true
}
catch {
    # Known helper diagnostics are fixed messages; do not expose raw API/native
    # errors or invocation data containing credentials in CI logs.
    Write-Host "Workflow failed at: $phase"
    throw "OpenTofu workflow failed at $phase."
}
finally {
    # Clean up injected provider/backend variables before telemetry subprocesses.
    foreach ($name in $injected) { [Environment]::SetEnvironmentVariable($name,$null,'Process') }
    Remove-Item Env:VAULT_APPROLE_ROLE_ID,Env:VAULT_APPROLE_SECRET_ID -ErrorAction SilentlyContinue
    try {
        if ($token -and ($features.kosli -or $features.axiom)) {
            # This path is an opt-in, service-scoped extension to the existing ACL.
            try {
                $integrations = Get-DeploymentKv -Path integrations -Token $token
                if ($features.kosli) { Publish-KosliEvidence -Settings $integrations -Action $Action -Passed $passed }
                if ($features.axiom) { Publish-AxiomEvent -Settings $integrations -Provider $Provider -Action $Action -Passed $passed }
            }
            catch {
                if ($passed) { throw 'Workflow completed but reporting failed. Inspect the actual deployment outcome; do not blindly retry apply.' }
                Write-Warning 'Optional evidence/reporting failed after workflow failure.'
            }
        }
    }
    finally {
        $integrations = $null
        Disconnect-DeploymentVault $token
        if ($artifactDir -and (Test-Path -LiteralPath $artifactDir)) {
            Remove-Item -LiteralPath $artifactDir -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}
