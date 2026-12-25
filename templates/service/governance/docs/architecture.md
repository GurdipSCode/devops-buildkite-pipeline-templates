# Architecture

This provider service repository manages its own infrastructure declarations.
It consumes a reviewed, pinned revision of the shared Buildkite templates.

- Configuration: the approved platform environment configuration repository
  and Vault provide the environment-specific inputs; prefer non-secret
  declarative resource catalogues in Git for service-owned resource intent.
- Credentials: runtime-scoped Vault authentication. Buildkite stores only the
  credentials necessary to authenticate to Vault, not provider tokens.
- State: the Lynx remote HTTP backend, segregated by provider and environment;
  connection and locking configuration is supplied at runtime.
- Validation: Buildkite runs formatting, validation, reviewed mock tests and
  the configured security/policy gates, including GitGuardian and tfsec.
- Review: CodeRabbit provides supplementary review, humans approve, Mergify
  manages explicitly opted-in merges after validation.
- Deployment: a separate approved apply job verifies and uses the reviewed plan.

## Service-specific details to record

- Provider and repository:
- Responsible owner:
- Resource catalogue / modules:
- Supported environments:
- Remote state identity (non-secret identifier only):
- Required credential field names (never values):
- Dependencies and failure modes:

Do not copy CI implementation or shared Vault logic into this repository.
