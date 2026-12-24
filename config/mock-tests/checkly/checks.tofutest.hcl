mock_provider "checkly" {}

variables {
  health_url = "https://example.com/health"
}

run "development_health_check_name" {
  command = plan

  variables {
    environment = "dev"
  }

  assert {
    condition     = module.service_health.check_name == "dev - Service Health"
    error_message = "The development health check must use the dev-specific name."
  }
}

run "production_health_check_name" {
  command = plan

  variables {
    environment = "prd"
  }

  assert {
    condition     = module.service_health.check_name == "prd - Service Health"
    error_message = "The production health check must use the prd-specific name."
  }
}