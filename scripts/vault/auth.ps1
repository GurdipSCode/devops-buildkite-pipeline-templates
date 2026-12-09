function Connect-DeploymentVault {
    if (
        !$env:VAULT_ADDR -or
        !$env:VAULT_NAMESPACE -or
        !$env:VAULT_APPROLE_CREDENTIAL
    ) {
        throw 'Missing Vault AppRole configuration'
    }

    $uri = [uri]$env:VAULT_ADDR

    if ($uri.Scheme -ne 'https' -or $uri.UserInfo) {
        throw 'Vault HTTPS required'
    }

    $credential = $env:VAULT_APPROLE_CREDENTIAL |
        ConvertFrom-Json

    Remove-Item Env:VAULT_APPROLE_CREDENTIAL

    $login = Invoke-RestMethod `
        -Method Post `
        -Uri "$($env:VAULT_ADDR.TrimEnd('/'))/v1/auth/approle/login" `
        -Headers @{
            'X-Vault-Namespace' = $env:VAULT_NAMESPACE
        } `
        -ContentType 'application/json' `
        -Body (ConvertTo-Json @{
            role_id   = $credential.role_id
            secret_id = $credential.secret_id
        } -Compress)

    $credential = $null

    $sessionToken = $login.auth.client_token

    if (!$sessionToken) {
        throw 'Vault login returned no token'
    }

    $env:VAULT_TOKEN = $sessionToken

    return $sessionToken
}
