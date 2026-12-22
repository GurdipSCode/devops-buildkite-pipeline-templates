function Invoke-TofuMockTests {
    param([string]$Provider,[string]$TemplateRoot)
    $source = Join-Path $TemplateRoot "config/mock-tests/$Provider"
    if (-not (Test-Path -LiteralPath $source -PathType Container)) { throw 'No reviewed mock suite for this provider.' }
    $fixture = @(Get-ChildItem -LiteralPath $source -File -Filter '*.tofutest.hcl')
    if ($fixture.Count -eq 0) { throw 'Mock suite is empty.' }
    # Use only the pinned shared test files, not arbitrary service test files.
    $relative = ".runtime/mock-tests-$([guid]::NewGuid().ToString('N'))"
    $null = New-Item -ItemType Directory -Path $relative -Force
    try {
        $argsList = @('test',"-test-directory=$relative",'-no-color')
        foreach ($file in $fixture) {
            Copy-Item -LiteralPath $file.FullName -Destination (Join-Path $relative $file.Name)
            $argsList += "-filter=$relative/$($file.Name)"
        }
        Invoke-TofuInit -WithoutBackend
        $null = Invoke-PlatformCommand 'tofu' $argsList
    }
    finally { Remove-Item -LiteralPath $relative -Recurse -Force -ErrorAction SilentlyContinue }
}
