package opentofu.guardrails

import rego.v1

warn contains sprintf("OPENTOFU-050: Plan reports %d resource drift entries; investigate before applying.", [count(input.resource_drift)]) if {
    is_array(input.resource_drift)
    count(input.resource_drift) > 0
}
