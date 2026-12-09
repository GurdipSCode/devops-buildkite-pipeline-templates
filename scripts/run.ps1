param([Parameter(Mandatory)][ValidateSet('plan','apply')][string]$Action)
$ErrorActionPreference = 'Stop'
$manifest = Get-Content -Raw .buildkite/secrets.json | ConvertFrom-Json
$injected = @()
$sessionToken = $null
try {
    if (!$env:VAULT_ADDR -or !$env:VAULT_NAMESPACE -or !$env:VAULT_APPROLE_CREDENTIAL) { throw 'Missing Vault AppRole configuration' }
    $uri=[uri]$env:VAULT_ADDR
    if ($uri.Scheme -ne 'https' -or $uri.UserInfo) { throw 'Vault HTTPS required' }
    $credential=$env:VAULT_APPROLE_CREDENTIAL | ConvertFrom-Json
    Remove-Item Env:VAULT_APPROLE_CREDENTIAL
    $login=Invoke-RestMethod -Method Post -Uri "$($env:VAULT_ADDR.TrimEnd('/'))/v1/auth/approle/login" -Headers @{'X-Vault-Namespace'=$env:VAULT_NAMESPACE} -ContentType 'application/json' -Body (ConvertTo-Json @{role_id=$credential.role_id;secret_id=$credential.secret_id} -Compress)
    $credential=$null
    $sessionToken=$login.auth.client_token
    if (!$sessionToken) { throw 'Vault login returned no token' }
    $env:VAULT_TOKEN=$sessionToken
    foreach ($entry in $manifest.secrets) {
        if ($entry.env -notmatch '^(TF_HTTP_ADDRESS|TF_HTTP_LOCK_ADDRESS|TF_HTTP_UNLOCK_ADDRESS|TF_HTTP_LOCK_METHOD|TF_HTTP_UNLOCK_METHOD|TF_HTTP_USERNAME|TF_HTTP_PASSWORD|OCTOPUS_APIKEY|NETBOX_[A-Z_]+|TF_VAR_[a-zA-Z0-9_]+|NETLIFY_TOKEN|GITHUB_TOKEN|ARM_CLIENT_SECRET)$') { throw 'Unsupported secret variable' }
        $path = [Environment]::GetEnvironmentVariable($entry.path_env)
        if (!$path -or !$entry.field) { throw 'Missing Vault secret configuration' }
        $value = vault kv get "-field=$($entry.field)" $path
        if ($LASTEXITCODE -ne 0 -or !$value) { throw "Vault retrieval failed for $($entry.env)" }
        [Environment]::SetEnvironmentVariable($entry.env, ($value -join "`n"), 'Process')
        $injected += $entry.env
    }
    foreach ($name in $manifest.required_env) {
        if (![Environment]::GetEnvironmentVariable($name)) { throw "Missing environment variable: $name" }
    }
    foreach ($name in @('TF_HTTP_ADDRESS','TF_HTTP_LOCK_ADDRESS','TF_HTTP_UNLOCK_ADDRESS')) {
        $uri = $null
        if (![Uri]::TryCreate([Environment]::GetEnvironmentVariable($name), [UriKind]::Absolute, [ref]$uri) -or $uri.Scheme -ne 'https' -or $uri.UserInfo) { throw "Invalid HTTPS backend endpoint: $name" }
    }
    tofu init -input=false -reconfigure
    if ($LASTEXITCODE -ne 0) { throw 'Init failed' }
    if ($Action -eq 'plan') {
        tofu validate
        if ($LASTEXITCODE -ne 0) { throw 'Validation failed' }
        tofu plan -input=false -out=tfplan
    } else {
        tofu apply -input=false tfplan
    }
    if ($LASTEXITCODE -ne 0) { throw "OpenTofu $Action failed" }
} finally {
    if ($sessionToken) {
        try { Invoke-RestMethod -Method Post -Uri "$($env:VAULT_ADDR.TrimEnd('/'))/v1/auth/token/revoke-self" -Headers @{'X-Vault-Namespace'=$env:VAULT_NAMESPACE;'X-Vault-Token'=$sessionToken} | Out-Null } catch { Write-Warning 'Vault token revocation failed; TTL applies' }
    }
    Remove-Item Env:VAULT_TOKEN,Env:VAULT_APPROLE_CREDENTIAL -ErrorAction SilentlyContinue
    foreach ($name in $injected) { Remove-Item "Env:$name" -ErrorAction SilentlyContinue }
    Remove-Variable value -ErrorAction SilentlyContinue
}
