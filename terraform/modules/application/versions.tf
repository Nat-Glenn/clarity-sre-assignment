# Purpose: Declare provider requirements for the application module.
# Workflow: Application stack.
# Inputs/outputs: None.
# Used by: terraform/application (root configuration) when it calls this module.

terraform {
  required_version = ">= 1.10.0"

  required_providers {
    kubernetes = {
      source  = "hashicorp/kubernetes"
      version = "~> 3.0"
    }
  }
}
