# Module development and release

Run formatting, validation, lint, and the configured scanners. Use isolated
test fixtures and update examples. Review the proposed semantic version and
changelog with git-cliff using Conventional Commits from czg.

After approval, publish an immutable version tag using the agreed release
workflow. Consumers independently review upgrades and plan/apply changes in
their own repositories. Never apply test infrastructure from ordinary module CI.
