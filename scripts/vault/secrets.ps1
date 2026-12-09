function Import-DeploymentSecrets(
    $manifest,
    [System.Collections.Generic.List[string]]$injected
) {
    foreach ($entry in $manifest.secrets) {

        if ($entry.env -notmatch '^(TF_HTTP_ADDRESS|TF_HTTP_LOCK_ADDRESS|TF_HTTP_UNLOCK_ADDRESS|TF_HTTP_LOCK_METHOD|TF_HTTP_UNLOCK_METHOD|TF_HTTP_USERNAME|TF_HTTP_PASSWORD|OCTOPUS_APIKEY|NETBOX_[A-Z_]+|TF_VAR_[a-zA-Z0-9_]+|NETLIFY_TOKEN|GITHUB_TOKEN|ARM_CLIENT_SECRET)$') {
            throw 'Unsupported secret variable'
        }

        $path = [Environment]::GetEnvironmentVariable(
            $entry.path_env
        )

        if (!$path -or !$entry.field) {
            throw 'Missing Vault secret configuration'
        }

        $value = vault kv get "-field=$($entry.field)" $path

        if ($LASTEXITCODE -ne 0 -or !$value) {
            throw "Vault retrieval failed for $($entry.env)"
        }

        [Environment]::SetEnvironmentVariable(
            $entry.env,
            ($value -join "`n"),
            'Process'
        )

        $injected.Add($entry.env)
    }

    foreach ($name in $manifest.required_env) {
        if (![Environment]::GetEnvironmentVariable($name)) {
            throw "Missing environment variable: $name"
        }
    }
}
