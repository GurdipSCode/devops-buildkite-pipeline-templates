package opentofu.guardrails

import rego.v1

valid_plan if {
    is_object(input)
    is_string(input.format_version)
    regex.match("^1[.][0-9]+$", input.format_version)
    input.errored == false
    is_object(input.configuration)
    # Older plan formats can omit provider_config when there are no configs.
    is_object(object.get(input.configuration, "provider_config", {}))
    is_object(input.planned_values)
    is_array(resource_changes)
}

deny contains "OPENTOFU-002: Input is missing required OpenTofu plan metadata or has an unsupported format." if {
    not valid_plan
}

deny contains "OPENTOFU-003: Plan is incomplete; generate a complete plan before approval." if {
    object.get(input, "complete", true) != true
}

deny contains "OPENTOFU-004: Plan contains deferred changes." if {
    count(object.get(input, "deferred_changes", [])) > 0
}

known_action_sequences := {
    ["no-op"], ["create"], ["read"], ["update"],
    ["delete"], ["delete", "create"], ["create", "delete"],
    ["forget"], ["create", "forget"], ["forget", "create"], ["open"],
}

valid_resource_change(r) if {
    is_object(r)
    is_string(r.address)
    r.address != ""
    r.mode in {"managed", "data", "ephemeral"}
    is_string(r.type)
    r.type != ""
    is_object(r.change)
    r.change.actions in known_action_sequences
}

deny contains "OPENTOFU-005: At least one resource change has unsupported or incomplete action metadata." if {
    some r in resource_changes
    not valid_resource_change(r)
}
