# OpenTofu fleet sync

Additive package for **GurdipSCode/devops-buildkite-pipeline-templates**.
It does not replace the prior audit, initialize, pipeline-sync, standards-sync
or release pipelines. The new workflow reuses the existing engines directly.

## 1. Prerequisites

Merge this overlay into the central repository. The following files must
already exist from your previous maintenance / reconcile packages:

- scripts/maintenance/ci-common.ps1 (metadata, checksum, Vault, preview checks)
- scripts/maintenance/maintenance-common.ps1
- scripts/maintenance/update-service-pipelines.ps1
- scripts/maintenance/audit-template-versions.ps1
- scripts/maintenance/standards-sync.py (the version supporting Reconcile)
- templates/service/.buildkite/ (canonical service pipeline files)
- templates/service/governance/ and config/repository-standards*.json
- reviewed config/policy-profiles/<provider>/<env>.json and
  config/mock-tests/<provider> for every eligible pipeline update

The overlay includes its own job-specific artifact adapter, so it does not
require editing the existing standalone workflows or their artifact helper.

The OpenTofu queue needs PowerShell 7.4+, Python 3.10+, Git, GitHub CLI and an
up-to-date Buildkite agent (native secret injection, artifact search/download,
pipeline upload from JSON). Existing HTTPS Git checkout authentication is
still required for Buildkite's initial checkout. All rollout credentials are
read from Vault through the existing maintenance AppRoles.

## 2. Buildkite setup

Create a **new pipeline**:

| Setting | Value |
|---|---|
| Name / slug | devops-platform-opentofu-sync |
| Git repository | https://github.com/GurdipSCode/devops-buildkite-pipeline-templates.git |
| Default branch | main |
| Cluster | DevOps |
| Queue | OpenTofu |

Initial Steps configuration:

```yaml
agents:
  queue: OpenTofu

steps:
  - label: ":pipeline: Load OpenTofu fleet sync"
    if: build.branch == "main" && build.pull_request.id == null
    command: "buildkite-agent pipeline upload .buildkite/maintenance/platform-sync.yml"
```

Use existing protected main / restricted pipeline and artifact access.
Do not enable privileged rollout from PR builds.

### Extend existing Buildkite secret access policies

No new Vault policies, tokens, AppRoles or provider credentials are required
if your read/write maintenance roles already work. However, each of the
following **existing Buildkite cluster-scoped secret policies** must allow the
new pipeline:

- devops_terraform_services_pipeline_maintenance_read_roleid
- devops_terraform_services_pipeline_maintenance_read_secretid
- devops_terraform_services_pipeline_maintenance_write_roleid
- devops_terraform_services_pipeline_maintenance_write_secretid

Preserve existing access rules for existing pipelines; append a rule limited
to this new slug, main and the verified OpenTofu queue ID:

```yaml
- pipeline_slug: "devops-platform-opentofu-sync"
  build_branch: "main"
  cluster_queue_id: "b201ebe9-f4a6-4065-b5a5-aa2e23f515ed"
```

Verify the queue ID is still correct in the DevOps cluster. The actual
secrets are unchanged; do not paste any RoleID, SecretID or API token in the
pipeline YAML or Buildkite metadata.

The supplied YAML preserves your isolated development Vault's current
HTTP origin (http://vaultdev.gssira.com:8200) and explicit lab exception.
HTTP transmits credentials without transport encryption; use only in your
isolated trusted lab. Use HTTPS for any production Vault endpoint.

## 3. Operations and workflow

### Audit only (recommended first run)

One provider selection, one environment readiness selection, and no writes.
The workflow audits the actual provider repository main against the template
commit pinned by the build, then audits governance files. The result is a
combined JSON artifact and Buildkite annotation.

### Sync pipelines and repository standards

1. Preview canonical .buildkite files + service.json for the selected
   providers. The selection (including `all`) is frozen to named providers
   visible to the maintenance read token; maximum 100, use batches if needed.
2. Upload a unique, job-bound artifact and prove it can be downloaded with
   the same hash. If there is eligible work, show the preview SHA-256 and
   dynamically upload a PR-creation approval block.
3. Approve that checksum. Apply revalidates the exact provider base commits
   and approved row signatures with the existing pipeline rollout engine.
   It creates PRs only. No incomplete/draft pipeline updates are offered.
4. Review and merge the pipeline PRs in GitHub using your usual checks and
   branch protections. Release the merge-confirmation block. The next read
   job confirms the PRs are MERGED into main and the updated pipeline files
   and pins match the reviewed template.
5. Preview governance against the **new** provider bases. If eligible work
   exists, approve its separate preview SHA-256. Apply uses the existing
   standards engine's exact approved file hashes, conflict scope and
   provider-base checks. It creates PRs only.
6. Review/merge these PRs and release the second merge-confirmation block.
7. Recheck merged PRs in GitHub, audit both repository scopes, and publish
   `platform-fleet-report-<job-id>.json`. The same annotation shows per-provider
   pipeline status, standards status and overall result.

If either preview has no eligible work, that stage skips its approval,
write step and merge gate automatically. An unready provider is never
automatically deployed or force-updated. Existing standards conflicts are
reported; they are not replaced by Sync.

### Reconcile

Same sequence as Sync, except explicit allowlisted governance conflicts may
be proposed for replacement. `all` means all approved governance managed
paths, not all files in the repo. Use exact comma-separated names for a
smaller scope. Existing seed-only docs, alternate configs, symlinks and
invalid/unsafe paths are still protected by the standards engine.

### Result definitions

| Result | Interpretation |
|---|---|
| Current | Exact pipeline contents/pin, repo readiness and governance content match |
| Deferred | Pipeline is current; governance changes remain intentionally deferred (e.g. no reviewed Mergify check mapping) |
| NeedsAttention | Drift, missing prerequisites, unresolved conflicts, uninitialized/empty repositories or audit errors |
| Excluded | Both engines skipped the repository, for example archived/forked repos |

Audit is informational: drift alone does not fail the audit job, but engine
errors do. Sync/Reconcile fail final verification for unresolved active
repository drift or readiness problems. Deferred/excluded are called out,
not falsely counted as Current. The combined report is **repository
compliance**, not a live Buildkite/Vault/security scan or actual infrastructure
compliance assessment.

## 4. Failure recovery

- Artifact failure: the job checks availability/download/SHA before allowing
  an approval. Inspect the categorized error and exact producing job's
  Artifacts tab. Do not approve a regenerated or different artifact.
- Readiness failure: add reviewed provider profiles/mock tests (and real .tf
  config) to the correct repos. Fix the prerequisites; then start a new build.
- Base changed, approval mismatched, or partial PR creation: inspect GitHub
  and the generated phase artifact, then start a fresh build. No force pushes,
  automatic merges or changes to protected main.
- Premature merge confirmation: once the actual approved PRs are MERGED,
  retry the failed **read verification** job if it had not uploaded subsequent
  steps; otherwise start a fresh build to avoid duplicate dynamic step keys.
- A halted phase does not upload later privileged stages. Its phase artifact,
  where available, is the diagnostic; a final combined fleet report is only
  published after the read-only audit/verification actually runs.

Existing provider Buildkite Settings > Steps must still use
`buildkite-agent pipeline upload .buildkite/pipeline.yml`; preserve their
Vault authentication environment. The workflow updates repository-owned
pipeline files and pins through PRs. It does not overwrite live Buildkite
settings or rewrite historical builds. Run a new deployment build after
merging to see the new steps.

## 5. Tests

All 28 existing standards-engine tests and 6 new offline fleet bridge tests
passed against the existing source. Static YAML and artifact/approval
contract checks also passed. No live Buildkite, Vault, or GitHub writes were
performed. PowerShell and Pester were not available in the delivery
environment, so run the following locally before pushing:

```powershell
$failed = $false
Get-ChildItem scripts/maintenance -Filter '*.ps1' | ForEach-Object {
    $tokens = $null
    $errors = $null
    [void][System.Management.Automation.Language.Parser]::ParseFile(
        $_.FullName, [ref]$tokens, [ref]$errors
    )
    if ($errors.Count -gt 0) {
        $failed = $true
        Write-Host "[FAIL] $($_.FullName)"
        $errors | ForEach-Object { Write-Host $_.Message }
    }
}
if ($failed) { throw 'PowerShell syntax check failed.' }
Invoke-Pester -Path tests/maintenance/PlatformSync.Tests.ps1 -CI
python -B -m unittest discover -s tests/maintenance -p 'test*.py'
```

Start with a single provider, Audit, then Sync/Reconcile. Only expand to all
after you have validated the live agent, artifact storage and merge gates.
