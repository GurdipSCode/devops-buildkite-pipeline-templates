function Invoke-TFLint {
    $null = Invoke-PlatformCommand 'tflint' @('--init')
    $null = Invoke-PlatformCommand 'tflint' @('--recursive')
}
