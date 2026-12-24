# Contract: the Axiom example defines axiom_dataset.managed with for_each
# over var.datasets and a required, sensitive var.axiom_api_token.
# The dummy token is not a credential. The provider is mocked.
mock_provider "axiom" {}

variables {
  axiom_api_token = "mock-only-not-a-credential"
}

run "single_dataset_plan" {
  command = plan

  variables {
    datasets = {
      test = {
        name        = "mock-only"
        description = "Mocked dataset"
      }
    }
  }

  assert {
    condition     = length(axiom_dataset.managed) == 1
    error_message = "Exactly one dataset must be planned."
  }

  assert {
    condition     = axiom_dataset.managed["test"].name == "mock-only"
    error_message = "Dataset name does not match the requested configuration."
  }

  assert {
    condition     = axiom_dataset.managed["test"].description == "Mocked dataset"
    error_message = "Dataset description was not preserved."
  }
}

run "multiple_datasets_plan" {
  command = plan

  variables {
    datasets = {
      application = {
        name        = "mock-application"
        description = "Mock application logs"
      }
      audit = {
        name        = "mock-audit"
        description = "Mock audit logs"
      }
    }
  }

  assert {
    condition     = toset(keys(axiom_dataset.managed)) == toset(["application", "audit"])
    error_message = "Dataset instance keys must match the requested dataset map."
  }

  assert {
    condition = (
      axiom_dataset.managed["application"].name == "mock-application" &&
      axiom_dataset.managed["application"].description == "Mock application logs" &&
      axiom_dataset.managed["audit"].name == "mock-audit" &&
      axiom_dataset.managed["audit"].description == "Mock audit logs"
    )
    error_message = "Dataset properties must remain attached to their own instance keys."
  }
}

run "empty_dataset_map_plan" {
  command = plan

  variables {
    datasets = {}
  }

  assert {
    condition     = length(axiom_dataset.managed) == 0
    error_message = "An empty dataset map must not create unexpected datasets."
  }
}
