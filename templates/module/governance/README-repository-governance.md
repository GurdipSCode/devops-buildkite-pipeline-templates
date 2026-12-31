# Reusable OpenTofu module governance

This repository publishes reusable infrastructure code. Deployment and remote
state belong to consuming service repositories; module CI does not plan or apply.

Use czg for Conventional Commits, Lefthook for local formatting and GitGuardian
checks, CodeRabbit for review, Renovate for dependencies, and git-cliff for
changelog/version calculation. Review releases before publishing immutable tags.
The ordinary validation pipeline does not publish a release.

The central standards sync manages the allowlisted tooling files, merges only
the managed .gitignore section, and seeds missing documentation and ownership.
It preserves existing local documentation. Verify actual Buildkite validation
check names before configuring Mergify in the module-specific central override.
