# Purpose: Terraform/provider constraints and the remote state backend of the application root.
# Workflow: Application stack (run on the private admin instance by scripts/remote-run.sh).
# Inputs: Backend settings arrive through -backend-config flags (bucket, key, region, ...).
# Outputs: None.
# Used by: terraform init/plan/apply in this directory.
#
# Only the Kubernetes provider is needed here. That keeps the offline provider mirror tiny:
# one provider package for the admin instance's OS/architecture.

terraform {
  required_version = ">= 1.10.0"

  required_providers {
    kubernetes = {
      source  = "hashicorp/kubernetes"
      version = "~> 3.0"
    }
  }

  # State key: application/terraform.tfstate (separate from infrastructure/terraform.tfstate).
  backend "s3" {}
}
