package opentofu.guardrails

import rego.v1

# Removing a resource from management can be risky even if the remote
# infrastructure itself is not destroyed.
deny contains "OPENTOFU-020: Resource removal from state (forget) is blocked." if {
    some r in resource_changes
    "forget" in r.change.actions
}

warn contains "OPENTOFU-021: Plan contains a resource address move; review the state migration." if {
    some r in resource_changes
    is_string(r.previous_address)
    r.previous_address != r.address
}

warn contains "OPENTOFU-022: Plan includes a resource import; confirm ownership and intended state." if {
    some r in resource_changes
    object.get(r.change, "importing", null) != null
}
