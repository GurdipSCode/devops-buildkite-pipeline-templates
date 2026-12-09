function Invoke-TofuInit {
    tofu init -input=false -reconfigure

    if ($LASTEXITCODE -ne 0) {
        throw "OpenTofu init failed"
    }
}
