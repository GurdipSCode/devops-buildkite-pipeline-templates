#requires -Version 7.4

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false

function Get-MaintenanceTemplateRepository {
    return 'https://github.com/GurdipSCode/devops-buildkite-pipeline-templates.git'
}

function Get-MaintenanceRepositoryPrefix {
    param([ValidateSet('service','module')][string]$RepositoryType = 'service')
    if ($RepositoryType -eq 'module') { return 'devops-terraform-modules-' }
    return 'devops-terraform-services-'
}

function Get-ManagedPipelineFiles {
    param([ValidateSet('service','module')][string]$RepositoryType = 'service')
    if ($RepositoryType -eq 'module') { return @('pipeline.yml', 'module-ci.ps1') }
    return @(
        'pipeline.yml'
        'validate.yml'
        'deploy.yml'
        'drift.yml'
        'compliance.yml'
        'bootstrap.ps1'
    )
}

function Invoke-MaintenanceNative {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][ValidateSet('git', 'gh')][string]$Executable,
        [Parameter(Mandatory)][string[]]$Arguments,
        [Parameter(Mandatory)][string]$Operation
    )

    # Do not log command lines, credential helper output or native stderr.
    $command = @(Get-Command $Executable -CommandType Application -ErrorAction Stop)[0]
    $lines = @(& $command.Source @Arguments 2>$null)
    $nativeExit = $LASTEXITCODE

    if ($nativeExit -ne 0) {
        throw "[maintenance] $Operation failed (exit $nativeExit)."
    }

    foreach ($line in $lines) {
        [string]$line
    }
}

function Read-MaintenanceJson {
    param(
        [Parameter(Mandatory)][string]$Text
    )

    try {
        ConvertFrom-Json -InputObject $Text -AsHashtable -Depth 30 -ErrorAction Stop
    }
    catch {
        throw '[maintenance] Invalid maintenance JSON document.'
    }
}

function Read-TextFileStrict {
    param(
        [Parameter(Mandatory)][string]$Path
    )

    Assert-SafeLocalPath -Path $Path -ExpectFile
    return [IO.File]::ReadAllText($Path, [Text.UTF8Encoding]::new($false, $true))
}

function Assert-SafeLocalPath {
    param(
        [Parameter(Mandatory)][string]$Path,
        [switch]$ExpectFile,
        [switch]$AllowMissing
    )

    $item = Get-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue

    if ($null -eq $item) {
        if ($AllowMissing) {
            return
        }

        throw '[maintenance] A required local path is missing.'
    }

    if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
        throw '[maintenance] Refusing to access a symbolic link or reparse point.'
    }

    if ($ExpectFile -and $item.PSIsContainer) {
        throw '[maintenance] A managed file path refers to a directory.'
    }

    if (-not $ExpectFile -and -not $item.PSIsContainer) {
        throw '[maintenance] A managed directory path refers to a file.'
    }
}

function New-MaintenanceWorkDirectory {
    $path = Join-Path ([IO.Path]::GetTempPath()) ('platform-pipeline-' + [guid]::NewGuid().ToString('N'))
    $null = New-Item -ItemType Directory -Path $path
    return $path
}

function Get-ServiceRepositoryTarget {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Owner,
        [string[]]$Provider = @(),
        [switch]$All,
        [ValidateSet('service','module')][string]$RepositoryType = 'service'
    )

    if ($All.IsPresent -eq ($Provider.Count -gt 0)) {
        throw '[maintenance] Specify either -Provider or -All, not both.'
    }

    if ($Owner -cnotmatch '^[A-Za-z0-9][A-Za-z0-9-]{0,38}$') {
        throw '[maintenance] Invalid GitHub owner.'
    }

    $fields = 'name,nameWithOwner,defaultBranchRef,isArchived,isFork'
    $prefix = Get-MaintenanceRepositoryPrefix -RepositoryType $RepositoryType
    $rows = @()

    if ($All) {
        $output = @(Invoke-MaintenanceNative -Executable gh `
            -Arguments @('repo', 'list', $Owner, '--limit', '1000', '--json', $fields) `
            -Operation 'Discover provider repositories')

        $rows = @(Read-MaintenanceJson -Text ($output -join "`n"))
        if ($rows.Count -ge 1000) {
            throw '[maintenance] Repository discovery reached its limit; select explicit providers instead.'
        }
    }
    else {
        foreach ($name in @($Provider | Sort-Object -Unique)) {
            if ($name -cnotmatch '^[a-z][a-z0-9-]{0,62}$') {
                throw '[maintenance] Invalid provider name.'
            }

            $repo = "$Owner/$prefix$name"
            $output = @(Invoke-MaintenanceNative -Executable gh `
                -Arguments @('repo', 'view', $repo, '--json', $fields) `
                -Operation "Resolve $repo")

            $rows += Read-MaintenanceJson -Text ($output -join "`n")
        }
    }

    foreach ($row in $rows) {
        if ($row -isnot [System.Collections.IDictionary]) {
            throw '[maintenance] Unexpected GitHub repository response.'
        }

        $name = [string]$row['name']

        if ($name -cnotmatch ('^' + [regex]::Escape($prefix) + '([a-z][a-z0-9-]{0,62})$')) {
            if ($All) { continue }
            throw '[maintenance] Repository name does not match the provider naming convention.'
        }

        $providerName = $name.Substring($prefix.Length)
        $fullName = "$Owner/$name"

        if ([string]$row['nameWithOwner'] -ne $fullName) {
            throw '[maintenance] Repository ownership mismatch.'
        }

        if (-not $All -and $providerName -cnotin $Provider) {
            throw '[maintenance] Resolved provider does not match the request.'
        }

        if ($row['isArchived'] -isnot [bool] -or $row['isFork'] -isnot [bool]) {
            throw '[maintenance] Cannot determine repository archive/fork status.'
        }

        $defaultBranch = ''
        if ($null -ne $row['defaultBranchRef']) {
            $defaultBranch = [string]$row['defaultBranchRef']['name']
        }

        [pscustomobject]@{
            Provider      = $providerName
            Repository    = $fullName
            Url           = "https://github.com/$fullName.git"
            DefaultBranch = $defaultBranch
            Archived      = $row['isArchived']
            Fork          = $row['isFork']
        }
    }
}

function Get-ReviewedTemplateCheckout {
    param(
        [Parameter(Mandatory)][string]$Commit,
        [Parameter(Mandatory)][string]$WorkRoot,
        [ValidateSet('service','module')][string]$RepositoryType = 'service'
    )

    if ($Commit -cnotmatch '^(?:[0-9a-f]{40}|[0-9a-f]{64})$') {
        throw '[maintenance] Supply a reviewed full lowercase Git commit SHA.'
    }

    $path = Join-Path $WorkRoot 'templates'
    $url = Get-MaintenanceTemplateRepository

    $null = Invoke-MaintenanceNative -Executable git `
        -Arguments @('clone', '--quiet', '--no-checkout', '--single-branch', '--branch', 'main', '--', $url, $path) `
        -Operation 'Clone shared template repository'

    # Only allow commits reachable from the reviewed main branch.
    $null = Invoke-MaintenanceNative -Executable git `
        -Arguments @('-C', $path, 'merge-base', '--is-ancestor', $Commit, 'refs/remotes/origin/main') `
        -Operation 'Verify template commit is on main history'

    $null = Invoke-MaintenanceNative -Executable git `
        -Arguments @('-C', $path, 'checkout', '--quiet', '--detach', $Commit) `
        -Operation 'Check out pinned template commit'

    $resolved = @(Invoke-MaintenanceNative -Executable git `
        -Arguments @('-C', $path, 'rev-parse', 'HEAD') `
        -Operation 'Verify template checkout')

    if ($resolved.Count -ne 1 -or $resolved[0].Trim() -cne $Commit) {
        throw '[maintenance] Template checkout does not match the reviewed commit.'
    }

    $RepositoryType = $RepositoryType.ToLowerInvariant()
    foreach ($directory in @('templates', "templates/$RepositoryType", "templates/$RepositoryType/.buildkite")) {
        Assert-SafeLocalPath -Path (Join-Path $path $directory)
    }

    $source = Join-Path $path "templates/$RepositoryType/.buildkite"
    foreach ($name in (Get-ManagedPipelineFiles -RepositoryType $RepositoryType)) {
        Assert-SafeLocalPath -Path (Join-Path $source $name) -ExpectFile
    }

    if ($RepositoryType -eq 'service') {
        Assert-SafeLocalPath -Path (Join-Path $path 'scripts/run.ps1') -ExpectFile
    }

    [pscustomobject]@{
        Root    = $path
        Source  = $source
        Commit  = $Commit
    }
}

function Get-ModuleConfigurationDirectory {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$RepositoryRoot,
        [ValidateSet('Module', 'Example')][string]$Kind = 'Module'
    )

    # Keep this function identical in maintenance-common.ps1 and module-ci.ps1.
    # Modules are the repository root and directories under modules/.
    # Examples are validated separately; they never satisfy module readiness.
    $root = Get-Item -LiteralPath $RepositoryRoot -Force -ErrorAction Stop
    if (-not $root.PSIsContainer -or
        ($root.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
        throw 'Module repository root must be a real directory.'
    }

    $anchor = if ($Kind -eq 'Module') { 'modules' } else { 'examples' }
    $pending = [System.Collections.Generic.Queue[object]]::new()
    $found = [System.Collections.Generic.List[string]]::new()
    $pending.Enqueue(@{
        Directory = $root
        Recursive = $false
        Inspect = ($Kind -eq 'Module')
    })

    while ($pending.Count -gt 0) {
        $entry = $pending.Dequeue()
        $directory = $entry.Directory
        # Enumerate directly rather than using -Recurse, so junctions/symlinks
        # cannot pull unrelated workspaces into module discovery.
        $children = @(Get-ChildItem -LiteralPath $directory.FullName -Force -ErrorAction Stop)
        $hasConfiguration = $false

        foreach ($item in $children) {
            if ($item.PSIsContainer) {
                if (-not $entry.Recursive -and $item.Name -ine $anchor) { continue }
                if ($item.Name.StartsWith('.') -or $item.Name -ieq 'node_modules') { continue }
                if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
                    throw "Refusing symbolic link or reparse point in module discovery: $($item.Name)"
                }
                $pending.Enqueue(@{
                    Directory = $item
                    Recursive = $true
                    Inspect = $true
                })
            }
            elseif (-not $entry.Recursive -and $item.Name -ieq $anchor -and
                ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
                throw "Refusing symbolic link or reparse point at $anchor."
            }
            elseif ($entry.Inspect -and $item.Extension -in @('.tf', '.tofu')) {
                if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
                    throw "Refusing symbolic link or reparse point for module source: $($item.Name)"
                }
                $hasConfiguration = $true
            }
        }

        if ($hasConfiguration) {
            $found.Add($directory.FullName)
        }
    }

    $found | Sort-Object
}

function Get-TemplateReadinessIssue {
    param(
        [Parameter(Mandatory)][string]$TemplateRoot,
        [Parameter(Mandatory)][string]$Provider,
        [Parameter(Mandatory)][string[]]$Environment
    )

    foreach ($target in $Environment) {
        $profile = Join-Path $TemplateRoot "config/policy-profiles/$Provider/$target.json"

        if (-not (Test-Path -LiteralPath $profile -PathType Leaf)) {
            "Missing reviewed policy profile: config/policy-profiles/$Provider/$target.json"
            continue
        }

        try {
            $profileData = Read-MaintenanceJson -Text (Read-TextFileStrict -Path $profile)
            if (
                $profileData -isnot [System.Collections.IDictionary] -or
                $profileData['platform'] -isnot [System.Collections.IDictionary] -or
                $profileData['platform']['environment'] -cne $target -or
                @($profileData['platform']['approved_provider_sources']).Count -lt 1 -or
                [string]::IsNullOrWhiteSpace([string](@($profileData['platform']['approved_provider_sources'])[0]))
            ) {
                "Invalid policy profile: config/policy-profiles/$Provider/$target.json"
            }
        }
        catch {
            "Invalid policy profile: config/policy-profiles/$Provider/$target.json"
        }
    }

    $mockDirectory = Join-Path $TemplateRoot "config/mock-tests/$Provider"
    if (-not (Test-Path -LiteralPath $mockDirectory -PathType Container)) {
        "Missing reviewed mock tests: config/mock-tests/$Provider"
    }
    elseif (@(Get-ChildItem -LiteralPath $mockDirectory -Filter '*.tofutest.hcl' -File).Count -eq 0) {
        "Empty reviewed mock test suite: config/mock-tests/$Provider"
    }
}

function Get-ProviderCheckout {
    param(
        [Parameter(Mandatory)]$Target,
        [Parameter(Mandatory)][string]$WorkRoot
    )

    $refs = @(Invoke-MaintenanceNative -Executable git `
        -Arguments @('ls-remote', '--refs', $Target.Url) `
        -Operation "Inspect refs for $($Target.Repository)")

    $empty = $refs.Count -eq 0

    if (-not $empty) {
        if ($Target.DefaultBranch -cne 'main') {
            throw '[maintenance] Existing repository default branch is not main. Review manually.'
        }

        if (@($refs | Where-Object { $_ -match '\srefs/heads/main$' }).Count -eq 0) {
            throw '[maintenance] Existing repository has no main branch. Review manually.'
        }
    }
    elseif ($Target.DefaultBranch -and $Target.DefaultBranch -cne 'main') {
        throw '[maintenance] Empty repository default branch is not main. Review manually.'
    }

    $path = Join-Path $WorkRoot ('service-' + [guid]::NewGuid().ToString('N'))

    if ($empty) {
        $arguments = @('clone', '--quiet', '--', $Target.Url, $path)
    }
    else {
        $arguments = @('clone', '--quiet', '--single-branch', '--branch', 'main', '--', $Target.Url, $path)
    }

    $null = Invoke-MaintenanceNative -Executable git -Arguments $arguments `
        -Operation "Clone $($Target.Repository)"

    [pscustomobject]@{
        Path  = $path
        Empty = $empty
    }
}

function Get-ServicePipelineChange {
    param(
        [Parameter(Mandatory)][string]$RepositoryRoot,
        [Parameter(Mandatory)][string]$Source,
        [Parameter(Mandatory)][string]$Provider,
        [Parameter(Mandatory)][string]$Commit,
        [ValidateSet('service','module')][string]$RepositoryType = 'service'
    )

    $buildkite = Join-Path $RepositoryRoot '.buildkite'
    Assert-SafeLocalPath -Path $buildkite -AllowMissing

    $RepositoryType = $RepositoryType.ToLowerInvariant()
    $manifestName = "$RepositoryType.json"
    $identityKey = if ($RepositoryType -eq 'module') { 'module' } else { 'provider' }
    $otherManifest = if ($RepositoryType -eq 'module') { 'service.json' } else { 'module.json' }
    if (Test-Path -LiteralPath (Join-Path $buildkite $otherManifest)) {
        throw '[maintenance] Repository contains the other repository family manifest. Review manually.'
    }
    $managed = @(Get-ManagedPipelineFiles -RepositoryType $RepositoryType) + @($manifestName)

    # Git for Windows may check out symbolic links as ordinary text files.
    # Check the index as well as filesystem attributes.
    $index = @(Invoke-MaintenanceNative -Executable git `
        -Arguments @('-C', $RepositoryRoot, 'ls-files', '--stage', '--', '.buildkite') `
        -Operation 'Inspect existing pipeline paths')

    foreach ($line in $index) {
        if ($line -match '^120000\s') {
            throw '[maintenance] Repository contains a symbolic link within the managed pipeline directory.'
        }
    }

    $changes = [System.Collections.Generic.List[string]]::new()
    $contents = [ordered]@{}
    $templateUrl = Get-MaintenanceTemplateRepository

    foreach ($name in (Get-ManagedPipelineFiles -RepositoryType $RepositoryType)) {
        $from = Join-Path $Source $name
        $to = Join-Path $buildkite $name
        Assert-SafeLocalPath -Path $to -ExpectFile -AllowMissing

        $content = Read-TextFileStrict -Path $from
        $contents[$name] = $content

        if (-not (Test-Path -LiteralPath $to -PathType Leaf)) {
            $changes.Add($name)
            continue
        }

        $existing = Read-TextFileStrict -Path $to
        if ($existing.Replace("`r`n", "`n") -cne $content.Replace("`r`n", "`n")) {
            $changes.Add($name)
        }
    }

    $manifestPath = Join-Path $buildkite $manifestName
    Assert-SafeLocalPath -Path $manifestPath -ExpectFile -AllowMissing

    $hasManifest = Test-Path -LiteralPath $manifestPath -PathType Leaf
    $currentPin = ''
    $manifestChanged = -not $hasManifest

    if ($hasManifest) {
        $manifest = Read-MaintenanceJson -Text (Read-TextFileStrict -Path $manifestPath)
        if ($manifest -isnot [System.Collections.IDictionary]) {
            throw '[maintenance] Existing pipeline manifest must be a JSON object.'
        }

        if ($manifest.Contains($identityKey) -and [string]$manifest[$identityKey] -cne $Provider) {
            throw "[maintenance] Existing manifest $identityKey does not match the repository."
        }

        if ($manifest.Contains('templates_repository') -and [string]$manifest['templates_repository'] -cne $templateUrl) {
            throw '[maintenance] Existing manifest references an unexpected template repository. Review manually.'
        }

        $currentPin = [string]$manifest['templates_commit']
    }
    else {
        $manifest = [ordered]@{}
    }

    $desiredManifest = @{
        templates_repository = $templateUrl
        templates_commit     = $Commit
    }

    $desiredManifest[$identityKey] = $Provider
    foreach ($entry in $desiredManifest.GetEnumerator()) {
        if (-not $manifest.Contains($entry.Key) -or [string]$manifest[$entry.Key] -cne $entry.Value) {
            $manifestChanged = $true
        }

        $manifest[$entry.Key] = $entry.Value
    }

    if ($manifestChanged) {
        $contents[$manifestName] = (ConvertTo-Json -InputObject $manifest -Depth 30 -WarningAction Stop) + "`n"
        $changes.Add($manifestName)
    }

    [pscustomobject]@{
        HasManifest  = $hasManifest
        CurrentPin   = $currentPin
        Buildkite    = $buildkite
        Contents     = $contents
        ChangedFiles = @($changes.ToArray())
        ManagedFiles = $managed
    }
}

function Set-ServicePipelineFiles {
    param(
        [Parameter(Mandatory)]$Change
    )

    Assert-SafeLocalPath -Path $Change.Buildkite -AllowMissing
    if (-not (Test-Path -LiteralPath $Change.Buildkite -PathType Container)) {
        $null = New-Item -ItemType Directory -Path $Change.Buildkite
    }

    foreach ($name in $Change.ChangedFiles) {
        if ($name -cnotin $Change.ManagedFiles) {
            throw '[maintenance] Unexpected file in managed change set.'
        }

        $path = Join-Path $Change.Buildkite $name
        Assert-SafeLocalPath -Path $path -ExpectFile -AllowMissing
        [IO.File]::WriteAllText($path, [string]$Change.Contents[$name], [Text.UTF8Encoding]::new($false))
    }
}

function New-ServiceRolloutResult {
    param(
        [Parameter(Mandatory)]$Target,
        [Parameter(Mandatory)][string]$Commit,
        [string]$CurrentCommit = '',
        [string]$BaseCommit = '',
        [Parameter(Mandatory)][string]$Status,
        [AllowEmptyCollection()][string[]]$ChangedFiles = @(),
        [AllowEmptyCollection()][string[]]$ReadinessIssues = @(),
        [string]$PullRequest = '',
        [string]$Message = ''
    )

    [pscustomobject]@{
        Provider        = $Target.Provider
        Repository      = $Target.Repository
        CurrentCommit   = $CurrentCommit
        BaseCommit      = $BaseCommit
        TargetCommit    = $Commit
        Status          = $Status
        ChangedFiles    = ($ChangedFiles -join ', ')
        ReadinessIssues = ($ReadinessIssues -join '; ')
        PullRequest     = $PullRequest
        Message         = $Message
    }
}

function Invoke-ServicePipelineRollout {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][ValidateSet('Initialize', 'Update', 'Audit')][string]$Mode,
        [Parameter(Mandatory)][ValidatePattern('^(?:[0-9a-f]{40}|[0-9a-f]{64})$')][string]$TemplateCommit,
        [string]$Owner = 'GurdipSCode',
        [ValidateSet('service','module')][string]$RepositoryType = 'service',
        [string[]]$Provider = @(),
        [switch]$All,
        [ValidateSet('dev', 'prd')][string[]]$Environment = @('dev', 'prd'),
        [switch]$Apply,
        [switch]$AllowIncomplete,
        [switch]$AllowInitialCommit,
        [System.Collections.IDictionary]$ExpectedBaseCommits
    )

    if ($Mode -eq 'Audit' -and ($Apply -or $AllowIncomplete -or $AllowInitialCommit)) {
        throw '[maintenance] Audit mode is read-only.'
    }

    if ($AllowInitialCommit -and $Mode -ne 'Initialize') {
        throw '[maintenance] Initial commits are only supported by initialize-service-repository.ps1.'
    }

    if ($Mode -eq 'Initialize' -and ($All -or $Provider.Count -ne 1)) {
        throw '[maintenance] Initialize requires exactly one provider.'
    }

    if ($null -ne $ExpectedBaseCommits) {
        if ($All -or $AllowInitialCommit -or $Provider.Count -eq 0 -or
            $ExpectedBaseCommits.Count -ne @($Provider | Sort-Object -Unique).Count) {
            throw '[maintenance] Base-commit verification requires an explicit nonempty provider set without initial commits.'
        }
        foreach ($name in $Provider) {
            if (-not $ExpectedBaseCommits.Contains($name) -or
                [string]$ExpectedBaseCommits[$name] -cnotmatch '^(?:[0-9a-f]{40}|[0-9a-f]{64})$') {
                throw '[maintenance] Missing or invalid approved provider base commit.'
            }
        }
    }

    if (@($Environment).Count -lt 1) {
        throw '[maintenance] Specify at least one environment to check.'
    }

    $null = Get-Command git -CommandType Application -ErrorAction Stop
    $null = Get-Command gh -CommandType Application -ErrorAction Stop

    $oldPrompt = $env:GIT_TERMINAL_PROMPT
    $oldGhPrompt = $env:GH_PROMPT_DISABLED
    $oldGhHost = $env:GH_HOST
    $workRoot = $null

    try {
        $env:GIT_TERMINAL_PROMPT = '0'
        $env:GH_PROMPT_DISABLED = '1'
        $env:GH_HOST = 'github.com'

        $null = Invoke-MaintenanceNative -Executable gh `
            -Arguments @('auth', 'status', '--hostname', 'github.com') `
            -Operation 'Check GitHub authentication'

        $targets = @(Get-ServiceRepositoryTarget -Owner $Owner -Provider $Provider -All:$All -RepositoryType $RepositoryType)
        if ($targets.Count -eq 0) {
            throw '[maintenance] No matching provider repositories were found.'
        }

        $workRoot = New-MaintenanceWorkDirectory
        $template = Get-ReviewedTemplateCheckout -Commit $TemplateCommit -WorkRoot $workRoot -RepositoryType $RepositoryType
        $hadFailure = $false

        foreach ($target in $targets) {
            $checkout = $null
            $issues = @()
            $currentCommit = ''
            $baseCommit = ''
            $changedFiles = @()

            try {
                if ($target.Archived -or $target.Fork) {
                    New-ServiceRolloutResult -Target $target -Commit $TemplateCommit -BaseCommit $baseCommit `
                        -Status 'Skipped' -Message 'Archived repository or fork.'
                    continue
                }

                $checkout = Get-ProviderCheckout -Target $target -WorkRoot $workRoot

                if (-not $checkout.Empty) {
                    $head = @(Invoke-MaintenanceNative -Executable git `
                        -Arguments @('-C', $checkout.Path, 'rev-parse', 'HEAD') `
                        -Operation 'Resolve provider base commit')
                    if ($head.Count -ne 1 -or $head[0].Trim() -cnotmatch '^(?:[0-9a-f]{40}|[0-9a-f]{64})$') {
                        throw '[maintenance] Cannot resolve provider base commit.'
                    }
                    $baseCommit = $head[0].Trim()
                }

                if ($null -ne $ExpectedBaseCommits -and
                    ($checkout.Empty -or $baseCommit -cne [string]$ExpectedBaseCommits[$target.Provider])) {
                    throw '[maintenance] Provider main changed since preview. Start a new maintenance build.'
                }
                if ($RepositoryType -eq 'service') {
                    $issues = @(Get-TemplateReadinessIssue -TemplateRoot $template.Root `
                        -Provider $target.Provider -Environment $Environment)
                    if (@(Get-ChildItem -LiteralPath $checkout.Path -File -Filter '*.tf').Count -eq 0) {
                        $issues += 'No root Terraform/OpenTofu .tf files; deployment is not ready.'
                    }
                }
                elseif (@(Get-ModuleConfigurationDirectory -RepositoryRoot $checkout.Path -Kind Module).Count -eq 0) {
                    $issues += 'No Terraform/OpenTofu module source files at repository root or under modules/.'
                }

                $change = Get-ServicePipelineChange -RepositoryRoot $checkout.Path `
                    -Source $template.Source -Provider $target.Provider -Commit $TemplateCommit -RepositoryType $RepositoryType

                $currentCommit = $change.CurrentPin
                $changedFiles = @($change.ChangedFiles)
                $status = if ($changedFiles.Count -eq 0) {
                    'Current'
                }
                elseif (-not $change.HasManifest) {
                    'NotInitialized'
                }
                elseif ($currentCommit -cne $TemplateCommit) {
                    'DifferentCommit'
                }
                else {
                    'PipelineDrift'
                }

                if ($Mode -eq 'Audit') {
                    New-ServiceRolloutResult -Target $target -Commit $TemplateCommit -BaseCommit $baseCommit `
                        -CurrentCommit $currentCommit -Status $status `
                        -ChangedFiles $changedFiles -ReadinessIssues $issues
                    continue
                }

                if ($changedFiles.Count -eq 0) {
                    New-ServiceRolloutResult -Target $target -Commit $TemplateCommit -BaseCommit $baseCommit `
                        -CurrentCommit $currentCommit -Status 'Current' -ReadinessIssues $issues
                    continue
                }

                if ($Mode -eq 'Initialize' -and $change.HasManifest) {
                    New-ServiceRolloutResult -Target $target -Commit $TemplateCommit -BaseCommit $baseCommit `
                        -CurrentCommit $currentCommit -Status 'UseUpdate' `
                        -ChangedFiles $changedFiles -ReadinessIssues $issues `
                        -Message 'Existing service manifest found; use update-service-pipelines.ps1.'
                    continue
                }

                if ($checkout.Empty -and ($Mode -ne 'Initialize' -or -not $AllowInitialCommit)) {
                    New-ServiceRolloutResult -Target $target -Commit $TemplateCommit -BaseCommit $baseCommit `
                        -Status 'EmptyRepository' -ChangedFiles $changedFiles -ReadinessIssues $issues `
                        -Message 'No base branch for a PR. Use initialize with -AllowInitialCommit or seed main manually.'
                    continue
                }

                if ($issues.Count -gt 0 -and -not $AllowIncomplete) {
                    New-ServiceRolloutResult -Target $target -Commit $TemplateCommit -BaseCommit $baseCommit `
                        -CurrentCommit $currentCommit -Status 'Blocked' `
                        -ChangedFiles $changedFiles -ReadinessIssues $issues `
                        -Message 'Resolve prerequisites or explicitly allow an incomplete scaffold/draft.'
                    continue
                }

                if (-not $Apply) {
                    $planned = if ($checkout.Empty) {
                        'WouldSeedMain'
                    }
                    elseif ($issues.Count -gt 0) {
                        'WouldCreateDraftPR'
                    }
                    else {
                        'WouldCreatePR'
                    }

                    New-ServiceRolloutResult -Target $target -Commit $TemplateCommit -BaseCommit $baseCommit `
                        -CurrentCommit $currentCommit -Status $planned `
                        -ChangedFiles $changedFiles -ReadinessIssues $issues
                    continue
                }

                $branch = "platform/pipeline-$TemplateCommit"

                if ($checkout.Empty) {
                    # The first commit is the only allowed direct push to main.
                    # This requires a second explicit flag. Never overwrite main.
                    $refs = @(Invoke-MaintenanceNative -Executable git `
                        -Arguments @('ls-remote', '--refs', $target.Url) `
                        -Operation 'Recheck empty repository')

                    if ($refs.Count -ne 0) {
                        throw '[maintenance] Repository is no longer empty; refusing to seed main.'
                    }

                    $null = Invoke-MaintenanceNative -Executable git `
                        -Arguments @('-C', $checkout.Path, 'symbolic-ref', 'HEAD', 'refs/heads/main') `
                        -Operation 'Set initial branch'

                    $branch = 'main'
                }
                else {
                    $remoteBranch = @(Invoke-MaintenanceNative -Executable git `
                        -Arguments @('ls-remote', '--heads', $target.Url, "refs/heads/$branch") `
                        -Operation 'Check for existing rollout branch')

                    if ($remoteBranch.Count -gt 0) {
                        $prOutput = @(Invoke-MaintenanceNative -Executable gh `
                            -Arguments @('pr', 'list', '--repo', $target.Repository, '--state', 'open', '--head', $branch, '--json', 'url') `
                            -Operation 'Locate existing rollout pull request')

                        $openPr = @(Read-MaintenanceJson -Text ($prOutput -join "`n"))
                        $existingPrUrl = if ($openPr.Count -eq 1) { [string]$openPr[0]['url'] } else { '' }

                        New-ServiceRolloutResult -Target $target -Commit $TemplateCommit -BaseCommit $baseCommit `
                            -CurrentCommit $currentCommit -Status 'ExistingRolloutBranch' `
                            -ChangedFiles $changedFiles -ReadinessIssues $issues `
                            -PullRequest $existingPrUrl -Message 'No branch was overwritten or force-pushed.'
                        continue
                    }

                    $null = Invoke-MaintenanceNative -Executable git `
                        -Arguments @('-C', $checkout.Path, 'switch', '-c', $branch) `
                        -Operation 'Create rollout branch'
                }

                Set-ServicePipelineFiles -Change $change

                $stagePaths = @($changedFiles | ForEach-Object { ".buildkite/$_" })
                $null = Invoke-MaintenanceNative -Executable git `
                    -Arguments (@('-C', $checkout.Path, 'add', '--') + $stagePaths) `
                    -Operation 'Stage managed pipeline files'

                $staged = @(Invoke-MaintenanceNative -Executable git `
                    -Arguments @('-C', $checkout.Path, 'diff', '--cached', '--name-only') `
                    -Operation 'Inspect staged change set')

                if ($staged.Count -eq 0) {
                    New-ServiceRolloutResult -Target $target -Commit $TemplateCommit -BaseCommit $baseCommit `
                        -CurrentCommit $currentCommit -Status 'Current' -ReadinessIssues $issues
                    continue
                }

                foreach ($file in $staged) {
                    if ($file -cnotin $stagePaths) {
                        throw '[maintenance] Unexpected file staged. Refusing to commit.'
                    }
                }

                $null = Invoke-MaintenanceNative -Executable git `
                    -Arguments @('-C', $checkout.Path, 'commit', '-m', "chore(ci): adopt platform templates $($TemplateCommit.Substring(0, 12))") `
                    -Operation 'Commit reviewed pipeline changes'

                # Confirm commit hooks did not stage additional files.
                $committed = @(Invoke-MaintenanceNative -Executable git `
                    -Arguments @('-C', $checkout.Path, 'diff-tree', '--root', '--no-commit-id', '--name-only', '-r', 'HEAD') `
                    -Operation 'Verify commit contains only managed files')

                if ($committed.Count -eq 0) {
                    throw '[maintenance] No committed pipeline changes were found.'
                }

                foreach ($file in $committed) {
                    if ($file -cnotin $stagePaths) {
                        throw '[maintenance] Unexpected file committed. Refusing to push.'
                    }
                }

                if ($checkout.Empty) {
                    $refs = @(Invoke-MaintenanceNative -Executable git `
                        -Arguments @('ls-remote', '--refs', $target.Url) `
                        -Operation 'Final empty-repository check')

                    if ($refs.Count -ne 0) {
                        throw '[maintenance] Repository is no longer empty; refusing to seed main.'
                    }
                }

                if ($null -ne $ExpectedBaseCommits) {
                    $remoteMain = @(Invoke-MaintenanceNative -Executable git `
                        -Arguments @('ls-remote', '--heads', $target.Url, 'refs/heads/main') `
                        -Operation 'Recheck approved provider main before push')
                    $expectedLine = "$($ExpectedBaseCommits[$target.Provider])`trefs/heads/main"
                    if ($remoteMain.Count -ne 1 -or $remoteMain[0].Trim() -cne $expectedLine) {
                        throw '[maintenance] Provider main changed during rollout; no branch pushed.'
                    }
                }

                # No force push, no merge, and no pipeline recreation.
                $null = Invoke-MaintenanceNative -Executable git `
                    -Arguments @('-C', $checkout.Path, 'push', 'origin', "HEAD:refs/heads/$branch") `
                    -Operation 'Push pipeline changes'

                if ($checkout.Empty) {
                    New-ServiceRolloutResult -Target $target -Commit $TemplateCommit -BaseCommit $baseCommit `
                        -Status 'SeededMain' -ChangedFiles $changedFiles -ReadinessIssues $issues `
                        -Message 'Pipeline scaffold only. Configure branch protection and complete prerequisites before onboarding.'
                    continue
                }

                $body = @(
                    'Updates only managed Buildkite pipeline files and the shared template commit pin.'
                    ''
                    "Reviewed template commit: $TemplateCommit"
                    "Target $($RepositoryType): $($target.Provider)"
                    ''
                    $(if ($RepositoryType -eq 'module') {
                        'Review module compatibility and credential-free validation/security gates before merge.'
                    } else {
                        'Review provider-specific policy profiles, mock tests, agent tools, Vault access, encrypted plan key and secret policies before merge.'
                    })
                    'No Terraform files, Vault secrets or Buildkite pipeline settings are changed by this PR.'
                )

                if ($issues.Count -gt 0) {
                    $body += @('', 'Unresolved prerequisites:') + @($issues | ForEach-Object { "- $_" })
                }

                $prArgs = @(
                    'pr', 'create', '--repo', $target.Repository, '--base', 'main',
                    '--head', $branch,
                    '--title', "chore(ci): adopt platform templates $($TemplateCommit.Substring(0, 12))",
                    '--body', ($body -join "`n")
                )

                if ($issues.Count -gt 0) {
                    $prArgs += '--draft'
                }

                $prOutput = @(Invoke-MaintenanceNative -Executable gh -Arguments $prArgs `
                    -Operation "Open rollout PR (branch already pushed: $branch)")

                $url = @($prOutput | Where-Object { $_ -match '^https://github\.com/[^/]+/[^/]+/pull/[0-9]+$' })
                $prUrl = if ($url.Count -eq 1) { $url[0] } else { '' }

                $status = if ($issues.Count -gt 0) { 'DraftPRCreated' } else { 'PRCreated' }
                New-ServiceRolloutResult -Target $target -Commit $TemplateCommit -BaseCommit $baseCommit `
                    -CurrentCommit $currentCommit -Status $status -ChangedFiles $changedFiles `
                    -ReadinessIssues $issues -PullRequest $prUrl
            }
            catch {
                $hadFailure = $true

                # Native failures above are sanitized. Avoid echoing arbitrary
                # exception contents from a repository, JSON parser or Git hook.
                $message = if ($_.Exception.Message.StartsWith('[maintenance] ', [StringComparison]::Ordinal)) {
                    $_.Exception.Message.Substring('[maintenance] '.Length)
                }
                else {
                    'Maintenance operation failed. Check repository configuration and local tool access.'
                }

                New-ServiceRolloutResult -Target $target -Commit $TemplateCommit -BaseCommit $baseCommit `
                    -CurrentCommit $currentCommit -Status 'Failed' `
                    -ChangedFiles $changedFiles -ReadinessIssues $issues -Message $message
            }
            finally {
                if ($null -ne $checkout -and (Test-Path -LiteralPath $checkout.Path)) {
                    Remove-Item -LiteralPath $checkout.Path -Recurse -Force -ErrorAction SilentlyContinue
                }
            }
        }

        if ($hadFailure) {
            throw '[maintenance] One or more repository operations failed. Review the emitted results.'
        }
    }
    finally {
        if ($workRoot -and (Test-Path -LiteralPath $workRoot -PathType Container)) {
            Remove-Item -LiteralPath $workRoot -Recurse -Force -ErrorAction SilentlyContinue
        }

        [Environment]::SetEnvironmentVariable('GIT_TERMINAL_PROMPT', $oldPrompt, 'Process')
        [Environment]::SetEnvironmentVariable('GH_PROMPT_DISABLED', $oldGhPrompt, 'Process')
        [Environment]::SetEnvironmentVariable('GH_HOST', $oldGhHost, 'Process')
    }
}
