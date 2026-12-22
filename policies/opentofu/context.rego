package opentofu.guardrails

import rego.v1

# Context must come from the trusted platform policy/configuration repository.
valid_context if {
    data.platform.environment in {"dev", "prd"}
    is_array(data.platform.approved_provider_sources)
    count(data.platform.approved_provider_sources) > 0
    every source in data.platform.approved_provider_sources {
        is_string(source)
        count(split(source, "/")) == 3
        every segment in split(source, "/") {
            segment != ""
        }
    }
    is_array(data.platform.protected_resource_types)
    every resource_type in data.platform.protected_resource_types {
        is_string(resource_type)
        resource_type != ""
    }
    is_number(data.platform.max_managed_changes)
    data.platform.max_managed_changes > 0
    floor(data.platform.max_managed_changes) == data.platform.max_managed_changes
}

deny contains "OPENTOFU-001: Missing or invalid trusted policy context." if {
    not valid_context
}

resource_changes := object.get(input, "resource_changes", []) if is_object(input)

approved_provider(source) if {
    source in data.platform.approved_provider_sources
}
