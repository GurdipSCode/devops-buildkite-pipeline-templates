# Module release recovery

Identify the affected version and consuming repositories. Do not rewrite
published tags. Publish a reviewed corrective release or have consumers
evaluate pinning an earlier compatible version. A module version rollback is
not automatically a safe infrastructure rollback: consumers must review plans
and migrations, and must manage state recovery through their own procedures.
