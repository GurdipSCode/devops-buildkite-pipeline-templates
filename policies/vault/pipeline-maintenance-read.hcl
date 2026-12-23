# Install in DevOps. No access to provider or onboarding credentials.
path "kv/data/platform/github/pipeline-maintenance-read" {
  capabilities = ["read"]
}

path "auth/token/revoke-self" {
  capabilities = ["update"]
}
