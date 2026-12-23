#requires -Version 7.4

BeforeAll {
    . (Join-Path $PSScriptRoot '../../scripts/maintenance/maintenance-common.ps1')
    $script:ReviewedCommit = 'a' * 40
    $script:NewCommit = 'b' * 40
}

Describe 'Managed service pipeline files' {
    BeforeEach {
        $script:Repo = Join-Path $TestDrive ('repo-' + [guid]::NewGuid().ToString('N'))
        $script:Source = Join-Path $TestDrive ('source-' + [guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $script:Repo, $script:Source
        foreach ($name in (Get-ManagedPipelineFiles)) {
            Set-Content -LiteralPath (Join-Path $script:Source $name) -Value "reviewed $name" -Encoding utf8NoBOM
        }

        Set-Content -LiteralPath (Join-Path $script:Repo 'main.tf') -Value '# Existing Terraform' -Encoding utf8NoBOM

        Mock Invoke-MaintenanceNative { return }
    }

    It 'plans exactly the seven managed files for a new provider' {
        $change = Get-ServicePipelineChange -RepositoryRoot $script:Repo -Source $script:Source `
            -Provider 'teamcity' -Commit $script:ReviewedCommit

        $change.HasManifest | Should -BeFalse
        $change.ChangedFiles.Count | Should -Be 7
        $change.ChangedFiles | Should -Contain 'service.json'
        Test-Path -LiteralPath (Join-Path $script:Repo '.buildkite') | Should -BeFalse
    }

    It 'initializes the manifest and leaves Terraform source untouched' {
        $change = Get-ServicePipelineChange -RepositoryRoot $script:Repo -Source $script:Source `
            -Provider 'teamcity' -Commit $script:ReviewedCommit

        Set-ServicePipelineFiles -Change $change

        $manifest = Get-Content -LiteralPath (Join-Path $script:Repo '.buildkite/service.json') -Raw |
            ConvertFrom-Json -AsHashtable
        $manifest.provider | Should -BeExactly 'teamcity'
        $manifest.templates_commit | Should -BeExactly $script:ReviewedCommit
        $manifest.templates_repository | Should -BeExactly (Get-MaintenanceTemplateRepository)
        (Get-Content -LiteralPath (Join-Path $script:Repo 'main.tf') -Raw).Trim() |
            Should -BeExactly '# Existing Terraform'
    }

    It 'is idempotent after installing the current templates' {
        $first = Get-ServicePipelineChange -RepositoryRoot $script:Repo -Source $script:Source `
            -Provider 'teamcity' -Commit $script:ReviewedCommit
        Set-ServicePipelineFiles -Change $first

        $second = Get-ServicePipelineChange -RepositoryRoot $script:Repo -Source $script:Source `
            -Provider 'teamcity' -Commit $script:ReviewedCommit

        $second.HasManifest | Should -BeTrue
        $second.CurrentPin | Should -BeExactly $script:ReviewedCommit
        $second.ChangedFiles.Count | Should -Be 0
    }

    It 'preserves unrelated service metadata and other pipeline files when upgrading' {
        $first = Get-ServicePipelineChange -RepositoryRoot $script:Repo -Source $script:Source `
            -Provider 'teamcity' -Commit $script:ReviewedCommit
        Set-ServicePipelineFiles -Change $first

        $manifestPath = Join-Path $script:Repo '.buildkite/service.json'
        $manifest = Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json -AsHashtable
        $manifest['custom_setting'] = 'keep this value'
        Set-Content -LiteralPath $manifestPath -Value (ConvertTo-Json -InputObject $manifest) -Encoding utf8NoBOM
        Set-Content -LiteralPath (Join-Path $script:Repo '.buildkite/custom.yml') -Value 'keep this file' -Encoding utf8NoBOM

        $second = Get-ServicePipelineChange -RepositoryRoot $script:Repo -Source $script:Source `
            -Provider 'teamcity' -Commit $script:NewCommit
        $second.ChangedFiles.Count | Should -Be 1
        $second.ChangedFiles | Should -Contain 'service.json'
        Set-ServicePipelineFiles -Change $second

        $updated = Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json -AsHashtable
        $updated.templates_commit | Should -BeExactly $script:NewCommit
        $updated.custom_setting | Should -BeExactly 'keep this value'
        (Get-Content -LiteralPath (Join-Path $script:Repo '.buildkite/custom.yml') -Raw).Trim() |
            Should -BeExactly 'keep this file'
    }

    It 'refuses a manifest belonging to another provider' {
        $change = Get-ServicePipelineChange -RepositoryRoot $script:Repo -Source $script:Source `
            -Provider 'axiom' -Commit $script:ReviewedCommit
        Set-ServicePipelineFiles -Change $change

        {
            Get-ServicePipelineChange -RepositoryRoot $script:Repo -Source $script:Source `
                -Provider 'teamcity' -Commit $script:NewCommit
        } | Should -Throw '*provider does not match*'
    }

    It 'refuses an unexpected shared template repository' {
        $null = New-Item -ItemType Directory -Path (Join-Path $script:Repo '.buildkite')
        $manifest = @{
            provider             = 'teamcity'
            templates_repository = 'https://github.com/other/unapproved.git'
            templates_commit     = $script:ReviewedCommit
        }
        Set-Content -LiteralPath (Join-Path $script:Repo '.buildkite/service.json') `
            -Value (ConvertTo-Json -InputObject $manifest) -Encoding utf8NoBOM

        {
            Get-ServicePipelineChange -RepositoryRoot $script:Repo -Source $script:Source `
                -Provider 'teamcity' -Commit $script:NewCommit
        } | Should -Throw '*unexpected template repository*'
    }

    It 'reports pipeline drift at the same template pin' {
        $change = Get-ServicePipelineChange -RepositoryRoot $script:Repo -Source $script:Source `
            -Provider 'teamcity' -Commit $script:ReviewedCommit
        Set-ServicePipelineFiles -Change $change
        Add-Content -LiteralPath (Join-Path $script:Repo '.buildkite/deploy.yml') -Value '# local change'

        $drift = Get-ServicePipelineChange -RepositoryRoot $script:Repo -Source $script:Source `
            -Provider 'teamcity' -Commit $script:ReviewedCommit
        $drift.ChangedFiles.Count | Should -Be 1
        $drift.ChangedFiles | Should -Contain 'deploy.yml'
    }

    It 'rejects Git-index symbolic links in the pipeline directory' {
        Mock Invoke-MaintenanceNative { '120000 abcdef 0' + "`t.buildkite/validate.yml" }
        {
            Get-ServicePipelineChange -RepositoryRoot $script:Repo -Source $script:Source `
                -Provider 'teamcity' -Commit $script:ReviewedCommit
        } | Should -Throw '*symbolic link*'
    }
}

Describe 'Provider readiness inventory' {
    BeforeEach {
        $script:TemplateRoot = Join-Path $TestDrive ('templates-' + [guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $script:TemplateRoot
    }

    It 'reports missing policy profiles and provider mock tests' {
        $issues = @(Get-TemplateReadinessIssue -TemplateRoot $script:TemplateRoot `
            -Provider 'teamcity' -Environment @('prd', 'dev'))
        $issues.Count | Should -Be 3
        ($issues -join ';') | Should -Match 'teamcity/prd.json'
        ($issues -join ';') | Should -Match 'teamcity/dev.json'
        ($issues -join ';') | Should -Match 'mock-tests/teamcity'
    }

    It 'does not mistake another provider policy profile for readiness' {
        $directory = Join-Path $script:TemplateRoot 'config/policy-profiles/axiom'
        $null = New-Item -ItemType Directory -Path $directory -Force
        Set-Content -LiteralPath (Join-Path $directory 'prd.json') -Value '{"platform":{"environment":"prd"}}'
        $issues = @(Get-TemplateReadinessIssue -TemplateRoot $script:TemplateRoot `
            -Provider 'teamcity' -Environment @('prd'))
        $issues.Count | Should -Be 2
    }

    It 'recognizes the expected policy and mock fixture paths' {
        $profile = Join-Path $script:TemplateRoot 'config/policy-profiles/teamcity'
        $mock = Join-Path $script:TemplateRoot 'config/mock-tests/teamcity'
        $null = New-Item -ItemType Directory -Path $profile, $mock -Force
        Set-Content -LiteralPath (Join-Path $profile 'prd.json') `
            -Value '{"platform":{"environment":"prd","approved_provider_sources":["registry.example/test/provider"]}}'
        Set-Content -LiteralPath (Join-Path $mock 'sample.tofutest.hcl') -Value '# test fixture'
        $issues = @(Get-TemplateReadinessIssue -TemplateRoot $script:TemplateRoot -Provider 'teamcity' -Environment @('prd'))
        $issues.Count | Should -Be 0
    }
}

Describe 'Repository discovery selection' {
    It 'rejects ambiguous all plus explicit provider selection' {
        {
            Get-ServiceRepositoryTarget -Owner 'GurdipSCode' -Provider @('teamcity') -All
        } | Should -Throw '*either -Provider or -All*'
    }
}

Describe 'Rollout mode safety' {
    It 'rejects mutation flags in audit mode before any native commands' {
        {
            Invoke-ServicePipelineRollout -Mode Audit -TemplateCommit $script:ReviewedCommit -All -Apply
        } | Should -Throw '*Audit mode is read-only*'
    }

    It 'rejects the initial commit exception outside initialization' {
        {
            Invoke-ServicePipelineRollout -Mode Update -TemplateCommit $script:ReviewedCommit -Provider teamcity -AllowInitialCommit -Apply
        } | Should -Throw '*Initial commits are only supported*'
    }
}

Describe 'Approved provider base constraints' {
    It 'rejects an all-provider write with a fixed base map' {
        $sha = 'a' * 40
        { Invoke-ServicePipelineRollout -Mode Update -TemplateCommit $sha -All -Apply -ExpectedBaseCommits @{ axiom = $sha } } |
            Should -Throw '*explicit nonempty provider set*'
    }
    It 'rejects an invalid approved base before remote work' {
        $sha = 'a' * 40
        { Invoke-ServicePipelineRollout -Mode Update -TemplateCommit $sha -Provider axiom -Apply -ExpectedBaseCommits @{ axiom = 'main' } } |
            Should -Throw '*Missing or invalid approved provider base commit*'
    }
}
