# Purpose: Terraform/provider version constraints and the remote state backend for the
#          infrastructure root configuration.
# Workflow: Infrastructure stack (run from an internet-connected machine).
# Inputs: Backend settings are supplied at `terraform init` time via -backend-config
#         (scripts/deploy.sh does this); nothing account-specific is committed.
# Outputs: None.
# Used by: terraform init/plan/apply in this directory.

terraform {
  required_version = ">= 1.10.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
  }

  # Partial configuration: bucket, key, region, encrypt and use_lockfile come from
  # -backend-config flags or backend.hcl. `use_lockfile` enables S3-native locking
  # (Terraform >= 1.10), so no DynamoDB table is needed.
  backend "s3" {}
}
