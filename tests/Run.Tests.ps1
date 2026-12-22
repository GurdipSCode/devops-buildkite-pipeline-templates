BeforeAll { $root = Join-Path $PSScriptRoot '../scripts'; . (Join-Path $root 'backends/lynx/lynx.ps1') }
Describe 'Lynx endpoint validation' {
    BeforeEach { foreach ($n in @('TF_HTTP_ADDRESS','TF_HTTP_LOCK_ADDRESS','TF_HTTP_UNLOCK_ADDRESS')) { [Environment]::SetEnvironmentVariable($n,'https://lynx.example.invalid/state') } }
    AfterEach { foreach ($n in @('TF_HTTP_ADDRESS','TF_HTTP_LOCK_ADDRESS','TF_HTTP_UNLOCK_ADDRESS')) { Remove-Item "Env:$n" -ErrorAction SilentlyContinue } }
    It 'accepts HTTPS' { { Assert-LynxBackend } | Should -Not -Throw }
    It 'rejects HTTP' { $env:TF_HTTP_ADDRESS='http://lynx.example.invalid'; { Assert-LynxBackend } | Should -Throw }
}
Describe 'Deployment variable injection' {
    BeforeAll { . "$PSScriptRoot/../scripts/vault/secrets.ps1" }
    It 'tracks injected variables for cleanup' {
        Mock Get-DeploymentVariables { @{TF_VAR_test_mapping='fake'} }
        $names = [System.Collections.Generic.List[string]]::new()
        try {
            Import-DeploymentSecrets -Token 'fake' -Injected $names
            $names | Should -Contain 'TF_VAR_test_mapping'
            $env:TF_VAR_test_mapping | Should -Be 'fake'
        } finally { Remove-Item Env:TF_VAR_test_mapping -ErrorAction SilentlyContinue }
    }
}
