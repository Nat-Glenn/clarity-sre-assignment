# Purpose: Values that scripts and the application stack need from the infrastructure stack.
# Workflow: Infrastructure stack -> scripts/deploy.sh reads these (terraform output -raw) and writes
#           the application stack's tfvars, so the admin host never reads infrastructure state.
# Inputs: Resources in this module.
# Outputs: Cluster connection details, admin instance, buckets, ECR repositories, image manifest.
# Used by: terraform/infrastructure/outputs.tf, scripts/*.sh.

output "region" {
  description = "AWS region of the deployment."
  value       = local.region
}

output "architecture" {
  description = "CPU architecture used by nodes, admin host and mirrored images."
  value       = var.architecture
}

output "cluster_name" {
  description = "EKS cluster name."
  value       = aws_eks_cluster.this.name
}

output "cluster_endpoint" {
  description = "Private EKS API endpoint URL (resolvable only inside the VPC)."
  value       = aws_eks_cluster.this.endpoint
}

output "cluster_certificate_authority_data" {
  description = "Base64 cluster CA certificate (public data, not a secret)."
  value       = aws_eks_cluster.this.certificate_authority[0].data
}

output "node_group_name" {
  description = "Managed node group name."
  value       = aws_eks_node_group.main.node_group_name
}

output "admin_instance_id" {
  description = "Instance ID of the SSM-managed admin host."
  value       = aws_instance.admin.id
}

output "artifact_bucket_name" {
  description = "S3 bucket carrying deployment bundles to the admin host."
  value       = aws_s3_bucket.artifacts.id
}

output "ecr_registry" {
  description = "Private ECR registry host."
  value       = local.ecr_registry
}

output "ecr_repository_urls" {
  description = "Private ECR repository URLs by mirrored image key."
  value       = { for key, repo in aws_ecr_repository.mirrored : key => repo.repository_url }
}

# One line per image: "<public source> <ECR repository name> <source tag> <ECR tag>".
# Read by scripts/mirror-image.sh.
output "image_mirror_manifest" {
  description = "Images to mirror into ECR, one per line: <source> <ecr_repository_name> <source_tag> <ecr_tag>."
  value = join("\n", [
    for key, image in local.mirrored_images : "${image.source} ${aws_ecr_repository.mirrored[key].name} ${image.tag} ${image.target_tag}"
  ])
}

# Derived from variables only, so deploy.sh can read them before the cluster exists.
output "kubernetes_version" {
  description = "Configured EKS Kubernetes version."
  value       = var.kubernetes_version
}

output "container_insights_enabled" {
  description = "Whether the opt-in Container Insights add-on is enabled."
  value       = var.enable_container_insights
}

output "node_desired_size" {
  description = "Configured number of worker nodes (used by verification)."
  value       = var.node_desired_size
}

output "app_image_repository_name" {
  description = "ECR repository name that holds the sample application image."
  value       = aws_ecr_repository.mirrored["hello-nginx"].name
}

output "control_plane_log_group" {
  description = "CloudWatch log group for EKS control plane logs."
  value       = aws_cloudwatch_log_group.cluster.name
}

output "container_insights_log_group_prefix" {
  description = "Prefix of log groups the CloudWatch agent creates at runtime (not managed by Terraform)."
  value       = "/aws/containerinsights/${aws_eks_cluster.this.name}/"
}
