#requires -Version 7.4
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [ValidateSet('Format','Validate','Lint','Checkov','Tfsec','Trivy')]
    [string]$Action
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false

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

function Invoke-ModuleTool {
    param([Parameter(Mandatory)][string]$Name,
          [Parameter(Mandatory)][string[]]$Arguments)
    $tool = Get-Command -Name $Name -CommandType Application -ErrorAction Stop | Select-Object -First 1
    Write-Host "[INFO] Running $Name"
    & $tool.Source @Arguments
    if ($LASTEXITCODE -ne 0) { throw "$Name failed (exit $LASTEXITCODE)." }
}

$root = (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot '..')).Path
$moduleDirectories = @(Get-ModuleConfigurationDirectory -RepositoryRoot $root -Kind Module)
if ($moduleDirectories.Count -eq 0) {
    throw 'No reusable module .tf or .tofu files found at repository root or under modules/.'
}
$exampleDirectories = @(Get-ModuleConfigurationDirectory -RepositoryRoot $root -Kind Example)
Write-Host "[INFO] Discovered $($moduleDirectories.Count) module configuration(s) and $($exampleDirectories.Count) example configuration(s)."
foreach ($directory in $moduleDirectories) {
    Write-Host "[MODULE] $([IO.Path]::GetRelativePath($root, $directory))"
}
foreach ($directory in $exampleDirectories) {
    Write-Host "[EXAMPLE] $([IO.Path]::GetRelativePath($root, $directory))"
}
# Do not inherit service credentials or arbitrary OpenTofu CLI overrides.
# The worker itself must also be isolated from privileged deployment jobs.
foreach ($item in @(Get-ChildItem Env:)) {
    if ($item.Name -match '^(VAULT_|TF_CLI_ARGS(?:_|$)|TF_HTTP_|TF_VAR_|TF_TOKEN_|TOFU_ENCRYPTION$|TF_ENCRYPTION$)') {
        Remove-Item -LiteralPath "Env:$($item.Name)" -ErrorAction Stop
    }
}
$env:TF_IN_AUTOMATION = 'true'
$env:TF_INPUT = 'false'
Push-Location -LiteralPath $root
try {
    switch ($Action) {
        Format { Invoke-ModuleTool -Name tofu -Arguments @('fmt','-check','-recursive') }
        Validate {
            foreach ($directory in ($moduleDirectories + $exampleDirectories)) {
                $relative = [IO.Path]::GetRelativePath($root, $directory)
                Write-Host "[INFO] Validating: $relative"
                # Each directory has its own provider/module cache and backend
                # initialization remains disabled. Never plan or apply.
                $dataDirectory = Join-Path ([IO.Path]::GetTempPath()) ('module-tofu-' + [guid]::NewGuid().ToString('N'))
                Push-Location -LiteralPath $directory
                try {
                    $env:TF_DATA_DIR = $dataDirectory
                    Invoke-ModuleTool -Name tofu -Arguments @('init','-backend=false','-input=false','-no-color')
                    Invoke-ModuleTool -Name tofu -Arguments @('validate','-no-color')
                    Write-Host "[OK] Validated: $relative"
                }
                finally {
                    Pop-Location
                    Remove-Item Env:TF_DATA_DIR -ErrorAction SilentlyContinue
                    if (Test-Path -LiteralPath $dataDirectory) {
                        Remove-Item -LiteralPath $dataDirectory -Recurse -Force
                    }
                }
            }
        }
        Lint {
            Invoke-ModuleTool -Name tflint -Arguments @('--recursive','--init')
            Invoke-ModuleTool -Name tflint -Arguments @('--recursive')
        }
        Checkov { Invoke-ModuleTool -Name checkov -Arguments @('-d','.','--framework','terraform') }
        Tfsec { Invoke-ModuleTool -Name tfsec -Arguments @('.','--no-color') }
        Trivy { Invoke-ModuleTool -Name trivy -Arguments @('fs','--scanners','secret,misconfig','--severity','HIGH,CRITICAL','--exit-code','1','.') }
    }
    Write-Host "[OK] Module $Action completed."
}
finally {
    Pop-Location
    Remove-Item Env:TF_DATA_DIR -ErrorAction SilentlyContinue
}
