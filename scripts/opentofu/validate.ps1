function Invoke-TofuValidate {
    param([switch]$Quiet)
    $null = Invoke-PlatformCommand 'tofu' @('validate','-no-color') -Quiet:$Quiet
}
