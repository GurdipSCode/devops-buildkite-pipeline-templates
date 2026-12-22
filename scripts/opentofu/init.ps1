function Invoke-TofuInit {
    param([switch]$WithoutBackend)
    Assert-ReviewedLockfile
    $argsList = @('init','-input=false','-lockfile=readonly','-no-color')
    if ($WithoutBackend) { $argsList += '-backend=false' }
    else { $argsList += '-reconfigure' }
    $null = Invoke-PlatformCommand 'tofu' $argsList -Quiet
    Assert-ReviewedLockfile
    Write-Host '[OK] OpenTofu initialized.'
}
