path "kv/data/platform/github/pipeline-maintenance-write" {
  capabilities = ["read"]
}

path "auth/token/revoke-self" {
  capabilities = ["update"]
}

path "kv/data/platform/buildkite/pipeline-maintenance-write" {
  capabilities = ["read"]
}
