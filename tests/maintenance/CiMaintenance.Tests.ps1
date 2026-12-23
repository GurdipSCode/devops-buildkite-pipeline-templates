#requires -Version 7.4
BeforeAll {
    . (Join-Path $PSScriptRoot '../../scripts/maintenance/ci-common.ps1')

    function New-TestPreviewRow {
        param([string]$Provider = 'axiom', [string]$Status = 'WouldCreatePR')
        [pscustomobject]@{
            Provider        = $Provider
            Repository      = "GurdipSCode/devops-terraform-services-$Provider"
            BaseCommit      = ('a' * 40)
            CurrentCommit   = ('b' * 40)
            TargetCommit    = ('c' * 40)
            Status          = $Status
            ChangedFiles    = 'deploy.yml, service.json'
            ReadinessIssues = ''
        }
    }
}

Describe 'Maintenance CI input validation' {
    It 'supports all providers' {
        (Get-CiProviderSelection -Value all).All | Should -BeTrue
    }
    It 'normalizes explicit comma-separated providers' {
        $selection = Get-CiProviderSelection -Value ' kosli,axiom,kosli '
        $selection.All | Should -BeFalse
        ($selection.Names -join ',') | Should -BeExactly 'axiom,kosli'
    }
    It 'rejects metacharacters' {
        { Get-CiProviderSelection -Value 'axiom;whoami' } | Should -Throw
    }
    It 'rejects a repository URL' {
        { Get-CiProviderSelection -Value 'https://github.com/example' } | Should -Throw
    }
    It 'rejects mixing all and a named provider' {
        { Get-CiProviderSelection -Value 'all,axiom' } | Should -Throw
    }
    It 'rejects all for initialization' {
        { Get-CiProviderSelection -Value all -Single } | Should -Throw
    }
    It 'rejects multiple providers for initialization' {
        { Get-CiProviderSelection -Value 'axiom,kosli' -Single } | Should -Throw
    }
    It 'maps both environments' {
        (@(Get-CiEnvironmentSelection -Value both) -join ',') | Should -BeExactly 'dev,prd'
    }
    It 'rejects an unsupported environment' {
        { Get-CiEnvironmentSelection -Value 'test' } | Should -Throw
    }
}

Describe 'Maintenance CI approval scope' {
    It 'excludes blocked and current repositories' {
        $rows = @(
            New-TestPreviewRow -Provider axiom
            New-TestPreviewRow -Provider teamcity -Status Blocked
            New-TestPreviewRow -Provider kosli -Status Current
        )
        $eligible = @(Get-CiEligibleRows -Rows $rows)
        $eligible.Count | Should -Be 1
        $eligible[0].Provider | Should -BeExactly 'axiom'
    }
    It 'requires explicit draft authorization' {
        $rows = @(New-TestPreviewRow -Status WouldCreateDraftPR)
        @(Get-CiEligibleRows -Rows $rows).Count | Should -Be 0
        @(Get-CiEligibleRows -Rows $rows -AllowIncomplete).Count | Should -Be 1
    }
    It 'rejects an eligible repository without a base SHA' {
        $row = New-TestPreviewRow
        $row.BaseCommit = ''
        { Get-CiEligibleRows -Rows @($row) } | Should -Throw
    }
    It 'accepts a stable recheck' {
        $a = New-TestPreviewRow
        $b = New-TestPreviewRow
        { Assert-CiPreviewRows -Approved @($a) -Current @($b) } | Should -Not -Throw
    }
    It 'rejects a changed provider base SHA' {
        $a = New-TestPreviewRow
        $b = New-TestPreviewRow
        $b.BaseCommit = 'd' * 40
        { Assert-CiPreviewRows -Approved @($a) -Current @($b) } | Should -Throw
    }
    It 'rejects a changed provider readiness result' {
        $a = New-TestPreviewRow
        $b = New-TestPreviewRow -Status Blocked
        { Assert-CiPreviewRows -Approved @($a) -Current @($b) } | Should -Throw
    }
    It 'rejects a newly discovered provider after approval' {
        $a = New-TestPreviewRow
        $b = New-TestPreviewRow -Provider kosli
        { Assert-CiPreviewRows -Approved @($a) -Current @($a,$b) } | Should -Throw
    }
    It 'rejects tampering with the preview artifact' {
        $path = Join-Path $TestDrive 'preview.json'
        Set-Content -LiteralPath $path -Value '{"mode":"Update"}'
        $hash = Get-CiChecksum -Path $path
        { Assert-CiChecksum -Path $path -Expected $hash } | Should -Not -Throw
        Add-Content -LiteralPath $path -Value 'tamper'
        { Assert-CiChecksum -Path $path -Expected $hash } | Should -Throw
    }
}
