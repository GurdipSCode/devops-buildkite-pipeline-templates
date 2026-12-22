#requires -Version 7.2
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)][string]$VaultAddress,
    [Parameter(Mandatory)][ValidatePattern('^DevOps/opentofu-services/[a-z][a-z0-9-]{0,62}/(dev|prd)$')][string]$Namespace
)
Set-StrictMode -Version Latest
$ErrorActionPreference='Stop'
if ($env:BUILDKITE -eq 'true') { throw 'Run this operator helper outside CI.' }
if ([string]::IsNullOrWhiteSpace($env:VAULT_TOKEN)) { throw 'Set VAULT_TOKEN using a scoped operator session.' }
$uri = $null
if (-not [Uri]::TryCreate($VaultAddress,[UriKind]::Absolute,[ref]$uri) -or
    -not $uri.Host -or $uri.UserInfo -or $uri.Query -or $uri.Fragment -or $uri.AbsolutePath -ne '/' -or
    ($uri.Scheme -ne 'https' -and $VaultAddress.TrimEnd('/') -cne 'http://vaultdev.gssira.com:8200')) { throw 'Invalid Vault origin.' }
if ($uri.Scheme -eq 'http') { Write-Warning 'Lab HTTP only; do not use live credentials.' }
$endpoint="$($VaultAddress.TrimEnd('/'))/v1/kv/data/backend"
$headers=@{'X-Vault-Token'=$env:VAULT_TOKEN;'X-Vault-Namespace'=$Namespace}
try {
    $response=Invoke-RestMethod -Method Get -Uri $endpoint -Headers $headers -TimeoutSec 30 -MaximumRedirection 0
    $data=$response.data.data | ConvertTo-Json -Depth 30 | ConvertFrom-Json -AsHashtable
    $version=[int]$response.data.metadata.version
    if ($version -lt 1 -or -not $data.ContainsKey('address')) { throw 'Backend secret has not been provisioned.' }
    if ($data.ContainsKey('plan_encryption_passphrase')) {
        if ([string]$data['plan_encryption_passphrase'] -cnotmatch '^[A-Za-z0-9+/]{43}=$') { throw 'Existing encryption key is invalid; refusing overwrite.' }
        Write-Host '[OK] Existing plan key retained.'
        return
    }
    if ($PSCmdlet.ShouldProcess("$Namespace/kv/backend",'Add random plan encryption passphrase with CAS')) {
        $bytes=[byte[]]::new(32)
        $rng=[Security.Cryptography.RandomNumberGenerator]::Create()
        try {
            $rng.GetBytes($bytes)
            $data['plan_encryption_passphrase']=[Convert]::ToBase64String($bytes)
            $body=@{options=@{cas=$version};data=$data} | ConvertTo-Json -Depth 30 -Compress
            Invoke-RestMethod -Method Post -Uri $endpoint -Headers $headers -ContentType 'application/json' -Body $body -TimeoutSec 30 -MaximumRedirection 0 | Out-Null
            Write-Host '[OK] Plan encryption key added to existing backend secret.'
        }
        finally { $rng.Dispose(); [Array]::Clear($bytes,0,$bytes.Length);$body=$null }
    }
}
catch { throw 'Vault key initialization failed. Check operator read/update ACL, secret existence or CAS conflict; no value was printed.' }
finally { $data=$null; $response=$null; $headers=$null }
