function Get-SanitizedPlanSummary {
    param([Parameter(Mandatory)][string]$PlanPath)
    $raw = @(& tofu show -json $PlanPath 2>$null)
    if ($LASTEXITCODE -ne 0 -or $raw.Count -eq 0) { throw 'Unable to read the encrypted plan.' }
    try {
        $plan = ($raw -join "`n") | ConvertFrom-Json -AsHashtable
        $counts = @{create=0; update=0; delete=0; replacement=0}
        foreach ($r in @($plan['resource_changes'])) {
            if (-not $r -or $r['mode'] -ne 'managed') { continue }
            $actions = @($r['change']['actions'])
            if ('create' -in $actions -and 'delete' -in $actions) { $counts.replacement++ }
            elseif ('create' -in $actions) { $counts.create++ }
            elseif ('update' -in $actions) { $counts.update++ }
            elseif ('delete' -in $actions) { $counts.delete++ }
        }
        return $counts
    }
    catch { throw 'Unable to summarize plan safely.' }
    finally { $raw = $null; $plan = $null }
}
