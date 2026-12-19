# Purpose: Declare the Terraform and provider versions required by the infrastructure module.
# Workflow: Infrastructure stack (network, EKS, ECR, admin host, observability).
# Inputs/outputs: None.
# Used by: terraform/infrastructure (root configuration) when it calls this module.

terraform {
  required_version = ">= 1.10.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
  }
}
