#requires -Version 7.4
<#
.SYNOPSIS
    One-time Vault and Buildkite administrator setup for OpenTofu pipeline maintenance.
.DESCRIPTION
    Defaults to a read-only preflight. -Apply provisions two narrowly scoped
    Vault AppRoles and delivers their credentials directly to Buildkite.
    -Apply -Rotate refreshes existing credentials. Run on a trusted admin
    workstation, not in Buildkite. Never logs secret values.
    The configured HTTP Vault lab origin is allowed by default. Use
    -AllowHttpLab:$false to explicitly require HTTPS.
#>
[CmdletBinding()]
param(
    [string]$VaultAddress = 'http://vaultdev.gssira.com:8200',
    [ValidateSet('DevOps')][string]$VaultNamespace = 'DevOps',
    [ValidatePattern('^[a-z0-9-]+$')][string]$BuildkiteOrganisation = 'gurdipdevops',
    [guid]$ClusterId = 'e121d8c9-e133-4f47-a97a-c13aa3cff90c',
    [guid]$QueueId = 'b201ebe9-f4a6-4065-b5a5-aa2e23f515ed',
    [switch]$AllowHttpLab = $true,
    [switch]$Apply,
    [switch]$Rotate,
    [switch]$EnableValidationStatus
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$VerbosePreference = 'SilentlyContinue'
$DebugPreference = 'SilentlyContinue'

if ($env:BUILDKITE -eq 'true') { throw 'Use a trusted administrator workstation, not a Buildkite job.' }
if ($Rotate -and -not $Apply) { throw '-Rotate requires -Apply.' }
if ($ClusterId -eq [guid]::Empty -or $QueueId -eq [guid]::Empty) { throw 'Cluster and queue IDs are required.' }
$origin = $null
if (-not [uri]::TryCreate($VaultAddress, [UriKind]::Absolute, [ref]$origin) -or
    $origin.Scheme -notin @('http','https') -or -not $origin.Host -or
    $origin.UserInfo -or $origin.Query -or $origin.Fragment -or $origin.AbsolutePath -ne '/') {
    throw 'VaultAddress must be an HTTP(S) origin.'
}
$VaultAddress = $VaultAddress.TrimEnd('/')
if ($origin.Scheme -eq 'http') {
    if (-not $AllowHttpLab -or $VaultAddress -cne 'http://vaultdev.gssira.com:8200') {
        throw 'HTTPS required except for the explicitly permitted isolated Vault lab.'
    }
    Write-Warning 'HTTP transmits credentials unencrypted. Use only on your isolated Vault lab network.'
}
$vaultAdminToken = [string]$env:VAULT_TOKEN
if ([string]::IsNullOrWhiteSpace($vaultAdminToken)) { throw 'Set VAULT_TOKEN using a masked local administrator prompt.' }
$buildkiteToken = $null

function Invoke-BootstrapRequest {
    param(
        [ValidateSet('GET','POST','PUT')][string]$Method,
        [string]$Uri,
        [hashtable]$Headers,
        $Body = $null,
        [switch]$Allow404
    )
    $safePath = ([uri]$Uri).AbsolutePath
    $request = @{
        Method = $Method; Uri = $Uri; Headers = $Headers
        TimeoutSec = 30; MaximumRedirection = 0
        SkipHttpErrorCheck = $true; ErrorAction = 'Stop'
    }
    if ($null -ne $Body) {
        $request.ContentType = 'application/json'
        $request.Body = ConvertTo-Json -InputObject $Body -Depth 20 -Compress
    }
    try { $response = Invoke-WebRequest @request }
    catch { throw "Transport failure: $Method $safePath. No response body logged." }

    $status = [int]$response.StatusCode
    if ($Allow404 -and $Method -eq 'GET' -and $status -eq 404) { return $null }
    if ($status -lt 200 -or $status -ge 300) {
        throw "API failure: $Method $safePath (HTTP $status). No response body logged."
    }
    if ([string]::IsNullOrWhiteSpace([string]$response.Content)) { return $null }
    try {
        $decoded = ConvertFrom-Json -InputObject ([string]$response.Content) -AsHashtable -NoEnumerate
        return ,$decoded
    }
    catch { throw "Unexpected JSON response: $Method $safePath." }
}

function Invoke-MaintenanceVault {
    param(
        [string]$Method, [string]$Path, $Body = $null,
        [string]$Token = $vaultAdminToken, [switch]$Anonymous, [switch]$Allow404
    )
    $headers = @{ 'X-Vault-Namespace' = $VaultNamespace }
    if (-not $Anonymous) {
        if ([string]::IsNullOrWhiteSpace($Token)) { throw 'Vault token missing.' }
        $headers['X-Vault-Token'] = $Token
    }
    return ,(Invoke-BootstrapRequest -Method $Method -Uri "$VaultAddress/v1/$Path" -Headers $headers -Body $Body -Allow404:$Allow404)
}

function Invoke-MaintenanceBuildkite {
    param([string]$Method, [string]$Path, $Body = $null)
    return ,(Invoke-BootstrapRequest -Method $Method -Uri "https://api.buildkite.com/v2/$Path" -Headers @{
        Authorization = "Bearer $buildkiteToken"
    } -Body $Body)
}

function Assert-SecretField {
    param([System.Collections.IDictionary]$Response, [string]$Field, [string]$Path)
    if ($null -eq $Response -or $null -eq $Response.data -or $null -eq $Response.data.data -or
        -not $Response.data.data.Contains($Field) -or
        [string]::IsNullOrWhiteSpace([string]$Response.data.data[$Field])) {
        throw "Vault secret is missing its required field '$Field': $Path. Create it in Vault and retry."
    }
}

function Normalize-Hcl {
    param([string]$Policy)
    # Compare the small fixed policy; don't replace an unfamiliar installed policy.
    return (($Policy -split '\r?\n' | Where-Object { $_ -notmatch '^\s*#' }) -join '') -replace '\s', ''
}

function Normalize-AccessPolicy {
    param([string]$Policy)
    # Normalize only cosmetic line endings / quote styles for these fixed scalars.
    $lines = @(
        foreach ($raw in ($Policy -split '\r?\n')) {
            $line = $raw.TrimEnd()
            if (-not $line.Trim()) { continue }
            if ($line -cmatch '^(?<prefix>(?:- |  )(?:pipeline_id|pipeline_slug|build_branch|cluster_queue_id): )(?<q>["'']?)(?<value>[A-Za-z0-9._/-]+)\k<q>$') {
                $Matches.prefix + $Matches.value
            }
            else { $line }
        }
    )
    return $lines -join "`n"
}

function Assert-BuildkiteSecretPolicy {
    param([System.Collections.IDictionary]$Record, [string]$Key, [string]$ExpectedPolicy)
    if ($null -eq $Record -or [string]$Record['key'] -cne $Key -or
        [string]$Record['id'] -notmatch '^[0-9a-fA-F-]{36}$' -or
        (Normalize-AccessPolicy ([string]$Record['policy'])) -cne (Normalize-AccessPolicy $ExpectedPolicy)) {
        throw "Buildkite secret metadata or access policy differs: $Key. Review manually; no automatic policy broadening."
    }
}

function Get-ClusterSecrets {
    param([string]$Path)
    $found = @{}
    for ($page = 1; $page -le 1000; $page++) {
        $batch = Invoke-MaintenanceBuildkite -Method GET -Path "${Path}?page=$page&per_page=100"
        if ($null -eq $batch -or $batch -isnot [array]) { throw 'Unexpected Buildkite secret collection.' }
        if ($batch.Count -eq 0) { return $found }
        foreach ($record in $batch) {
            if ($record -isnot [System.Collections.IDictionary] -or -not $record['key']) {
                throw 'Invalid Buildkite secret metadata.'
            }
            $key = [string]$record['key']
            if ($found.ContainsKey($key)) { throw 'Duplicate secret key or repeated pagination page.' }
            $found[$key] = $record
        }
    }
    throw 'Buildkite secret pagination limit exceeded.'
}

function Assert-VaultRole {
    param([System.Collections.IDictionary]$Role, [string]$Name)
    if ($null -eq $Role -or $null -eq $Role['data']) { throw "Vault AppRole missing: $Name" }
    $d = $Role['data']
    $policies = @($d['token_policies'])
    if ($policies.Count -ne 1 -or $policies[0] -cne $Name -or
        $d['bind_secret_id'] -ne $true -or $d['token_no_default_policy'] -ne $true -or
        [long]$d['token_ttl'] -lt 1 -or [long]$d['token_ttl'] -gt 900 -or
        [long]$d['token_max_ttl'] -lt 1 -or [long]$d['token_max_ttl'] -gt 1800 -or
        [long]$d['token_num_uses'] -ne 0 -or [long]$d['token_period'] -ne 0 -or
        [long]$d['secret_id_num_uses'] -ne 0 -or
        [long]$d['secret_id_ttl'] -lt 1 -or [long]$d['secret_id_ttl'] -gt 604800 -or
        $d['token_type'] -notin @('service','default')) {
        throw "Existing Vault AppRole differs from expected least-privilege settings: $Name. Review manually."
    }
}

function Publish-MaintenanceSecret {
    param(
        [string]$Path, [string]$Key, [string]$Value, [string]$Policy,
        [System.Collections.IDictionary]$Existing
    )
    if ([string]::IsNullOrWhiteSpace($Value)) { throw "Cannot publish empty value for $Key." }
    if ($null -ne $Existing) {
        $id = [string]$Existing['id']
        $current = Invoke-MaintenanceBuildkite -Method GET -Path "$Path/$id"
        Assert-BuildkiteSecretPolicy -Record $current -Key $Key -ExpectedPolicy $Policy
        Invoke-MaintenanceBuildkite -Method PUT -Path "$Path/$id/value" -Body @{ value = $Value } | Out-Null
    }
    else {
        Invoke-MaintenanceBuildkite -Method POST -Path $Path -Body @{
            key = $Key; value = $Value; policy = $Policy
            description = 'OpenTofu pipeline maintenance Vault AppRole credential'
        } | Out-Null
    }
}

Write-Host ''
Write-Host '=== OpenTofu pipeline maintenance bootstrap ===' -ForegroundColor Cyan
if ($Apply) { Write-Host 'Mode: APPLY' } else { Write-Host 'Mode: READ-ONLY PREFLIGHT' }
try {
    # Verify the administrator session and all inputs before writing anything.
    Invoke-MaintenanceVault -Method GET -Path 'auth/token/lookup-self' | Out-Null
    $management = Invoke-MaintenanceVault -Method GET -Path 'kv/data/platform/buildkite/api-token' -Allow404
    Assert-SecretField -Response $management -Field 'value' -Path 'kv/platform/buildkite/api-token'
    $buildkiteToken = [string]$management.data.data['value']
    $management = $null

    foreach ($access in @('read','write')) {
        $credentialPath = "platform/github/pipeline-maintenance-$access"
        $credential = Invoke-MaintenanceVault -Method GET -Path "kv/data/$credentialPath" -Allow404
        Assert-SecretField -Response $credential -Field 'token' -Path "kv/$credentialPath"
        $credential = $null
        Write-Host "[OK] GitHub credential field exists: $credentialPath"
        if ($EnableValidationStatus) {
            $statusCredentialPath = "platform/buildkite/pipeline-maintenance-$access"
            $statusCredential = Invoke-MaintenanceVault -Method GET -Path "kv/data/$statusCredentialPath" -Allow404
            Assert-SecretField -Response $statusCredential -Field 'token' -Path "kv/$statusCredentialPath"
            $statusCredential = $null
            Write-Host "[OK] Buildkite maintenance credential field exists: $statusCredentialPath"
        }
    }

    $base = "organizations/$BuildkiteOrganisation"
    $secretPath = "$base/clusters/$ClusterId/secrets"
    $queue = Invoke-MaintenanceBuildkite -Method GET -Path "$base/clusters/$ClusterId/queues/$QueueId"
    if ([string]$queue['id'] -ne [string]$QueueId -or [string]$queue['key'] -cne 'OpenTofu') {
        throw 'Expected OpenTofu queue not found in the selected cluster.'
    }
    Write-Host '[OK] OpenTofu queue'

    $pipelines = @{}
    foreach ($mode in @('audit','initialize','sync')) {
        $slug = "devops-platform-opentofu-pipeline-$mode"
        $p = Invoke-MaintenanceBuildkite -Method GET -Path "$base/pipelines/$slug"
        if ([string]$p['slug'] -cne $slug -or
            [string]$p['id'] -notmatch '^[0-9a-fA-F-]{36}$' -or
            [string]$p['cluster_id'] -ne [string]$ClusterId -or
            [string]$p['default_branch'] -cne 'main' -or
            $p['archived_at'] -or
            [string]$p['repository'] -notmatch '^(https://github\.com/|git@github\.com:)GurdipSCode/devops-buildkite-pipeline-templates(?:\.git)?$') {
            throw "Unexpected repository, branch, cluster or identity for pipeline: $slug"
        }
        $pipelines[$mode] = $p
        Write-Host "[OK] $slug"
    }

    $existing = Get-ClusterSecrets -Path $secretPath
    $plans = @()
    foreach ($access in @('read','write')) {
        $name = "platform-pipeline-maintenance-$access"
        $rolePath = "auth/approle/role/$name"
        $policyPath = "sys/policies/acl/$name"
        $credentialPath = "platform/github/pipeline-maintenance-$access"
        $hcl = @"
path "kv/data/$credentialPath" {
  capabilities = ["read"]
}

path "auth/token/revoke-self" {
  capabilities = ["update"]
}
"@
        if ($EnableValidationStatus) {
            $hcl += @"

path "kv/data/platform/buildkite/pipeline-maintenance-$access" {
  capabilities = ["read"]
}
"@
        }
        $currentPolicy = Invoke-MaintenanceVault -Method GET -Path $policyPath -Allow404
        if ($null -ne $currentPolicy) {
            $installed = $currentPolicy['policy']
            if (-not $installed -and $currentPolicy['data']) { $installed = $currentPolicy['data']['policy'] }
            if ((Normalize-Hcl ([string]$installed)) -cne (Normalize-Hcl $hcl)) {
                throw "Existing Vault ACL differs: $name. Review manually."
            }
        }
        $role = Invoke-MaintenanceVault -Method GET -Path $rolePath -Allow404
        if ($null -ne $role) { Assert-VaultRole -Role $role -Name $name }

        $allowed = if ($access -eq 'read') { @('audit','initialize','sync') } else { @('initialize','sync') }
        $policy = @(
            foreach ($mode in $allowed) {
                $p = $pipelines[$mode]
                "- pipeline_id: `"$($p['id'])`""
                "  pipeline_slug: `"$($p['slug'])`""
                '  build_branch: "main"'
                "  cluster_queue_id: `"$QueueId`""
            }
        ) -join "`n"

        $prefix = "devops_terraform_services_pipeline_maintenance_$access"
        $roleKey = "${prefix}_roleid"
        $secretKey = "${prefix}_secretid"
        $oldRole = $existing[$roleKey]
        $oldSecret = $existing[$secretKey]
        if ($oldRole) { Assert-BuildkiteSecretPolicy -Record $oldRole -Key $roleKey -ExpectedPolicy $policy }
        if ($oldSecret) { Assert-BuildkiteSecretPolicy -Record $oldSecret -Key $secretKey -ExpectedPolicy $policy }
        if ($oldSecret -and -not $oldRole) { throw "Incomplete credential pair for $name. Review manually." }
        if (($oldRole -or $oldSecret) -and ($null -eq $role -or $null -eq $currentPolicy)) {
            throw "Buildkite credentials already exist but their Vault role or policy is missing: $name"
        }

        $publish = $Rotate -or -not ($oldRole -and $oldSecret)
        $plans += @{
            Name = $name; RolePath = $rolePath; PolicyPath = $policyPath; Hcl = $hcl
            NeedPolicy = ($null -eq $currentPolicy); NeedRole = ($null -eq $role)
            CredentialPath = $credentialPath; Policy = $policy
            RoleKey = $roleKey; SecretKey = $secretKey
            OldRole = $oldRole; OldSecret = $oldSecret; Publish = $publish
        }
        Write-Host "[PLAN] $name : create policy=$($null -eq $currentPolicy), create role=$($null -eq $role), publish credentials=$publish"
    }
    if (-not $Apply) {
        Write-Host 'Preflight passed. Run again with -Apply to provision.' -ForegroundColor Green
        return
    }

    foreach ($plan in $plans) {
        $name = $plan.Name
        if ($plan.NeedPolicy) {
            Invoke-MaintenanceVault -Method POST -Path $plan.PolicyPath -Body @{ policy = $plan.Hcl } | Out-Null
        }
        if ($plan.NeedRole) {
            Invoke-MaintenanceVault -Method POST -Path $plan.RolePath -Body @{
                bind_secret_id = $true; token_policies = @($name)
                token_ttl = 900; token_max_ttl = 1800; token_explicit_max_ttl = 1800
                token_no_default_policy = $true; token_type = 'service'
                token_num_uses = 0; token_period = 0
                secret_id_ttl = 604800; secret_id_num_uses = 0
            } | Out-Null
        }
        Assert-VaultRole -Role (Invoke-MaintenanceVault -Method GET -Path $plan.RolePath) -Name $name
        if (-not $plan.Publish) {
            Write-Host "[SKIP] $name : existing compliant Buildkite pair not changed."
            Write-Warning 'Existing secret values are not readable through Buildkite. Use -Apply -Rotate if expired or invalid.'
            continue
        }

        $roleId = $null; $issued = $null; $testToken = $null
        $secretDeliveryAttempted = $false; $complete = $false
        try {
            $roleId = (Invoke-MaintenanceVault -Method GET -Path "$($plan.RolePath)/role-id").data.role_id
            if ([string]::IsNullOrWhiteSpace($roleId)) { throw "RoleID unavailable for $name." }
            $issued = (Invoke-MaintenanceVault -Method POST -Path "$($plan.RolePath)/secret-id" -Body @{}).data
            if (-not $issued['secret_id'] -or -not $issued['secret_id_accessor']) { throw "SecretID issuance failed for $name." }

            try {
                $login = Invoke-MaintenanceVault -Method POST -Path 'auth/approle/login' -Anonymous -Body @{
                    role_id = $roleId; secret_id = $issued['secret_id']
                }
                $testToken = [string]$login.auth.client_token
                $tokenPolicies = @($login.auth.policies)
                if (-not $testToken -or $tokenPolicies.Count -ne 1 -or $tokenPolicies[0] -cne $name) {
                    throw "AppRole token scope check failed for $name."
                }
                $credential = Invoke-MaintenanceVault -Method GET -Path "kv/data/$($plan.CredentialPath)" -Token $testToken
                Assert-SecretField -Response $credential -Field 'token' -Path $plan.CredentialPath
                $credential = $null
            }
            finally {
                if ($testToken) {
                    Invoke-MaintenanceVault -Method POST -Path 'auth/token/revoke-self' -Token $testToken | Out-Null
                    $testToken = $null
                }
                $login = $null
            }
            Publish-MaintenanceSecret -Path $secretPath -Key $plan.RoleKey -Value $roleId -Policy $plan.Policy -Existing $plan.OldRole
            # Do not revoke an ID if Buildkite might have accepted it before a transport failure.
            $secretDeliveryAttempted = $true
            Publish-MaintenanceSecret -Path $secretPath -Key $plan.SecretKey -Value $issued['secret_id'] -Policy $plan.Policy -Existing $plan.OldSecret
            $published = Get-ClusterSecrets -Path $secretPath
            Assert-BuildkiteSecretPolicy -Record $published[$plan.RoleKey] -Key $plan.RoleKey -ExpectedPolicy $plan.Policy
            Assert-BuildkiteSecretPolicy -Record $published[$plan.SecretKey] -Key $plan.SecretKey -ExpectedPolicy $plan.Policy
            $complete = $true
            Write-Host "[OK] $name : AppRole tested and Buildkite credentials published." -ForegroundColor Green
        }
        finally {
            if ($issued -and -not $complete) {
                if (-not $secretDeliveryAttempted -and $issued['secret_id_accessor']) {
                    try {
                        Invoke-MaintenanceVault -Method POST -Path "$($plan.RolePath)/secret-id-accessor/destroy" -Body @{
                            secret_id_accessor = $issued['secret_id_accessor']
                        } | Out-Null
                    }
                    catch { Write-Warning "Failed to confirm unused SecretID cleanup for $name; review Vault." }
                }
                elseif ($secretDeliveryAttempted) {
                    Write-Warning "Secret delivery may be partial for $name. Review Buildkite and Vault before retrying or revoking IDs."
                }
            }
            $issued = $null; $roleId = $null; $testToken = $null
        }
    }
    Write-Host 'Bootstrap complete. Run devops-platform-opentofu-pipeline-audit on main.' -ForegroundColor Green
    Write-Host 'SecretIDs expire within 7 days. Rotate before expiry; retire old accessors after verifying replacement.'
}
finally {
    $vaultAdminToken = $null
    $buildkiteToken = $null
    $management = $null
    $credential = $null
}
