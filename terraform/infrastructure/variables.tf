# Purpose: User-facing inputs of the infrastructure stack. Most are passed straight to
#          modules/infrastructure, which documents them in more detail and holds the
#          advanced options (log types, IMDS hop limit, image catalog, add-on versions).
# Workflow: Infrastructure stack.
# Inputs: terraform.tfvars (copy of terraform.tfvars.example) plus -var flags from scripts/deploy.sh
#         for region, name and state_bucket_name.
# Outputs: None.
# Used by: main.tf, providers.tf.

variable "region" {
  description = "AWS region to deploy into."
  type        = string
}

variable "name" {
  description = "Name prefix for all resources; also the EKS cluster name (<= 26 chars)."
  type        = string
  default     = "clarity-eks"
}

variable "state_bucket_name" {
  description = "Terraform state bucket created by scripts/bootstrap-state.sh."
  type        = string
}

variable "architecture" {
  description = "CPU architecture for nodes, admin host and mirrored images: amd64 or arm64."
  type        = string
  default     = "amd64"
}

variable "kubernetes_version" {
  description = "EKS Kubernetes version (must be in standard or extended support)."
  type        = string
  default     = "1.36"
}

variable "vpc_cidr" {
  description = "VPC CIDR block."
  type        = string
  default     = "10.0.0.0/16"
}

variable "availability_zone_count" {
  description = "Number of AZs / private subnets."
  type        = number
  default     = 3
}

variable "private_subnet_cidrs" {
  description = "Optional explicit private subnet CIDRs (one per AZ). Empty = /24s from vpc_cidr."
  type        = list(string)
  default     = []
}

variable "node_instance_types" {
  description = "Worker instance types. Null = t3.medium (amd64) / t4g.medium (arm64)."
  type        = list(string)
  default     = null
}

variable "node_desired_size" {
  description = "Desired number of worker nodes."
  type        = number
  default     = 3
}

variable "node_min_size" {
  description = "Minimum number of worker nodes."
  type        = number
  default     = 3
}

variable "node_max_size" {
  description = "Maximum number of worker nodes."
  type        = number
  default     = 4
}

variable "cluster_admin_principal_arns" {
  description = "IAM role/user ARNs given cluster-admin via EKS access entries (in addition to the admin instance)."
  type        = list(string)
  default     = []
}

variable "admin_instance_type" {
  description = "Admin instance type. Null = t3.small (amd64) / t4g.small (arm64)."
  type        = string
  default     = null
}

variable "log_retention_days" {
  description = "Retention in days for EKS control plane logs."
  type        = number
  default     = 30
}

variable "enable_container_insights" {
  description = "Opt in to CloudWatch Container Insights (mirrors its images, adds the logs endpoint, installs the add-on). Off by default: compatibility in an isolated VPC is unverified."
  type        = bool
  default     = false
}

variable "vpc_cni_pod_identity" {
  description = "Use an EKS Pod Identity role for the VPC CNI instead of the node role. Set false as a fallback if nodes do not become Ready."
  type        = bool
  default     = true
}

variable "node_imds_hop_limit" {
  description = "IMDSv2 hop limit on nodes: null selects 1 (2 when Container Insights is enabled)."
  type        = number
  default     = null
}

variable "force_delete_storage" {
  description = "Let destroy delete non-empty ECR repositories and the artifact bucket (never the state bucket)."
  type        = bool
  default     = true
}
