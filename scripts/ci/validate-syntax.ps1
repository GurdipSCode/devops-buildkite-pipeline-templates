#requires -Version 7.2
$ErrorActionPreference='Stop'
$failed=$false
$root=Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
foreach ($file in Get-ChildItem -LiteralPath $root -Filter '*.ps1' -File -Recurse) {
    $tokens=$null; $errors=$null
    $null=[System.Management.Automation.Language.Parser]::ParseFile($file.FullName,[ref]$tokens,[ref]$errors)
    if ($errors.Count -gt 0) {
        $failed=$true
        foreach ($e in $errors) { Write-Host "$($file.Name):$($e.Extent.StartLineNumber): $($e.Message)" }
    }
    else { Write-Host "[OK] $($file.Name)" }
}
if ($failed) { exit 1 }
