#requires -Version 7.4
BeforeAll {
    $root = (Resolve-Path (Join-Path $PSScriptRoot '../..')).Path
    . (Join-Path $root 'scripts/maintenance/platform-sync-steps.ps1')
    . (Join-Path $root 'scripts/maintenance/platform-sync-artifacts.ps1')
    $script:sampleJob = '12345678-1234-1234-1234-123456789abc'
}

Describe 'Fleet sync dynamic graph' {
    It 'skips pipeline write and merge gates when there is no eligible work' {
        $steps = @(Get-PlatformNextSteps -Stage Pipelines -HasEligible $false)
        $steps.Count | Should -Be 1
        $steps[0].key | Should -Be 'platform-standards-preview'
        $steps[0].depends_on | Should -Be 'platform-start'
        $steps[0].secrets.VAULT_APPROLE_ROLE_ID | Should -Be 'devops_terraform_services_pipeline_maintenance_read_roleid'
    }
    It 'requires both approvals and merge confirmation before the standards stage' {
        $steps = @(Get-PlatformNextSteps -Stage Pipelines -HasEligible $true)
        $steps.Count | Should -Be 4
        $steps[0].fields[0].key | Should -Be 'platform-pipeline-approved-checksum'
        $steps[1].key | Should -Be 'platform-pipelines-apply'
        $steps[1].depends_on | Should -Be 'platform-pipeline-approval'
        $steps[1].secrets.VAULT_APPROLE_ROLE_ID | Should -Be 'devops_terraform_services_pipeline_maintenance_write_roleid'
        $steps[1].concurrency_group | Should -Be 'devops-platform-pipeline-maintenance'
        $steps[2].depends_on | Should -Be $steps[1].key
        $steps[3].depends_on | Should -Be $steps[2].key
    }
    It 'skips standards write for a no-op and uses a read-only audit' {
        $steps = @(Get-PlatformNextSteps -Stage Standards -HasEligible $false)
        $steps.Count | Should -Be 1
        $steps[0].key | Should -Be 'platform-verify'
        $steps[0].depends_on | Should -Be 'platform-standards-preview'
    }
    It 'requires separate standards checksum approval and merge before verification' {
        $steps = @(Get-PlatformNextSteps -Stage Standards -HasEligible $true)
        $steps.Count | Should -Be 4
        $steps[0].fields[0].key | Should -Be 'platform-standards-approved-checksum'
        $steps[1].depends_on | Should -Be $steps[0].key
        $steps[2].depends_on | Should -Be $steps[1].key
        $steps[3].key | Should -Be 'platform-verify'
        $steps[3].depends_on | Should -Be $steps[2].key
        $steps[3].secrets.VAULT_APPROLE_ROLE_ID | Should -Be 'devops_terraform_services_pipeline_maintenance_read_roleid'
    }
}

Describe 'Fleet artifact names' {
    It 'uses flat job-specific artifact names' {
        Get-PlatformArtifactName -Kind pipeline-preview -JobId $sampleJob |
            Should -Be "platform-pipeline-preview-$sampleJob.json"
    }
    It 'rejects path traversal or invalid IDs' {
        { Get-PlatformArtifactName -Kind pipeline-preview -JobId '../preview' } | Should -Throw
    }
}
