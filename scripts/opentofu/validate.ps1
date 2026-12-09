function Invoke-TofuValidate {
    tofu validate

    if ($LASTEXITCODE -ne 0) {
        throw "OpenTofu validate failed"
    }
}
