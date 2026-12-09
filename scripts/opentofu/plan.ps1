function Invoke-TofuPlan {
    tofu plan -input=false -out=tfplan

    if ($LASTEXITCODE -ne 0) {
        throw "OpenTofu plan failed"
    }
}
