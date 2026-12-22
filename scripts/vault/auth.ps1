function Connect-DeploymentVault {
    $uri = $null
    if (-not [uri]::TryCreate($env:VAULT_ADDR,[UriKind]::Absolute,[ref]$uri) -or !$uri.Host -or $uri.UserInfo -or $uri.Query -or $uri.Fragment -or $uri.AbsolutePath -ne '/') { throw 'Invalid Vault address' }
    if ($uri.Scheme -ne 'https' -and $env:VAULT_ADDR.TrimEnd('/') -cne 'http://vaultdev.gssira.com:8200') { throw 'Vault HTTPS required except approved dev endpoint' }
    try {
        if (!$env:VAULT_NAMESPACE -or !$env:VAULT_APPROLE_ROLE_ID -or !$env:VAULT_APPROLE_SECRET_ID) { throw 'Missing Vault AppRole configuration' }
        $body = @{role_id=$env:VAULT_APPROLE_ROLE_ID;secret_id=$env:VAULT_APPROLE_SECRET_ID} | ConvertTo-Json -Compress
        try { $login = Invoke-RestMethod -Method Post -Uri "$($env:VAULT_ADDR.TrimEnd('/'))/v1/auth/approle/login" -Headers @{'X-Vault-Namespace'=$env:VAULT_NAMESPACE} -ContentType 'application/json' -Body $body -MaximumRedirection 0 -TimeoutSec 30 } catch { throw 'Vault AppRole login failed' }
        if (!$login.auth.client_token) { throw 'Vault login returned no token' }
        return $login.auth.client_token
    } finally { Remove-Item Env:VAULT_APPROLE_ROLE_ID,Env:VAULT_APPROLE_SECRET_ID -ErrorAction SilentlyContinue }
}
