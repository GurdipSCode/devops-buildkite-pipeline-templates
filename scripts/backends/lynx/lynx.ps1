function Assert-LynxBackend {
    $origin = $null
    foreach ($name in @('TF_HTTP_ADDRESS','TF_HTTP_LOCK_ADDRESS','TF_HTTP_UNLOCK_ADDRESS')) {
        $uri = $null
        $value = [Environment]::GetEnvironmentVariable($name)
        if (-not [Uri]::TryCreate($value,[UriKind]::Absolute,[ref]$uri) -or
            $uri.Scheme -notin @('http','https') -or -not $uri.Host -or
            $uri.UserInfo -or $uri.Query -or $uri.Fragment) { throw "Invalid backend endpoint: $name." }
        $current = $uri.GetLeftPart([UriPartial]::Authority)
        if ($uri.Scheme -eq 'http' -and $current -cne 'http://lynx.gssira.com:4000') { throw 'HTTP is only permitted for the existing isolated Lynx lab endpoint.' }
        if ($origin -and $origin -cne $current) { throw 'Lynx endpoints use different origins.' }
        $origin = $current
    }
    if ($origin.StartsWith('http:')) { Write-Warning 'Lynx uses unencrypted lab HTTP. Do not use production credentials/state over this endpoint.' }
}
