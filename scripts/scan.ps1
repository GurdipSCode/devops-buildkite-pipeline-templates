#requires -Version 7.2

[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [ValidateSet(
        'all',
        'fmt',
        'tflint',
        'checkov',
        'trivy',
        'gitguardian',
        'semgrep',
        'plan'
    )]
    [string]$Scanner,

    [Parameter(Mandatory)]
    [string]$WorkingDirectory,

    [string]$PlanPath
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$WorkingDirectory = (
    Resolve-Path -LiteralPath $WorkingDirectory
).Path

$repositoryRoot = Split-Path -Parent $PSScriptRoot
$configRoot = Join-Path $repositoryRoot 'config'
$policyRoot = Join-Path $repositoryRoot 'policies/opentofu'

foreach ($file in @(
    'security/checkov'
    'security/trivy'
    'security/gitguardian'
    'security/semgrep'
    'security/conftest'
    'quality/tflint'
    'opentofu/fmt'
    'opentofu/show'
)) {
    . (Join-Path $PSScriptRoot "$file.ps1")
}

$scanners = if ($Scanner -eq 'all') {
    @(
        'fmt'
        'tflint'
        'checkov'
        'trivy'
        'gitguardian'
        'semgrep'
    )
}
else {
    @($Scanner)
}

foreach ($name in $scanners) {

    Write-Host "Running scanner: $name"

    switch ($name) {

        'fmt' {
            Invoke-TofuFormat `
                -WorkingDirectory $WorkingDirectory
        }

        'tflint' {
            Invoke-TFLint `
                -WorkingDirectory $WorkingDirectory `
                -ConfigPath (Join-Path $configRoot 'tflint.hcl')
        }

        'checkov' {
            Invoke-Checkov `
                -WorkingDirectory $WorkingDirectory `
                -ConfigPath (Join-Path $configRoot 'checkov.yml')
        }

        'trivy' {
            Invoke-Trivy `
                -WorkingDirectory $WorkingDirectory `
                -ConfigPath (Join-Path $configRoot 'trivy.yml')
        }

        'gitguardian' {
            Invoke-GitGuardian `
                -WorkingDirectory $WorkingDirectory
        }

        'semgrep' {
            Invoke-Semgrep `
                -WorkingDirectory $WorkingDirectory `
                -ConfigPath (Join-Path $configRoot 'semgrep.yml')
        }

        'plan' {

            if (-not $PlanPath) {
                throw 'PlanPath is required for plan scanning'
            }

            $temporaryDirectory = Join-Path `
                ([System.IO.Path]::GetTempPath()) `
                ([guid]::NewGuid().ToString())

            New-Item `
                -ItemType Directory `
                -Path $temporaryDirectory | Out-Null

            $jsonPath = Join-Path `
                $temporaryDirectory `
                'plan.json'

            try {
                Export-TofuPlanJson `
                    -WorkingDirectory $WorkingDirectory `
                    -PlanPath $PlanPath `
                    -OutputPath $jsonPath

                Invoke-Checkov `
                    -PlanPath $jsonPath `
                    -ConfigPath (Join-Path $configRoot 'checkov.yml')

                Invoke-Conftest `
                    -PlanPath $jsonPath `
                    -PolicyPath $policyRoot
            }
            finally {
                Remove-Item `
                    -LiteralPath $temporaryDirectory `
                    -Recurse `
                    -Force
            }
        }
    }
}

Write-Host 'All requested checks completed successfully'
