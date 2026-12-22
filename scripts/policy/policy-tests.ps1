function Invoke-PlatformPolicyTests {
    param([string]$TemplateRoot)
    $null = Invoke-PlatformCommand 'opa' @('test',(Join-Path $TemplateRoot 'policies/opentofu'),(Join-Path $TemplateRoot 'tests/rego'),'-v')
}
