function Invoke-TofuDrift {
    # Refresh-only planning does not write a refreshed remote state.
    $code = Invoke-PlatformCommand 'tofu' @('plan','-refresh-only','-input=false','-no-color','-lock-timeout=60s','-detailed-exitcode',"-var-file=$env:TF_VAR_FILE") -AllowedExitCodes @(0,2) -Quiet
    if ($code -eq 2) {
        Write-PlatformAnnotation -Text '## Drift detected\nOut-of-band changes were detected. Review manually; no remediation applied.' -Context drift -Style warning
        throw 'Infrastructure drift detected (exit 2).'
    }
    Write-PlatformAnnotation -Text '## No drift detected' -Context drift -Style success
}
