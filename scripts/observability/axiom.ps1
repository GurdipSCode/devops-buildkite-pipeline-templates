function Publish-AxiomEvent {
    param([System.Collections.IDictionary]$Settings,[string]$Provider,[string]$Action,[bool]$Passed)
    $dataset = [string]$Settings['axiom_dataset']
    $token = [string]$Settings['axiom_ingest_token']
    if ($dataset -cnotmatch '^[A-Za-z0-9_-]{1,128}$' -or [string]::IsNullOrWhiteSpace($token)) { throw 'Missing or invalid Axiom integration fields.' }
    # Fixed fields only. No plan/state, provider properties, or credentials.
    $body = ConvertTo-Json -InputObject @(@{
        _time=[DateTimeOffset]::UtcNow.ToString('o')
        provider=$Provider
        action=$Action
        passed=$Passed
        build_id=$env:BUILDKITE_BUILD_ID
        commit=$env:BUILDKITE_COMMIT
    }) -Compress
    try {
        # Legacy US East endpoint; opt in only if it meets data residency requirements.
        Invoke-RestMethod -Method Post -Uri "https://api.axiom.co/v1/datasets/$dataset/ingest" -Headers @{Authorization="Bearer $token"} -ContentType 'application/json' -Body $body -MaximumRedirection 0 -TimeoutSec 30 | Out-Null
        Write-Host '[OK] Axiom event recorded.'
    }
    catch { throw 'Axiom telemetry request failed.' }
}
