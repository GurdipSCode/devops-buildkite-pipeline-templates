#requires -Version 7.4
BeforeAll {
    . (Join-Path $PSScriptRoot '../../scripts/maintenance/maintenance-common.ps1')
}
Describe 'Reusable module pipeline maintenance' {
    BeforeEach {
        $repo = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $source = (Resolve-Path (Join-Path $PSScriptRoot '../../templates/module/.buildkite')).Path
        $null = New-Item -ItemType Directory -Path $repo
        Set-Content -LiteralPath (Join-Path $repo 'main.tf') -Value '# module source'
        Mock Invoke-MaintenanceNative { return }
    }
    It 'manages only module pipeline files and a module manifest' {
        $change = Get-ServicePipelineChange -RepositoryRoot $repo -Source $source -Provider checkly -Commit ('a' * 40) -RepositoryType module
        $change.ChangedFiles.Count | Should -Be 3
        foreach ($name in @('pipeline.yml','module-ci.ps1','module.json')) {
            $change.ChangedFiles | Should -Contain $name
        }
        Set-ServicePipelineFiles -Change $change
        $json = Get-Content -LiteralPath (Join-Path $repo '.buildkite/module.json') -Raw | ConvertFrom-Json
        $json.module | Should -BeExactly 'checkly'
        (Test-Path (Join-Path $repo '.buildkite/deploy.yml')) | Should -BeFalse
        $next = Get-ServicePipelineChange -RepositoryRoot $repo -Source $source -Provider checkly -Commit ('a' * 40) -RepositoryType module
        $next.ChangedFiles.Count | Should -Be 0
    }
    It 'rejects an existing service pipeline manifest' {
        $null = New-Item -ItemType Directory -Path (Join-Path $repo '.buildkite')
        Set-Content -LiteralPath (Join-Path $repo '.buildkite/service.json') -Value '{}'
        { Get-ServicePipelineChange -RepositoryRoot $repo -Source $source -Provider checkly -Commit ('a' * 40) -RepositoryType module } | Should -Throw
    }
    It 'scopes discovery to repository type' {
        Mock Invoke-MaintenanceNative {
            '[{"name":"devops-terraform-services-checkly","nameWithOwner":"GurdipSCode/devops-terraform-services-checkly","defaultBranchRef":{"name":"main"},"isArchived":false,"isFork":false},{"name":"devops-terraform-modules-checkly","nameWithOwner":"GurdipSCode/devops-terraform-modules-checkly","defaultBranchRef":{"name":"main"},"isArchived":false,"isFork":false}]'
        }
        $targets = @(Get-ServiceRepositoryTarget -Owner GurdipSCode -All -RepositoryType module)
        $targets.Count | Should -Be 1
        $targets[0].Repository | Should -BeExactly 'GurdipSCode/devops-terraform-modules-checkly'
    }
}
