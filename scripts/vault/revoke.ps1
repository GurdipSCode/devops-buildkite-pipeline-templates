function Disconnect-DeploymentVault {
    param([string]$SessionToken)
    if ($SessionToken) {
        try { Invoke-RestMethod -Method Post -Uri "$($env:VAULT_ADDR.TrimEnd('/'))/v1/auth/token/revoke-self" -Headers @{'X-Vault-Namespace'=$env:VAULT_NAMESPACE;'X-Vault-Token'=$SessionToken} -MaximumRedirection 0 -TimeoutSec 30 | Out-Null } catch { Write-Warning 'Vault token revocation failed; TTL applies' }
    }
    Remove-Item Env:VAULT_APPROLE_ROLE_ID,Env:VAULT_APPROLE_SECRET_ID -ErrorAction SilentlyContinue
}
