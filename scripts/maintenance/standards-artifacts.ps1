#requires -Version 7.4

function Get-StandardsArtifactName {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][ValidateSet('Preview','Apply')][string]$Phase,
        [Parameter(Mandatory)][string]$JobId
    )
    if ($JobId -cnotmatch '^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$') {
        throw 'Invalid artifact job identity.'
    }
    "standards-$($Phase.ToLowerInvariant())-$JobId.json"
}

function Invoke-StandardsArtifactCommand {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Agent,
        [Parameter(Mandatory)][ValidateSet('upload','search','download')][string]$Operation,
        [Parameter(Mandatory)][string[]]$Arguments,
        [Parameter(Mandatory)][string]$WorkDirectory
    )

    $stderrPath = Join-Path $WorkDirectory ("artifact-" + [guid]::NewGuid().ToString('N') + '.stderr')
    $PSNativeCommandUseErrorActionPreference = $false
    try {
        $lines = @(& $Agent artifact $Operation @Arguments 2>$stderrPath)
        $code = $LASTEXITCODE
        if ($code -ne 0) {
            # Never print raw native stderr: it may contain signed artifact URLs.
            $detail = if (Test-Path -LiteralPath $stderrPath -PathType Leaf) {
                [string](Get-Content -LiteralPath $stderrPath -Raw)
            } else { '' }
            $reason = switch -Regex ($detail) {
                '(?i)(unknown flag|flag provided but not defined|invalid flag|no help topic|unknown option)' {
                    'Agent CLI option unsupported. Check buildkite-agent --version and update the agent.'; break
                }
                '(?i)(\b403\b|\b401\b|access.?denied|unauthori[sz]ed|forbidden|permission denied)' {
                    'Artifact access denied. Check the agent artifact permissions and storage configuration.'; break
                }
                '(?i)(no artifacts|no matching|no results|no files matched|could not find|\b404\b|not found)' {
                    'Artifact not found or unavailable. Check the exact preview job Artifacts tab and retention.'; break
                }
                '(?i)(timeout|timed out|connection|dns|network|certificate|tls|proxy)' {
                    'Agent or artifact storage connectivity failed. Check proxy, DNS and TLS connectivity.'; break
                }
                '(?i)(no space left|disk full|path too long|cannot create|cannot write|access is denied)' {
                    'Local artifact filesystem operation failed. Check agent disk space and permissions.'; break
                }
                default { 'Native error not classified. Check the preview artifact and agent/storage health.' }
            }
            throw "Buildkite artifact $Operation failed (exit $code). $reason"
        }
        foreach ($line in $lines) { [string]$line }
    }
    finally {
        if (Test-Path -LiteralPath $stderrPath) {
            Remove-Item -LiteralPath $stderrPath -Force -ErrorAction SilentlyContinue
        }
    }
}

function Assert-StandardsArtifactAvailable {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Agent,
        [Parameter(Mandatory)][string]$BuildId,
        [Parameter(Mandatory)][string]$JobId,
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][string]$WorkDirectory,
        [ValidateRange(1,5)][int]$Attempts = 1
    )
    if ($BuildId -cnotmatch '^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$') {
        throw 'Invalid artifact build identity.'
    }
    if ($Name -cnotin @(
            (Get-StandardsArtifactName -Phase Preview -JobId $JobId),
            (Get-StandardsArtifactName -Phase Apply -JobId $JobId))) {
        throw 'Unexpected artifact name.'
    }

    $expected = "$JobId $Name"
    for ($attempt = 1; $attempt -le $Attempts; $attempt++) {
        try {
            # Search the exact build and uploading job, including retries.
            $matchesFound = @(Invoke-StandardsArtifactCommand -Agent $Agent -Operation search `
                -WorkDirectory $WorkDirectory -Arguments @(
                    '--build', $BuildId, '--step', $JobId, '--include-retried-jobs',
                    '--format', '%j %p\n', $Name
                ) | ForEach-Object { $_.Trim() } | Where-Object { $_ })
        }
        catch {
            if ($attempt -eq $Attempts) { throw }
            Start-Sleep -Seconds 2
            continue
        }

        if ($matchesFound.Count -ne 1 -or $matchesFound[0] -cne $expected) {
            # Never accept an ambiguous match or a result from another job.
            if ($matchesFound.Count -gt 0 -or $attempt -eq $Attempts) {
                throw "Expected precisely one artifact from preview/report job $JobId named $Name; found $($matchesFound.Count) matching rows. Start a new build."
            }
            Start-Sleep -Seconds 2
            continue
        }
        Write-Host "[OK] Verified Buildkite artifact: $Name (job $JobId)"
        return
    }
}

function Publish-StandardsReport {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Agent,
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$BuildId,
        [Parameter(Mandatory)][string]$JobId,
        [Parameter(Mandatory)][string]$WorkDirectory
    )
    $file = Get-Item -LiteralPath $Path -ErrorAction Stop
    if ($file.PSIsContainer -or $file.Length -eq 0) { throw 'Standards report is not a non-empty file.' }
    $name = $file.Name
    if ($name -cnotin @(
            (Get-StandardsArtifactName -Phase Preview -JobId $JobId),
            (Get-StandardsArtifactName -Phase Apply -JobId $JobId))) {
        throw 'Unexpected standards report filename.'
    }

    # Upload only the basename from the report directory. No Windows path
    # separators, working-directory prefixes or absolute paths enter Buildkite.
    Push-Location -LiteralPath $file.DirectoryName
    try {
        $null = Invoke-StandardsArtifactCommand -Agent $Agent -Operation upload `
            -Arguments @($name) -WorkDirectory $WorkDirectory
    }
    finally { Pop-Location }
    Assert-StandardsArtifactAvailable -Agent $Agent -BuildId $BuildId -JobId $JobId `
        -Name $name -WorkDirectory $WorkDirectory -Attempts 4
}

function Receive-StandardsPreview {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Agent,
        [Parameter(Mandatory)][string]$BuildId,
        [Parameter(Mandatory)][string]$PreviewJobId,
        [Parameter(Mandatory)][string]$Destination,
        [Parameter(Mandatory)][string]$WorkDirectory
    )
    $name = Get-StandardsArtifactName -Phase Preview -JobId $PreviewJobId
    Assert-StandardsArtifactAvailable -Agent $Agent -BuildId $BuildId -JobId $PreviewJobId `
        -Name $name -WorkDirectory $WorkDirectory -Attempts 4

    if (Test-Path -LiteralPath $Destination) { throw 'Artifact destination must be new and empty.' }
    $null = New-Item -ItemType Directory -Path $Destination -ErrorAction Stop
    Push-Location -LiteralPath $Destination
    try {
        $null = Invoke-StandardsArtifactCommand -Agent $Agent -Operation download `
            -WorkDirectory $WorkDirectory -Arguments @(
                '--build', $BuildId, '--step', $PreviewJobId, '--include-retried-jobs',
                $name, '.'
            )
    }
    finally { Pop-Location }
    $path = Join-Path $Destination $name
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
        throw "Buildkite reported a successful download, but $name is missing."
    }
    Write-Host "[OK] Downloaded exact preview artifact: $name"
    return $path
}
