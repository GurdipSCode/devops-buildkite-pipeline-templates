function Disconnect-DeploymentVault($sessionToken) {
    if ($sessionToken) {
        try {
            Invoke-RestMethod `
                -Method Post `
                -Uri "$($env:VAULT_ADDR.TrimEnd('/'))/v1/auth/token/revoke-self" `
                -Headers @{
                    'X-Vault-Namespace' = $env:VAULT_NAMESPACE
                    'X-Vault-Token'     = $sessionToken
                } | Out-Null
        }
        catch {
            Write-Warning 'Vault token revocation failed; TTL applies'
        }
    }

    Remove-Item `
        Env:VAULT_TOKEN, Env:VAULT_APPROLE_CREDENTIAL `
        -ErrorAction SilentlyContinue
}
