#requires -Version 7.0
[CmdletBinding()]
param(
    [Parameter(Mandatory, Position = 0)]
    [string]$MessagePath
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

if (-not (Test-Path -LiteralPath $MessagePath -PathType Leaf)) {
    throw 'Git commit message file not found.'
}

$subject = [string](Get-Content -LiteralPath $MessagePath -TotalCount 1)

# Allow Git-generated merge/revert subjects; new changes use czg-style subjects.
$generated = '^(?:Merge\s.+|Revert\s".+")$'
$conventional = '^[a-z][a-z0-9-]*(?:\([^()\r\n]+\))?!?:\s+\S.*$'

if ($subject -cmatch $generated -or $subject -cmatch $conventional) {
    exit 0
}

Write-Error 'Use a Conventional Commit subject, e.g. feat(checkly): add health checks. Use czg to compose the commit.'
exit 1
