package opentofu.guardrails

import rego.v1

# Replacements contain delete in either ordering.
production_deletions := [r |
    some r in resource_changes
    r.mode == "managed"
    r.change.actions == ["delete"]
]

production_replacements := [r |
    some r in resource_changes
    r.mode == "managed"
    "delete" in r.change.actions
    "create" in r.change.actions
]

deny contains sprintf("OPENTOFU-010: Production deletion blocked (%d change(s)).", [count(production_deletions)]) if {
    data.platform.environment == "prd"
    count(production_deletions) > 0
}

deny contains sprintf("OPENTOFU-011: Production replacement blocked (%d change(s)).", [count(production_replacements)]) if {
    data.platform.environment == "prd"
    count(production_replacements) > 0
}

deny contains "OPENTOFU-012: Protected resource type has a delete or forget action." if {
    some r in resource_changes
    r.mode == "managed"
    r.type in data.platform.protected_resource_types
    some action in r.change.actions
    action in {"delete", "forget"}
}

warn contains "OPENTOFU-013: Development plan contains deletion or replacement; inspect impact before approval." if {
    data.platform.environment == "dev"
    some r in resource_changes
    r.mode == "managed"
    "delete" in r.change.actions
}
