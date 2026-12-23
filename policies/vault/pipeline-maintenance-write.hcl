# Install in DevOps. No access to provider or onboarding credentials.
path "kv/data/platform/github/pipeline-maintenance-write" {
  capabilities = ["read"]
}

path "auth/token/revoke-self" {
  capabilities = ["update"]
}
