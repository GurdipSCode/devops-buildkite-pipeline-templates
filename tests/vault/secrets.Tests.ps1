BeforeAll { . "$PSScriptRoot/../../scripts/vault/secrets.ps1" }
Describe 'Dynamic provider mappings' {
    It 'allows <Name>' -ForEach @(@{Name='TF_VAR_kosli_api_token'},@{Name='OCTOPUS_APIKEY'},@{Name='ARM_CLIENT_ID'}) { { Assert-DeploymentVariable $Name } | Should -Not -Throw }
    It 'rejects <Name>' -ForEach @(@{Name='PATH'},@{Name='VAULT_TOKEN'},@{Name='TF_HTTP_PASSWORD'},@{Name='BUILDKITE_API_TOKEN'},@{Name='TF_CLI_ARGS'}) { { Assert-DeploymentVariable $Name } | Should -Throw }
    BeforeEach {
        $script:oldNamespace = $env:VAULT_NAMESPACE
        $env:VAULT_NAMESPACE = 'DevOps/opentofu-services/kosli/dev'
        Mock Get-DeploymentKv {
            switch ($Path) {
                mappings { @{schema_version=1;provider='kosli';configuration=@(@{field='KOSLI_ORG';environmentVariable='TF_VAR_kosli_org';required=$true;type='string'});credentials=@(@{field='api_token';environmentVariable='TF_VAR_kosli_api_token';required=$true})} }
                config { @{DEPLOY_ENV='dev';TF_VAR_FILE='environments/dev.tfvars';KOSLI_ORG='example'} }
                backend { @{address='https://example.invalid/state';lock_address='https://example.invalid/lock';unlock_address='https://example.invalid/unlock';lock_method='POST';unlock_method='POST';username='test';password='fake'} }
                'providers/kosli' { @{api_token='fake-token'} }
            }
        }
    }
    AfterEach { $env:VAULT_NAMESPACE = $script:oldNamespace }
    It 'resolves configuration, credentials and backend' {
        $values = Get-DeploymentVariables -Token 'fake'
        $values.TF_VAR_kosli_org | Should -Be 'example'
        $values.TF_VAR_kosli_api_token | Should -Be 'fake-token'
        $values.TF_HTTP_LOCK_METHOD | Should -Be 'POST'
    }
    It 'rejects missing required credentials' {
        Mock Get-DeploymentKv { @{} } -ParameterFilter { $Path -eq 'providers/kosli' }
        { Get-DeploymentVariables -Token 'fake' } | Should -Throw '*Missing required field*'
    }
}
