$env:OCTOPUS_URL = $env:PLATFORM_OCTOPUS_URL
if (!$env:OCTOPUS_URL) { throw 'Missing PLATFORM_OCTOPUS_URL' }
$env:OCTOPUS_APIKEY = Get-VaultField "secret/terraform/providers/octopus/$env:DEPLOY_ENV" 'api_key'
