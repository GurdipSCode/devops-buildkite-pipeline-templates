#requires -Version 7.4
<#
.SYNOPSIS
    Create reviewed template-upgrade PRs for one or many provider repositories.
.DESCRIPTION
    Dry-run by default. -Apply creates commits on dedicated rollout branches
    and opens PRs; never merges or force-pushes. -AllowIncomplete opens drafts
    when provider-specific prerequisites are missing.
#>
[CmdletBinding(DefaultParameterSetName = 'Selected')]
param(
    [Parameter(Mandatory, ParameterSetName = 'Selected')]
    [ValidatePattern('^[a-z][a-z0-9-]{0,62}$')]
    [string[]]$Provider,

    [Parameter(Mandatory, ParameterSetName = 'All')]
    [switch]$All,

    [Parameter(Mandatory)]
    [ValidatePattern('^(?:[0-9a-f]{40}|[0-9a-f]{64})$')]
    [string]$TemplateCommit,

    [string]$Owner = 'GurdipSCode',

    [ValidateSet('service','module')][string]$RepositoryType = 'service',

    [ValidateSet('dev', 'prd')]
    [string[]]$Environment = @('dev', 'prd'),

    [switch]$Apply,

    [switch]$AllowIncomplete,
    [System.Collections.IDictionary]$ExpectedBaseCommits
)

. (Join-Path $PSScriptRoot 'maintenance-common.ps1')
Invoke-ServicePipelineRollout -Mode Update @PSBoundParameters
