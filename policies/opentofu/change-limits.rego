package opentofu.guardrails

import rego.v1

is_modification(r) if {
    some action in r.change.actions
    action in {"create", "update", "delete", "forget"}
}

managed_modifications := [r |
    some r in resource_changes
    r.mode == "managed"
    is_modification(r)
]

deny contains sprintf("OPENTOFU-040: Change budget exceeded (%d planned managed changes; maximum %d).", [count(managed_modifications), data.platform.max_managed_changes]) if {
    valid_context
    count(managed_modifications) > data.platform.max_managed_changes
}
