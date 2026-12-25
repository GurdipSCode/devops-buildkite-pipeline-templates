# Operations runbook

## Change workflow

1. Create a branch and modify reviewed infrastructure declarations.
2. Run local formatting and validation where feasible; do not initialise the
   live backend on a developer machine merely to run a test.
3. Use czg for Conventional Commit messages.
4. Open a PR, review CodeRabbit and the Buildkite validation results.
5. Have an independent reviewer approve the PR, then use the ready-to-merge
   label only when all relevant checks and plan implications are understood.
6. Start the deployment workflow using the approved revision and environment.
7. Review the generated plan before authorising apply.

## Drift

Use the service's read-only drift workflow. Investigate and document drift
before deciding whether to update configuration or restore the desired state.
Do not automatically apply a remediation solely because a drift run reports
differences.

## Troubleshooting

Check the pinned shared template revision, provider versions, environment
mapping, Vault AppRole access, remote backend identity and sanitized build
reports. Never paste live tokens or raw state into Buildkite or GitHub.
