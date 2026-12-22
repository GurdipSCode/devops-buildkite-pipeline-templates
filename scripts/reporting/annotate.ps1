function Write-PlatformAnnotation {
    param(
        [Parameter(Mandatory)][string]$Text,
        [Parameter(Mandatory)][string]$Context,
        [ValidateSet('success','info','warning','error')][string]$Style='info'
    )
    # Only trusted, sanitized count/ID strings are passed to this function.
    $Text = $Text.Replace('\n',"`n")
    $Text | & buildkite-agent annotate --context $Context --style $Style
    if ($LASTEXITCODE -ne 0) { throw 'Buildkite annotation failed.' }
}
