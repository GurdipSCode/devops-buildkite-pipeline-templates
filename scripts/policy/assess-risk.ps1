function Get-PlanRisk {
    param([hashtable]$Summary,[ValidateSet('dev','prd')][string]$Environment)
    if ($Summary.delete -gt 0 -or $Summary.replacement -gt 0) { return 'high' }
    if ($Environment -eq 'prd' -and ($Summary.create + $Summary.update -gt 0)) { return 'medium' }
    return 'low'
}
