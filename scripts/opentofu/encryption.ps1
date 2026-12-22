function Enable-PlanEncryption {
    param([string]$Token,[System.Collections.Generic.List[string]]$Injected)
    $backend = Get-DeploymentKv -Path backend -Token $Token
    $passphrase = [string]$backend['plan_encryption_passphrase']
    # Operator creates exactly 32 random bytes encoded as base64 in the existing
    # Vault backend secret. Validate before interpolating into the HCL.
    if ($passphrase -cnotmatch '^[A-Za-z0-9+/]{43}=$') { throw 'Missing/invalid Vault backend.plan_encryption_passphrase. Run the operator initialization helper.' }
    $bytes = [Convert]::FromBase64String($passphrase)
    try { if ($bytes.Length -ne 32) { throw 'Invalid encryption key length.' } }
    finally { [Array]::Clear($bytes,0,$bytes.Length) }
    if (-not [string]::IsNullOrEmpty($env:TF_ENCRYPTION)) { throw 'Unexpected inherited TF_ENCRYPTION. Review existing encryption settings before migration.' }
    # Only PLAN encryption is added; existing Lynx state is not migrated.
    # There is no unencrypted fallback in this configuration.
    $env:TF_ENCRYPTION = @"
key_provider "pbkdf2" "platform_plan" {
  passphrase = "$passphrase"
}
method "aes_gcm" "platform_plan" {
  keys = key_provider.pbkdf2.platform_plan
}
plan {
  method = method.aes_gcm.platform_plan
  enforced = true
}
"@
    $Injected.Add('TF_ENCRYPTION')
    $passphrase = $null
    $backend = $null
}
