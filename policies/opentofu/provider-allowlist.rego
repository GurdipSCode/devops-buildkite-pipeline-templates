package opentofu.guardrails

import rego.v1

# full_name in provider_config provides the fully-qualified provider source.
# This policy is a plan-stage control, not a substitute for pre-init
# provider mirror restrictions and lockfile validation.
deny contains "OPENTOFU-030: Configured provider source is missing or not approved." if {
    some _, provider in object.get(input.configuration, "provider_config", {})
    source := object.get(provider, "full_name", "")
    not approved_provider(source)
}

# Some plan formats put fully-qualified sources on changes as well.
# Check those without assuming older short names are full sources.
deny contains "OPENTOFU-031: Resource change refers to an unapproved provider source." if {
    some r in resource_changes
    source := r.provider_name
    is_string(source)
    contains(source, "/")
    not approved_provider(source)
}
