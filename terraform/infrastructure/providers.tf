# Purpose: AWS provider configuration for the infrastructure stack.
# Workflow: Infrastructure stack.
# Inputs: var.region; AWS credentials come from the standard environment/profile chain
#         (never from files in this repository).
# Outputs: None.
# Used by: All resources in modules/infrastructure.

provider "aws" {
  region = var.region

  default_tags {
    tags = {
      Project   = var.name
      ManagedBy = "terraform"
      Stack     = "infrastructure"
    }
  }
}
