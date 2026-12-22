function Publish-KosliEvidence {
    param([System.Collections.IDictionary]$Settings,[string]$Action,[bool]$Passed)
    foreach ($field in @('kosli_api_token','kosli_org','kosli_flow')) {
        if ([string]::IsNullOrWhiteSpace([string]$Settings[$field])) { throw "Missing integration field: $field." }
    }
    $trail = $env:BUILDKITE_BUILD_ID
    $env:KOSLI_API_TOKEN = [string]$Settings['kosli_api_token']
    try {
        $org = [string]$Settings['kosli_org']
        $flow = [string]$Settings['kosli_flow']
        $null = Invoke-PlatformCommand 'kosli' @('begin','trail',$trail,"--org=$org","--flow=$flow") -Quiet
        $status = $Passed.ToString().ToLowerInvariant()
        $null = Invoke-PlatformCommand 'kosli' @('attest','generic',"--org=$org","--flow=$flow","--trail=$trail","--name=$Action","--compliant=$status") -Quiet
        Write-Host '[OK] Kosli evidence recorded.'
    }
    finally { Remove-Item Env:KOSLI_API_TOKEN -ErrorAction SilentlyContinue }
}
