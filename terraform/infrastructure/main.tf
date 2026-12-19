# Purpose: Root configuration that instantiates the isolated EKS infrastructure module.
# Workflow: Infrastructure stack. Applied from an internet-connected machine; state key
#           infrastructure/terraform.tfstate.
# Inputs: Variables from variables.tf.
# Outputs: See outputs.tf.
# Used by: scripts/deploy.sh and scripts/destroy.sh.

module "infrastructure" {
  source = "../modules/infrastructure"

  name                         = var.name
  state_bucket_name            = var.state_bucket_name
  architecture                 = var.architecture
  kubernetes_version           = var.kubernetes_version
  vpc_cidr                     = var.vpc_cidr
  availability_zone_count      = var.availability_zone_count
  private_subnet_cidrs         = var.private_subnet_cidrs
  node_instance_types          = var.node_instance_types
  node_desired_size            = var.node_desired_size
  node_min_size                = var.node_min_size
  node_max_size                = var.node_max_size
  cluster_admin_principal_arns = var.cluster_admin_principal_arns
  admin_instance_type          = var.admin_instance_type
  log_retention_days           = var.log_retention_days
  enable_container_insights    = var.enable_container_insights
  vpc_cni_pod_identity         = var.vpc_cni_pod_identity
  node_imds_hop_limit          = var.node_imds_hop_limit
  force_delete_storage         = var.force_delete_storage
}
