#requires -Version 7.4
BeforeAll {
    $commonPath = Join-Path $PSScriptRoot '../../scripts/maintenance/maintenance-common.ps1'
    $moduleCiPath = Join-Path $PSScriptRoot '../../templates/module/.buildkite/module-ci.ps1'
    . $commonPath

    function New-ConfigurationFile {
        param([string]$Root, [string]$RelativePath)
        $path = Join-Path $Root $RelativePath
        $null = New-Item -ItemType Directory -Path (Split-Path -Parent $path) -Force
        Set-Content -LiteralPath $path -Value '# discovery fixture'
    }
}

Describe 'Module directory discovery' {
    BeforeEach {
        $repo = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $repo
    }

    It 'supports a single module at the repository root' {
        New-ConfigurationFile $repo 'main.tf'
        New-ConfigurationFile $repo 'variables.tf'
        $directories = @(Get-ModuleConfigurationDirectory -RepositoryRoot $repo)
        $directories.Count | Should -Be 1
        $directories[0] | Should -Be (Get-Item -LiteralPath $repo).FullName
    }

    It 'supports the Checkly modules/api-check and examples/basic layout' {
        New-ConfigurationFile $repo 'modules/api-check/main.tf'
        New-ConfigurationFile $repo 'modules/api-check/versions.tf'
        New-ConfigurationFile $repo 'examples/basic/main.tf'
        $modules = @(Get-ModuleConfigurationDirectory -RepositoryRoot $repo -Kind Module)
        $examples = @(Get-ModuleConfigurationDirectory -RepositoryRoot $repo -Kind Example)

        $modules.Count | Should -Be 1
        $modules[0] | Should -Be (Get-Item -LiteralPath (Join-Path $repo 'modules/api-check')).FullName
        $examples.Count | Should -Be 1
        $examples[0] | Should -Be (Get-Item -LiteralPath (Join-Path $repo 'examples/basic')).FullName
    }

    It 'discovers root modules plus multiple nested modules including .tofu files' {
        New-ConfigurationFile $repo 'main.tf'
        New-ConfigurationFile $repo 'modules/api-check/main.tofu'
        New-ConfigurationFile $repo 'modules/group/browser-check/main.tf'
        $modules = @(Get-ModuleConfigurationDirectory -RepositoryRoot $repo)
        $modules.Count | Should -Be 3
        foreach ($path in @('.', 'modules/api-check', 'modules/group/browser-check')) {
            $modules | Should -Contain (Get-Item -LiteralPath (Join-Path $repo $path)).FullName
        }
    }

    It 'does not allow examples alone to qualify for module readiness' {
        New-ConfigurationFile $repo 'examples/basic/main.tf'
        @(Get-ModuleConfigurationDirectory -RepositoryRoot $repo -Kind Module).Count | Should -Be 0
        @(Get-ModuleConfigurationDirectory -RepositoryRoot $repo -Kind Example).Count | Should -Be 1
    }

    It 'does not count cached, hidden, node_modules or unrelated configuration files' {
        New-ConfigurationFile $repo '.terraform/modules/dependency/main.tf'
        New-ConfigurationFile $repo 'modules/.terraform/modules/dependency/main.tf'
        New-ConfigurationFile $repo 'modules/.hidden/main.tf'
        New-ConfigurationFile $repo 'modules/node_modules/dependency/main.tf'
        New-ConfigurationFile $repo 'docs/main.tf'
        @(Get-ModuleConfigurationDirectory -RepositoryRoot $repo).Count | Should -Be 0
    }

    It 'does not count a repository without configuration files' {
        Set-Content -LiteralPath (Join-Path $repo 'README.md') -Value '# Empty'
        @(Get-ModuleConfigurationDirectory -RepositoryRoot $repo).Count | Should -Be 0
    }

    It 'uses identical discovery logic in maintenance and the distributed CI' {
        $commonTokens = $null
        $commonErrors = $null
        $ciTokens = $null
        $ciErrors = $null
        $commonAst = [System.Management.Automation.Language.Parser]::ParseFile(
            $commonPath, [ref]$commonTokens, [ref]$commonErrors
        )
        $ciAst = [System.Management.Automation.Language.Parser]::ParseFile(
            $moduleCiPath, [ref]$ciTokens, [ref]$ciErrors
        )
        @($commonErrors).Count | Should -Be 0
        @($ciErrors).Count | Should -Be 0
        $predicate = {
            param($node)
            $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
                $node.Name -eq 'Get-ModuleConfigurationDirectory'
        }
        $commonHelper = $commonAst.Find($predicate, $true)
        $ciHelper = $ciAst.Find($predicate, $true)
        $commonHelper | Should -Not -BeNullOrEmpty
        $ciHelper | Should -Not -BeNullOrEmpty
        $commonHelper.Extent.Text.Replace("`r`n", "`n") |
            Should -BeExactly ($ciHelper.Extent.Text.Replace("`r`n", "`n"))
    }
}
