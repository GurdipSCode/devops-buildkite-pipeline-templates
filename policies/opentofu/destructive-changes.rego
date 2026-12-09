package main

import rego.v1

deny contains msg if {
    some resource in input.resource_changes
    some action in resource.change.actions

    action == "delete"

    msg := sprintf(
        "Destructive change detected for resource: %s",
        [resource.address]
    )
}
