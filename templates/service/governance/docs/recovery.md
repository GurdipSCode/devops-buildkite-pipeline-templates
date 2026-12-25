# Recovery runbook

Pause deployment and establish the affected provider and environment.
Record the failed build, Git revision, template revision and non-secret state
identity. Preserve the audit trail and restrict access to diagnostic data.

1. Identify whether failure occurred before apply or during/after apply.
2. For partial apply, inspect the current remote state and real provider
   resources under authorised operational access.
3. Generate a new reviewed plan from the appropriate corrected configuration.
4. Assess replacements, deletions and dependencies before approval.
5. Re-run only when the operation is understood and the current plan is approved.

Never assume that a Git revert is a safe state or infrastructure rollback.
Do not force-unlock until the responsible operator has confirmed no live
operation owns the lock. State restoration or migration requires specific
review, backups, authorisation and a provider/environment-specific procedure.

## Service-specific recovery details

Document the authorised operator, backup location and restore process separately
using non-secret references. Test the recovery procedure in an isolated
environment before relying on it.
