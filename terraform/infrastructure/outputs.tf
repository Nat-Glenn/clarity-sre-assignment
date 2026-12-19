# Purpose: Re-export module outputs so scripts can read them with `terraform output -raw`.
# Workflow: Infrastructure stack -> scripts/deploy.sh builds the application stack's inputs from these.
# Inputs: module.infrastructure outputs.
# Outputs: Connection details, admin instance, buckets, ECR data. None are secrets.
# Used by: scripts/deploy.sh, scripts/prepare-bundle.sh, scripts/destroy.sh.

output "region" {
  value = module.infrastructure.region
}

output "architecture" {
  value = module.infrastructure.architecture
}

output "cluster_name" {
  value = module.infrastructure.cluster_name
}

output "cluster_endpoint" {
  value = module.infrastructure.cluster_endpoint
}

output "cluster_certificate_authority_data" {
  value = module.infrastructure.cluster_certificate_authority_data
}

output "node_group_name" {
  value = module.infrastructure.node_group_name
}

output "admin_instance_id" {
  value = module.infrastructure.admin_instance_id
}

output "artifact_bucket_name" {
  value = module.infrastructure.artifact_bucket_name
}

output "ecr_registry" {
  value = module.infrastructure.ecr_registry
}

output "ecr_repository_urls" {
  value = module.infrastructure.ecr_repository_urls
}

output "image_mirror_manifest" {
  value = module.infrastructure.image_mirror_manifest
}

output "kubernetes_version" {
  value = module.infrastructure.kubernetes_version
}

output "container_insights_enabled" {
  value = module.infrastructure.container_insights_enabled
}

output "node_desired_size" {
  value = module.infrastructure.node_desired_size
}

output "app_image_repository_name" {
  value = module.infrastructure.app_image_repository_name
}

output "control_plane_log_group" {
  value = module.infrastructure.control_plane_log_group
}

output "container_insights_log_group_prefix" {
  value = module.infrastructure.container_insights_log_group_prefix
}
