#requires -Version 7.4
<#
.SYNOPSIS
    Compare provider repositories against a reviewed central template commit.
.DESCRIPTION
    Read-only audit of GitHub default-branch configurations, managed file drift,
    template version pins and prerequisites. Does not inspect historical builds
    or validate live Vault, Buildkite or OpenTofu deployment readiness.
#>
[CmdletBinding(DefaultParameterSetName = 'All')]
param(
    [Parameter(Mandatory, ParameterSetName = 'Selected')]
    [ValidatePattern('^[a-z][a-z0-9-]{0,62}$')]
    [string[]]$Provider,

    [Parameter(ParameterSetName = 'All')]
    [switch]$All,

    [Parameter(Mandatory)]
    [ValidatePattern('^(?:[0-9a-f]{40}|[0-9a-f]{64})$')]
    [string]$TemplateCommit,

    [string]$Owner = 'GurdipSCode',

    [ValidateSet('service','module')][string]$RepositoryType = 'service',

    [ValidateSet('dev', 'prd')]
    [string[]]$Environment = @('dev', 'prd')
)

. (Join-Path $PSScriptRoot 'maintenance-common.ps1')

if (-not $PSBoundParameters.ContainsKey('Provider') -and -not $PSBoundParameters.ContainsKey('All')) {
    $PSBoundParameters['All'] = $true
}

Invoke-ServicePipelineRollout -Mode Audit @PSBoundParameters
