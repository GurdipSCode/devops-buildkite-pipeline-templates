#requires -Version 7.2

function Invoke-OpenTofuPolicyCheck {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$PlanPath,

        [Parameter(Mandatory)]
        [string]$PolicyPath,

        [Parameter(Mandatory)]
        [string]$PolicyDataPath,

        # Supplied from the trusted deployment target, not a repository variable.
        [Parameter(Mandatory)]
        [ValidateSet('dev', 'prd')]
        [string]$Environment
    )

    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'
    $PSNativeCommandUseErrorActionPreference = $false

    $planJson = $null
    $report = $null
    $results = $null

    try {
        $plan = Get-Item -LiteralPath $PlanPath -ErrorAction Stop
        $policies = Get-Item -LiteralPath $PolicyPath -ErrorAction Stop
        $dataFile = Get-Item -LiteralPath $PolicyDataPath -ErrorAction Stop

        if ($plan.PSIsContainer -or $plan.Length -eq 0 -or
            -not $policies.PSIsContainer -or $dataFile.PSIsContainer) {
            throw 'Invalid plan, policy directory or policy data file.'
        }

        foreach ($requiredFile in @(
            'context.rego', 'plan-integrity.rego', 'destruction.rego',
            'state-management.rego', 'provider-allowlist.rego',
            'change-limits.rego', 'drift.rego'
        )) {
            if (-not (Test-Path -LiteralPath (Join-Path $policies.FullName $requiredFile) -PathType Leaf)) {
                throw "Required policy file missing: $requiredFile"
            }
        }

        $dataDocument = Get-Content -LiteralPath $dataFile.FullName -Raw |
            ConvertFrom-Json -AsHashtable -ErrorAction Stop

        if ($dataDocument -isnot [System.Collections.IDictionary] -or
            $dataDocument['platform'] -isnot [System.Collections.IDictionary] -or
            $dataDocument['platform']['environment'] -cne $Environment) {
            throw 'Policy context does not match the trusted deployment environment.'
        }

        $tofu = (Get-Command tofu -CommandType Application -ErrorAction Stop |
            Select-Object -First 1).Source
        $conftest = (Get-Command conftest -CommandType Application -ErrorAction Stop |
            Select-Object -First 1).Source

        $originalHash = (Get-FileHash -LiteralPath $plan.FullName -Algorithm SHA256).Hash

        # Keep the potentially sensitive JSON in memory and pass it via stdin.
        # Never log native stderr, raw JSON, or unsanitised policy output.
        $planJson = & $tofu show -json $plan.FullName 2>$null
        if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace(($planJson -join "`n"))) {
            throw 'Unable to read the saved OpenTofu plan.'
        }

        # Invoke Conftest from the trusted, pinned policy checkout, not
        # the deployment repository (which could contain conftest.toml).
        Push-Location -LiteralPath $policies.FullName
        try {
            $report = ($planJson -join "`n") |
                & $conftest test - --parser json --namespace opentofu.guardrails `
                    --policy $policies.FullName --data $dataFile.FullName --output json 2>$null
            $policyExit = $LASTEXITCODE
        }
        finally {
            Pop-Location
        }

        if ([string]::IsNullOrWhiteSpace(($report -join "`n"))) {
            throw "Policy evaluation did not return a report (exit $policyExit)."
        }

        $results = @((($report -join "`n") | ConvertFrom-Json -AsHashtable -ErrorAction Stop))
        if ($results.Count -ne 1 -or $results[0] -isnot [System.Collections.IDictionary]) {
            throw 'Unexpected Conftest report shape.'
        }

        $entry = $results[0]
        $failures = @($entry['failures'] | Where-Object { $null -ne $_ })
        $warnings = @($entry['warnings'] | Where-Object { $null -ne $_ })
        $exceptions = @($entry['exceptions'] | Where-Object { $null -ne $_ })

        # Report only fixed rule identifiers and counts, never raw messages.
        foreach ($finding in @($failures + $warnings)) {
            $message = [string]$finding['msg']
            if ($message -match '^(OPENTOFU-[0-9]{3}):') {
                Write-Host "Policy finding: $($Matches[1])"
            }
        }

        if ($policyExit -ne 0 -or $failures.Count -gt 0 -or $exceptions.Count -gt 0) {
            throw "OpenTofu policy check blocked deployment (exit $policyExit)."
        }

        if (($entry['successes'] -as [int]) -lt 1) {
            throw 'No successful policy checks recorded; refusing to approve the plan.'
        }

        $currentHash = (Get-FileHash -LiteralPath $plan.FullName -Algorithm SHA256).Hash
        if ($currentHash -cne $originalHash) {
            throw 'The plan changed during policy evaluation.'
        }

        if ($warnings.Count -gt 0) {
            Write-Warning "OpenTofu policy check passed with $($warnings.Count) advisory finding(s). Review before approval."
        }

        Write-Host "[OK] OpenTofu policy checks passed for $Environment."
    }
    finally {
        $planJson = $null
        $report = $null
        $results = $null
    }
}
