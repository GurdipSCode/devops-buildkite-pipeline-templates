function Invoke-Trivy {
    # GitGuardian is the dedicated GitHub secret-detection gate.
    $null = Invoke-PlatformCommand 'trivy' @('fs','--scanners','vuln,misconfig','--severity','HIGH,CRITICAL','--exit-code','1','--skip-dirs','.terraform','.')
}
