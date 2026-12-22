function Get-DeploymentKv {
    param([string]$Path, [string]$Token)
    try {
        $response = Invoke-RestMethod -Method Get -Uri "$($env:VAULT_ADDR.TrimEnd('/'))/v1/kv/data/$Path" -Headers @{'X-Vault-Namespace'=$env:VAULT_NAMESPACE; 'X-Vault-Token'=$Token} -MaximumRedirection 0 -TimeoutSec 30
        if ($null -eq $response.data.data) { throw 'Empty secret' }
        return ($response.data.data | ConvertTo-Json -Depth 30 | ConvertFrom-Json -AsHashtable)
    } catch { throw "Vault read failed: kv/$Path" }
}
function Assert-DeploymentVariable {
    param([string]$Name)
    if ($Name -cnotmatch '^(TF_VAR_[a-zA-Z0-9_]+|OCTOPUS_[A-Z0-9_]+|NETBOX_[A-Z0-9_]+|NETLIFY_[A-Z0-9_]+|GITHUB_[A-Z0-9_]+|ARM_[A-Z0-9_]+|MONDOO_[A-Z0-9_]+|PROXMOX_VE_[A-Z0-9_]+)$') { throw "Unsupported provider variable: $Name" }
}
function Get-DeploymentVariables {
    param([string]$Token)
    if ($env:VAULT_NAMESPACE -cnotmatch '^DevOps/opentofu-services/([a-z][a-z0-9-]{0,62})/(dev|prd)$') { throw 'Invalid deployment namespace' }
    $provider = $Matches[1]; $environment = $Matches[2]
    $mapping = Get-DeploymentKv -Path mappings -Token $Token
    if ($mapping.schema_version -ne 1 -or $mapping.provider -cne $provider -or $mapping.configuration -isnot [array] -or $mapping.credentials -isnot [array]) { throw 'Invalid provider mappings' }
    $config = Get-DeploymentKv -Path config -Token $Token
    $backend = Get-DeploymentKv -Path backend -Token $Token
    $credentials = @{}
    if ($mapping.credentials.Count -gt 0) { $credentials = Get-DeploymentKv -Path "providers/$provider" -Token $Token }
    if ($config.DEPLOY_ENV -cne $environment -or $config.TF_VAR_FILE -cne "environments/$environment.tfvars") { throw 'Environment configuration mismatch' }
    $values = @{ DEPLOY_ENV=$environment; TF_VAR_FILE=$config.TF_VAR_FILE }
    $seen = @{}
    foreach ($section in @('configuration','credentials')) {
        $source = if ($section -eq 'configuration') { $config } else { $credentials }
        foreach ($entry in $mapping[$section]) {
            $name = [string]$entry.environmentVariable; $field = [string]$entry.field
            Assert-DeploymentVariable $name
            if ($field -cnotmatch '^[a-zA-Z][a-zA-Z0-9_]*$' -or $entry.required -isnot [bool] -or $seen.ContainsKey($name)) { throw 'Invalid or duplicate mapping' }
            $seen[$name] = $true
            $value = $source[$field]
            if ($null -eq $value -or ($value -is [string] -and [string]::IsNullOrWhiteSpace($value))) {
                if ($entry.required) { throw "Missing required field: $field" }
                $values[$name] = $null; continue
            }
            if ($section -eq 'credentials' -and $value -isnot [string]) { throw "Invalid credential type: $field" }
            if ($section -eq 'configuration') {
                switch ($entry.type) {
                    'string' { if ($value -isnot [string]) { throw "Invalid string: $field" } }
                    'boolean' { if ($value -isnot [bool]) { throw "Invalid boolean: $field" } }
                    'integer' { if ($value -isnot [int] -and $value -isnot [long]) { throw "Invalid integer: $field" } }
                    'uri' { $uri=$null; if ($value -isnot [string] -or -not [uri]::TryCreate($value,[UriKind]::Absolute,[ref]$uri) -or $uri.Scheme -notin @('http','https') -or !$uri.Host -or $uri.UserInfo -or $uri.Query -or $uri.Fragment) { throw "Invalid URI: $field" } }
                    default { throw "Unknown configuration type: $field" }
                }
            }
            $values[$name] = if ($value -is [bool]) { $value.ToString().ToLowerInvariant() } else { [string]$value }
        }
    }
    foreach ($field in @('address','lock_address','unlock_address','lock_method','unlock_method','username','password')) {
        if ($backend[$field] -isnot [string] -or [string]::IsNullOrWhiteSpace($backend[$field])) { throw "Missing backend field: $field" }
        $values["TF_HTTP_$($field.ToUpperInvariant())"] = $backend[$field]
    }
    return $values
}
function Import-DeploymentSecrets {
    param([string]$Token, [System.Collections.Generic.List[string]]$Injected)
    $values = Get-DeploymentVariables -Token $Token
    foreach ($name in $values.Keys) {
        $Injected.Add($name)
        [Environment]::SetEnvironmentVariable($name,$values[$name],'Process')
    }
}
