#requires -Version 7.4

function Get-PlatformArtifactName {
    param(
        [Parameter(Mandatory)][ValidateSet('pipeline-preview','pipeline-apply','standards-preview','standards-apply','fleet-report')][string]$Kind,
        [Parameter(Mandatory)][string]$JobId
    )
    if ($JobId -cnotmatch '^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$') {
        throw 'Invalid artifact job identity.'
    }
    return "platform-$Kind-$JobId.json"
}

function Invoke-PlatformArtifactCommand {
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

function Assert-PlatformArtifactAvailable {
    param(
        [Parameter(Mandatory)][string]$Agent,
        [Parameter(Mandatory)][string]$BuildId,
        [Parameter(Mandatory)][string]$JobId,
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][string]$WorkDirectory
    )
    if ($BuildId -cnotmatch '^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$') {
        throw 'Invalid artifact build identity.'
    }
    for ($attempt = 1; $attempt -le 4; $attempt++) {
        try {
            $found = @(Invoke-PlatformArtifactCommand -Agent $Agent -Operation search `
                -WorkDirectory $WorkDirectory -Arguments @(
                    '--build', $BuildId, '--step', $JobId, '--include-retried-jobs',
                    '--format', '%j %p\n', $Name
                ) | ForEach-Object { $_.Trim() } | Where-Object { $_ })
        }
        catch {
            if ($attempt -eq 4) { throw }
            Start-Sleep -Seconds 2
            continue
        }
        if ($found.Count -eq 1 -and $found[0] -ceq "$JobId $Name") { return }
        if ($found.Count -gt 0 -or $attempt -eq 4) {
            throw "Expected exactly one artifact from job $JobId named $Name."
        }
        Start-Sleep -Seconds 2
    }
}

function Receive-PlatformArtifact {
    param(
        [Parameter(Mandatory)][string]$Agent,
        [Parameter(Mandatory)][string]$BuildId,
        [Parameter(Mandatory)][string]$JobId,
        [Parameter(Mandatory)][string]$Kind,
        [Parameter(Mandatory)][string]$Checksum,
        [Parameter(Mandatory)][string]$WorkDirectory
    )
    if ($Checksum -cnotmatch '^[0-9a-f]{64}$') { throw 'Invalid artifact SHA-256.' }
    $name = Get-PlatformArtifactName -Kind $Kind -JobId $JobId
    Assert-PlatformArtifactAvailable -Agent $Agent -BuildId $BuildId -JobId $JobId `
        -Name $name -WorkDirectory $WorkDirectory

    $destination = Join-Path $WorkDirectory ('download-' + [guid]::NewGuid().ToString('N'))
    $null = New-Item -ItemType Directory -Path $destination
    Push-Location -LiteralPath $destination
    try {
        $null = Invoke-PlatformArtifactCommand -Agent $Agent -Operation download `
            -WorkDirectory $WorkDirectory -Arguments @(
                '--build', $BuildId, '--step', $JobId, '--include-retried-jobs', $name, '.'
            )
    }
    finally { Pop-Location }
    $path = Join-Path $destination $name
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { throw 'Downloaded artifact is missing.' }
    $file = Get-Item -LiteralPath $path
    if ($file.Length -lt 1 -or $file.Length -gt 25MB) { throw 'Invalid artifact size.' }
    Assert-CiChecksum -Path $path -Expected $Checksum
    Write-Host "[OK] Verified exact artifact $name and SHA-256."
    return $path
}

function Publish-PlatformArtifact {
    param(
        [Parameter(Mandatory)][string]$Agent,
        [Parameter(Mandatory)][string]$BuildId,
        [Parameter(Mandatory)][string]$JobId,
        [Parameter(Mandatory)][string]$Kind,
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$WorkDirectory
    )
    $name = Get-PlatformArtifactName -Kind $Kind -JobId $JobId
    $file = Get-Item -LiteralPath $Path -ErrorAction Stop
    if ($file.PSIsContainer -or $file.Length -lt 1 -or $file.Length -gt 25MB) {
        throw 'Invalid report file.'
    }
    if ($file.Name -cne $name) { throw 'Report name does not match its producing job.' }
    $hash = Get-CiChecksum -Path $file.FullName
    Push-Location -LiteralPath $file.DirectoryName
    try {
        $null = Invoke-PlatformArtifactCommand -Agent $Agent -Operation upload `
            -Arguments @($name) -WorkDirectory $WorkDirectory
    }
    finally { Pop-Location }

    # Proof of a successful artifact round-trip BEFORE uploading approval steps.
    $null = Receive-PlatformArtifact -Agent $Agent -BuildId $BuildId -JobId $JobId `
        -Kind $Kind -Checksum $hash -WorkDirectory $WorkDirectory
    $null = Invoke-CiBuildkite -Arguments @('meta-data','set',"platform-$Kind-job",$JobId)
    $null = Invoke-CiBuildkite -Arguments @('meta-data','set',"platform-$Kind-sha256",$hash)
    Write-Host "[OK] Published and round-trip verified $name"
    return $hash
}
