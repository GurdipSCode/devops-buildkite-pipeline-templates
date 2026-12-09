function Invoke-TofuApply {
    tofu apply -input=false tfplan

    if ($LASTEXITCODE -ne 0) {
        throw "OpenTofu apply failed"
    }
}
