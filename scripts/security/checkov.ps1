function Invoke-Checkov {
    $null = Invoke-PlatformCommand 'checkov' @('-d','.','--framework','terraform','--quiet','--compact')
}
