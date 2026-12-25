# OpenTofu provider repository governance pack

This repository receives governance files from the centrally maintained
`devops-buildkite-pipeline-templates` repository. Review the standards PR
before merging. The rollout does not change resource definitions, deployment
pipelines, the shared deployment template pin, state, or provider credentials.
Managed configuration is tracked in `.platform/standards.json`. Request
changes to managed files centrally; fill in service docs and ownership locally.

## Setup

1. **Mergify:** in an existing PR, run `gh pr checks PR_NUMBER`. Provide the exact mandatory Buildkite PR validation status names in
   the central repository standards overrides. It must
   represent all mandatory tests and scanners, not a deployment/apply job.
   There is one authoritative CI gate, not a second GitGuardian status check.
   If your pipeline publishes several mandatory validation contexts instead
   of one aggregate, require each exact context in both condition lists.
   Enable Mergify Merge Protections and Merge Queue on the repository; check
   product availability. Protect main in GitHub, require the Buildkite
   validation checks from their trusted app, require independent approval,
   dismiss stale approvals or require approval of the latest push, and set
   Mergify Merge Protections as a required check from the Mergify app.
   The standards sync omits Mergify unless the exact required checks are
   configured centrally. Do not manually insert a placeholder configuration
   or guessed status name.
   Before enabling automatic queueing, confirm validation runs on Mergify's
   queue refs/PRs without production credentials or apply.
   Only trusted operators should add ready-to-merge; never grant bypass
   permissions just to make a queue work. Enable squash merges in GitHub.
   Ensure squash commit titles are Conventional Commits so Git-cliff can
   categorise them. The do-not-merge label blocks automatic merge.
2. **CodeRabbit:** use the existing V2 YAML integration and enable the app.
   Automatic approvals are disabled. TFLint, Trivy, TruffleHog, Gitleaks and Checkov are disabled
   because Buildkite runs GitGuardian, tfsec and the configured security suite.
   CodeRabbit is supplementary review, not the authoritative security gate.
3. **GitGuardian:** enable the existing dashboard/ggshield integration.
   The Buildkite scanner gets GITGUARDIAN_API_KEY from a narrowly scoped
   Vault credential during that step; do not add API tokens to YAML or Git.
   For local use, authorise ggshield using your approved local login method.
   Keep TLS checks enabled. Do not send raw runtime secrets, state or plan
   artifacts to external scanners. Use a source commit or staged changes.
4. **Lefthook:** install Lefthook >= 1.10.10, OpenTofu, ggshield and PowerShell 7
   locally, authenticate ggshield, then run `lefthook install`. Use `czg`
   to compose commit subjects. The hook checks formatting in the working
   tree when IaC files are staged and scans staged changes for secrets.
   It is deliberately read-only (no fmt fixes/staging); partial staging
   may mean the format hook sees an unstaged edit. CI validates the actual
   checkout. Do not install this developer hook as a replacement for CI.
   The PowerShell commit-msg hook accepts conventional subjects and
   Git-generated merge/revert subjects.
5. **Renovate:** enable the app/runner separately. It proposes Terraform
   provider and module updates, limits PR volume, and requires Dependency
   Dashboard approval before creating major-upgrade PRs. No automerge.
   The Terraform manager supports .tf/.tofu declarations; validate your
   actual registry sources and lock-file updates. Do not silently broaden
   allowed provider versions or bypass the reviewed dependency lock file.
6. **CODEOWNERS:** replace the commented placeholders with real users/teams
   that have repository write access, then enable the required code-owner
   review rule if desired. The supplied file sets no active owner and does
   not assume an organisation or team name.
7. **Prettier:** optional for JSON/YAML/Markdown if already installed.
   Leave HCL to `tofu fmt`. Run Prettier only on reviewed source files,
   not generated plans or secret-bearing configuration.
8. **Git-cliff:** with git-cliff installed, generate a local changelog using
   `git-cliff --config cliff.toml --output CHANGELOG.md`. Review the generated
   result before committing. The config uses vMAJOR.MINOR.PATCH tags and
   includes nonconventional history in an Other group. No automatic release,
   tagging or overwrite of an existing CHANGELOG is included.

## Files to keep out of Git

State, sensitive tfvars, backend credentials, saved plans and temporary
reports are intentionally ignored by .gitignore; the provider lock file is
not ignored. Gitignore is not a secret scanner and cannot protect tracked
files or old Git history. Use approved incident response/credential
rotation if a secret has already been committed. JSON resource catalogues
must contain only reviewed non-secret configuration.

The three docs files and ADR template are starting points. Fill in the real
ownership, service details and recovery procedures before using them
operationally. No fake Terraform resources, provider credentials, policy
profiles or mock tests have been added to satisfy readiness gates.

## Validation on your machine

- Open a test PR and inspect the Mergify config validation in its dashboard.
- Verify CodeRabbit accepts the repository configuration.
- Run `renovate-config-validator renovate.json` in your Renovate toolchain.
- Run the Lefthook jobs against a clean reviewed checkout.
- Run `ggshield secret scan pre-commit` only when authorised to send staged
  source to your configured GitGuardian instance.
- Generate a temporary changelog with git-cliff and inspect categories.
- Ensure the new PR validation checks run in Buildkite and fail on security
  or policy violations.

The archive was syntax-checked with generic YAML, JSON and TOML parsers.
The individual CLI tools and live GitHub apps were not available to execute
here. The actual provider repository and check names have not been verified.

## Configuration references

- https://docs.gitguardian.com/ggshield-docs/configuration
- https://docs.mergify.com/merge-protections/auto-merge/
- https://docs.mergify.com/merge-queue/rules/
- https://docs.coderabbit.ai/reference/configuration
- https://docs.renovatebot.com/modules/manager/terraform/
- https://lefthook.dev/configuration/run/
- https://git-cliff.org/docs/configuration/git/
