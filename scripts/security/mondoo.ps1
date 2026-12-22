function Invoke-MondooConfigurationScan {
    # Only source HCL, no saved plan, state, or provider credentials.
    $null = Invoke-PlatformCommand 'cnspec' @('scan','terraform','.','--ignore-dot-terraform') -Quiet
    Write-Host '[OK] Mondoo configuration scan.'
}
