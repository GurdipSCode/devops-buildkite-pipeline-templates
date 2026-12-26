#requires -Version 7.4
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false

function Get-CiProviderSelection {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Value,
        [switch]$Single
    )

    $value = $Value.Trim()
    if ($value -ceq 'all') {
        if ($Single) { throw 'Initialization requires exactly one provider.' }
        return [pscustomobject]@{ All = $true; Names = @() }
    }

    $names = @($value.Split(',') | ForEach-Object { $_.Trim() })
    if ($names.Count -lt 1 -or $names.Count -gt 100) {
        throw 'Select between 1 and 100 named providers, or all.'
    }
    foreach ($name in $names) {
        if ($name -ceq 'all' -or $name -cnotmatch '^[a-z][a-z0-9-]{0,62}$') {
            throw 'Invalid provider selection. Use lowercase provider identifiers.'
        }
    }

    $names = @($names | Sort-Object -Unique)
    if ($Single -and $names.Count -ne 1) {
        throw 'Initialization requires exactly one provider.'
    }
    [pscustomobject]@{ All = $false; Names = $names }
}

function Get-CiEnvironmentSelection {
    param([Parameter(Mandatory)][string]$Value)
    switch -CaseSensitive ($Value) {
        'prd' { 'prd' }
        'dev' { 'dev' }
        'both' { 'dev'; 'prd' }
        default { throw 'Invalid environment selection.' }
    }
}

function Invoke-CiBuildkite {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string[]]$Arguments,
        [string]$InputText
    )

    $command = @(Get-Command buildkite-agent -CommandType Application -ErrorAction Stop)[0]

    # Log the command family, subcommand and safe metadata key only.
    # Never include command values, metadata contents, input text or native
    # stderr, which could contain sensitive agent/environment details.
    $operation = if ($Arguments[0] -cin @('meta-data','artifact','pipeline','annotate')) {
        $Arguments[0]
    }
    else {
        'agent'
    }
    if ($operation -cin @('meta-data','artifact','pipeline') -and $Arguments.Count -ge 2 -and
        $Arguments[1] -cin @('get','set','exists','download','upload','search')) {
        $operation += " $($Arguments[1])"
    }
    if ($Arguments[0] -ceq 'meta-data' -and $Arguments.Count -ge 3 -and
        $Arguments[2] -cmatch '^[a-zA-Z0-9_-]{1,100}$') {
        $operation += " $($Arguments[2])"
    }

    $lines = if ($PSBoundParameters.ContainsKey('InputText')) {
        @($InputText | & $command.Source @Arguments 2>$null)
    }
    else {
        @(& $command.Source @Arguments 2>$null)
    }
    $exitCode = $LASTEXITCODE
    if ($exitCode -ne 0) {
        $hint = switch -Regex ($operation) {
            '^meta-data get ' { 'Check that the required input was submitted in this build. Start a new build from main after updating the YAML.'; break }
            '^artifact download' { 'Check the preview job, artifact and build identity.'; break }
            '^artifact upload' { 'Check the report path and agent artifact access.'; break }
            '^pipeline upload' { 'Check the uploaded YAML, queue and permissions.'; break }
            default { 'Review agent access and the build configuration.' }
        }
        throw "Buildkite operation failed: $operation (Exit code: $exitCode). $hint"
    }

    foreach ($line in $lines) { [string]$line }
}

function Get-CiMetadata {
    param([Parameter(Mandatory)][string]$Key)
    $lines = @(Invoke-CiBuildkite -Arguments @('meta-data', 'get', $Key))
    if ($lines.Count -ne 1 -or [string]::IsNullOrWhiteSpace($lines[0])) {
        throw "Required Buildkite metadata is missing or invalid: $Key"
    }
    return $lines[0].Trim()
}

function Get-CiChecksum {
    param([Parameter(Mandatory)][string]$Path)
    return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant()
}

function Assert-CiChecksum {
    param([string]$Path, [string]$Expected)
    if ($Expected -notmatch '^[0-9a-f]{64}$' -or
        (Get-CiChecksum -Path $Path) -cne $Expected.ToLowerInvariant()) {
        throw 'The approved preview checksum does not match. Start a new build.'
    }
}

function Assert-CiBuildContext {
    param(
        [Parameter(Mandatory)][ValidateSet('Audit','Initialize','Update')][string]$Mode,
        [Parameter(Mandatory)][string]$Root
    )

    $slugs = @{
        Audit      = 'devops-platform-opentofu-pipeline-audit'
        Initialize = 'devops-platform-opentofu-pipeline-initialize'
        Update     = 'devops-platform-opentofu-pipeline-sync'
    }
    if ($env:BUILDKITE -cne 'true' -or
        $env:BUILDKITE_BRANCH -cne 'main' -or
        $env:BUILDKITE_PULL_REQUEST -cne 'false' -or
        $env:BUILDKITE_PIPELINE_SLUG -cne $slugs[$Mode]) {
        throw 'Maintenance is restricted to the expected Buildkite pipeline on protected main, without a pull request.'
    }
    if ($env:BUILDKITE_BUILD_ID -notmatch '^[0-9a-f-]{36}$' -or
        $env:BUILDKITE_JOB_ID -notmatch '^[0-9a-f-]{36}$' -or
        $env:BUILDKITE_COMMIT -cnotmatch '^(?:[0-9a-f]{40}|[0-9a-f]{64})$') {
        throw 'Buildkite build, job or commit identity is invalid.'
    }

    $git = @(Get-Command git -CommandType Application -ErrorAction Stop)[0]
    $head = @(& $git.Source -C $Root rev-parse HEAD 2>$null)
    if ($LASTEXITCODE -ne 0 -or $head.Count -ne 1 -or
        $head[0].Trim() -cne $env:BUILDKITE_COMMIT) {
        throw 'The checked-out repository does not match the Buildkite commit.'
    }

    return $env:BUILDKITE_COMMIT
}

function Set-CiGitHubCredential {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][ValidateSet('read','write')][string]$Access,
        [Parameter(Mandatory)][string]$WorkDirectory,
        [AllowEmptyString()][string]$RoleId,
        [AllowEmptyString()][string]$SecretId
    )

    $vaultToken = $null
    $token = $null
    $login = $null
    $secret = $null
    $headers = $null
    $body = $null
    $address = [string]$env:VAULT_ADDR

    # Never pass AppRole credentials into git/gh or a child process.
    Remove-Item Env:VAULT_APPROLE_ROLE_ID,Env:VAULT_APPROLE_SECRET_ID,Env:VAULT_TOKEN -ErrorAction SilentlyContinue

    try {
        if ([string]::IsNullOrWhiteSpace($roleId) -or [string]::IsNullOrWhiteSpace($secretId)) {
            throw 'Buildkite did not inject the maintenance AppRole credentials.'
        }
        if ($env:VAULT_NAMESPACE -cne 'DevOps') {
            throw 'Maintenance Vault namespace must be DevOps.'
        }

        $uri = $null
        if (-not [uri]::TryCreate($address, [UriKind]::Absolute, [ref]$uri) -or
            -not $uri.Host -or $uri.UserInfo -or $uri.Query -or $uri.Fragment -or
            $uri.AbsolutePath -ne '/' -or $uri.Scheme -notin @('http','https')) {
            throw 'Invalid Vault origin.'
        }
        if ($uri.Scheme -ne 'https') {
            if ($address.TrimEnd('/') -cne 'http://vaultdev.gssira.com:8200' -or
                $env:MAINTENANCE_ALLOW_HTTP_LAB -cne 'true') {
                throw 'HTTPS is required except for the explicitly allowed isolated Vault lab.'
            }
            Write-Warning 'Vault uses unencrypted HTTP. Use only in the isolated development lab.'
        }
        $address = $address.TrimEnd('/')
        $headers = @{ 'X-Vault-Namespace' = 'DevOps' }
        $body = ConvertTo-Json -InputObject @{ role_id = $roleId; secret_id = $secretId } -Compress
        try {
            $login = Invoke-RestMethod -Method POST -Uri "$address/v1/auth/approle/login" `
                -Headers $headers -ContentType 'application/json' -Body $body `
                -MaximumRedirection 0 -TimeoutSec 30 -ErrorAction Stop
            $vaultToken = [string]$login.auth.client_token
            if ([string]::IsNullOrWhiteSpace($vaultToken)) { throw 'Missing Vault session.' }
        }
        catch { throw 'Maintenance Vault AppRole login failed. Check the role, SecretID, namespace and TTL.' }

        $headers['X-Vault-Token'] = $vaultToken
        try {
            $path = "kv/data/platform/github/pipeline-maintenance-$Access"
            $secret = Invoke-RestMethod -Method GET -Uri "$address/v1/$path" -Headers $headers `
                -MaximumRedirection 0 -TimeoutSec 30 -ErrorAction Stop
            $token = [string]$secret.data.data.token
            if ([string]::IsNullOrWhiteSpace($token) -or $token -match '\s') {
                throw 'Missing or invalid GitHub credential.'
            }
        }
        catch { throw "Unable to read the maintenance $Access GitHub credential from Vault." }
    }
    finally {
        if ($vaultToken -and $headers) {
            try {
                $null = Invoke-RestMethod -Method POST -Uri "$address/v1/auth/token/revoke-self" `
                    -Headers $headers -MaximumRedirection 0 -TimeoutSec 30 -ErrorAction Stop
            }
            catch { Write-Warning 'Vault token revocation could not be confirmed; its short TTL is the fallback.' }
        }
        $roleId = $null; $secretId = $null; $vaultToken = $null
        $login = $null; $secret = $null; $headers = $null; $body = $null
    }

    # Isolate git/gh configuration. Never save a token with gh auth login,
    # git config, in a URL, in a file, or on the command line.
    $ghConfig = Join-Path $WorkDirectory 'gh'
    $emptyHooks = Join-Path $WorkDirectory 'empty-hooks'
    $gitConfig = Join-Path $WorkDirectory 'empty.gitconfig'
    $null = New-Item -ItemType Directory -Path $ghConfig, $emptyHooks
    [IO.File]::WriteAllText($gitConfig, '')

    foreach ($name in @('GITHUB_TOKEN','GH_ENTERPRISE_TOKEN','GITHUB_ENTERPRISE_TOKEN',
        'GH_DEBUG','GIT_TRACE','GIT_TRACE_PACKET','GIT_TRACE_CURL','GIT_TRACE_CURL_NO_DATA',
        'GIT_CURL_VERBOSE','GIT_TRACE2','GIT_TRACE2_EVENT','GIT_TRACE2_PERF',
        'GIT_CONFIG_PARAMETERS','GIT_CONFIG','GIT_CONFIG_SYSTEM','GIT_SSL_NO_VERIFY',
        'GIT_ASKPASS','SSH_ASKPASS')) {
        [Environment]::SetEnvironmentVariable($name, $null, 'Process')
    }

    $env:GH_CONFIG_DIR = $ghConfig
    $env:GH_HOST = 'github.com'
    $env:GH_PROMPT_DISABLED = '1'
    $env:GIT_TERMINAL_PROMPT = '0'
    $env:GIT_CONFIG_GLOBAL = $gitConfig
    $env:GIT_CONFIG_NOSYSTEM = '1'
    $env:GH_TOKEN = $token
    $token = $null

    $identityName = if ($env:MAINTENANCE_GIT_NAME) { $env:MAINTENANCE_GIT_NAME } else { 'DevOps Platform Maintenance' }
    $identityEmail = if ($env:MAINTENANCE_GIT_EMAIL) { $env:MAINTENANCE_GIT_EMAIL } else { 'platform-maintenance@users.noreply.github.com' }
    if ($identityName -match '[\r\n]' -or $identityEmail -notmatch '^[^@\s]+@[^@\s]+$') {
        throw 'Invalid maintenance Git author identity.'
    }

    $settings = [ordered]@{
        'credential.https://github.com.helper' = '!gh auth git-credential'
        'core.hooksPath' = $emptyHooks
        'user.name' = $identityName
        'user.email' = $identityEmail
        'commit.gpgsign' = 'false'
        'http.sslVerify' = 'true'
        'protocol.file.allow' = 'never'
        'protocol.ext.allow' = 'never'
    }
    $env:GIT_CONFIG_COUNT = [string]$settings.Count
    $i = 0
    foreach ($entry in $settings.GetEnumerator()) {
        [Environment]::SetEnvironmentVariable("GIT_CONFIG_KEY_$i", [string]$entry.Key, 'Process')
        [Environment]::SetEnvironmentVariable("GIT_CONFIG_VALUE_$i", [string]$entry.Value, 'Process')
        $i++
    }

    Write-Host "[OK] Loaded $Access GitHub credential from Vault."
}

function Get-CiEligibleRows {
    param(
        [AllowEmptyCollection()][object[]]$Rows,
        [switch]$AllowIncomplete
    )
    foreach ($row in $Rows) {
        if ($row.Status -ceq 'WouldCreatePR' -or
            ($AllowIncomplete -and $row.Status -ceq 'WouldCreateDraftPR')) {
            if ([string]$row.Provider -cnotmatch '^[a-z][a-z0-9-]{0,62}$' -or
                [string]$row.BaseCommit -cnotmatch '^(?:[0-9a-f]{40}|[0-9a-f]{64})$') {
                throw 'Preview contains an invalid eligible provider or base commit.'
            }
            $row
        }
    }
}

function Get-CiRowSignature {
    param([Parameter(Mandatory)]$Row)
    # Compare only the complete nonsecret preview inputs and readiness result.
    $data = [ordered]@{
        Provider        = [string]$Row.Provider
        Repository      = [string]$Row.Repository
        BaseCommit      = [string]$Row.BaseCommit
        CurrentCommit   = [string]$Row.CurrentCommit
        TargetCommit    = [string]$Row.TargetCommit
        Status          = [string]$Row.Status
        ChangedFiles    = [string]$Row.ChangedFiles
        ReadinessIssues = [string]$Row.ReadinessIssues
    }
    ConvertTo-Json -InputObject $data -Compress -Depth 5
}

function Assert-CiPreviewRows {
    param(
        [Parameter(Mandatory)][object[]]$Approved,
        [AllowEmptyCollection()][object[]]$Current
    )
    if ($Approved.Count -ne $Current.Count) { throw 'Preview provider set changed since approval.' }
    $a = @($Approved | Sort-Object Provider)
    $b = @($Current | Sort-Object Provider)
    for ($i = 0; $i -lt $a.Count; $i++) {
        if ((Get-CiRowSignature -Row $a[$i]) -cne (Get-CiRowSignature -Row $b[$i])) {
            throw 'Provider state or readiness changed after approval. Create a new preview.'
        }
    }
}
