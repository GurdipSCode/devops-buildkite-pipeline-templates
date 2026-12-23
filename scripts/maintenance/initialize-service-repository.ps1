#requires -Version 7.4
<#
.SYNOPSIS
    Initialise the managed Buildkite files in one provider repository.
.DESCRIPTION
    Dry-run by default. Existing repositories receive pull requests.
    An empty Git repository requires -AllowInitialCommit to seed main.
    -AllowIncomplete permits a scaffold or draft PR with missing prerequisites.
    This script never creates the GitHub repository or a Buildkite pipeline.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][ValidatePattern('^[a-z][a-z0-9-]{0,62}$')][string]$Provider,
    [Parameter(Mandatory)][ValidatePattern('^(?:[0-9a-f]{40}|[0-9a-f]{64})$')][string]$TemplateCommit,
    [string]$Owner = 'GurdipSCode',
    [ValidateSet('dev', 'prd')][string[]]$Environment = @('dev', 'prd'),
    [switch]$Apply,
    [switch]$AllowIncomplete,
    [switch]$AllowInitialCommit,
    [System.Collections.IDictionary]$ExpectedBaseCommits
)

. (Join-Path $PSScriptRoot 'maintenance-common.ps1')
Invoke-ServicePipelineRollout -Mode Initialize @PSBoundParameters
