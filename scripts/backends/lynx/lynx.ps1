foreach ($name in @('STATE_URL','LOCK_URL','UNLOCK_URL','LOCK_METHOD','UNLOCK_METHOD')) {
    $value = [Environment]::GetEnvironmentVariable("LYNX_$name")
    if (!$value) { throw "Missing LYNX_$name" }
    $target = switch ($name) {
        'STATE_URL' { 'ADDRESS' }
        'LOCK_URL' { 'LOCK_ADDRESS' }
        'UNLOCK_URL' { 'UNLOCK_ADDRESS' }
        default { $name }
    }
    [Environment]::SetEnvironmentVariable("TF_HTTP_$target", $value)
}
$path = "secret/terraform/backends/lynx/$env:TERRAFORM_PROVIDER/$env:DEPLOY_ENV"
$env:TF_HTTP_USERNAME = Get-VaultField $path 'username'
$env:TF_HTTP_PASSWORD = Get-VaultField $path 'password'
