# Purpose: Pin the Terraform CLI and Datadog provider versions for this configuration.
# Workflow: Observability-as-code (Datadog alerting policies).
# Inputs/outputs: None; consumed by `terraform init` to resolve providers.
# Used by: Every Terraform command run from this directory. The resolved provider
#          version is recorded in .terraform.lock.hcl, which is committed.

terraform {
  required_version = ">= 1.5.0"

  required_providers {
    datadog = {
      source  = "DataDog/datadog"
      version = "~> 4.34"
    }
  }
}
