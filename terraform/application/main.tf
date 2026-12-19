# Purpose: Root configuration that instantiates the Hello World application module.
# Workflow: Application stack; state key application/terraform.tfstate.
# Inputs: Variables from variables.tf.
# Outputs: See outputs.tf.
# Used by: scripts/remote-run.sh on the admin instance.

module "application" {
  source = "../modules/application"

  image     = var.image
  namespace = var.namespace
  replicas  = var.replicas
  greeting  = var.greeting
}
