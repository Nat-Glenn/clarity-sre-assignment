# Purpose: Input variables for the isolated-EKS infrastructure module.
# Workflow: Infrastructure stack. Values come from terraform/infrastructure.
# Inputs: See each variable. Defaults are chosen for a small, cost-conscious demo.
# Outputs: None (see outputs.tf).
# Used by: main.tf of terraform/infrastructure and every .tf file in this module.

# ---------------------------------------------------------------------------
# General
# ---------------------------------------------------------------------------

variable "name" {
  description = "Name prefix for all resources and the EKS cluster name. Keep it short (<= 26 chars): it is part of S3 bucket names."
  type        = string
  default     = "clarity-eks"

  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{1,25}$", var.name))
    error_message = "name must be 2-26 chars: lowercase letters, digits and hyphens, starting with a letter."
  }
}

variable "architecture" {
  description = "CPU architecture for worker nodes, the admin instance, mirrored images and the Terraform/kubectl binaries (amd64 or arm64)."
  type        = string
  default     = "amd64"

  validation {
    condition     = contains(["amd64", "arm64"], var.architecture)
    error_message = "architecture must be amd64 or arm64."
  }
}

variable "state_bucket_name" {
  description = "Name of the pre-existing S3 bucket that holds Terraform state (created by scripts/bootstrap-state.sh). Used for the admin role and the S3 endpoint policy."
  type        = string
}

variable "force_delete_storage" {
  description = "Allow `terraform destroy` to delete non-empty ECR repositories and the artifact bucket. Does not affect the state bucket."
  type        = bool
  default     = true
}

# ---------------------------------------------------------------------------
# Networking
# ---------------------------------------------------------------------------

variable "vpc_cidr" {
  description = "CIDR block of the VPC."
  type        = string
  default     = "10.0.0.0/16"
}

variable "availability_zone_count" {
  description = "Number of availability zones (and private subnets) to use."
  type        = number
  default     = 3

  validation {
    condition     = var.availability_zone_count >= 2 && var.availability_zone_count <= 6
    error_message = "availability_zone_count must be between 2 and 6 (EKS needs at least two)."
  }
}

variable "private_subnet_cidrs" {
  description = "Explicit private subnet CIDRs, one per AZ. Leave empty to carve /24 subnets out of vpc_cidr."
  type        = list(string)
  default     = []

  validation {
    condition     = alltrue([for c in var.private_subnet_cidrs : can(cidrhost(c, 0))])
    error_message = "private_subnet_cidrs must contain valid CIDR blocks."
  }
}

# ---------------------------------------------------------------------------
# EKS cluster and nodes
# ---------------------------------------------------------------------------

variable "kubernetes_version" {
  description = "EKS Kubernetes version. Must be in standard or extended support; see the EKS version calendar."
  type        = string
  default     = "1.36"
}

variable "addon_versions" {
  description = "Optional add-on version overrides keyed by add-on name. When a key is absent, the default version AWS publishes for kubernetes_version is used (compatible by construction)."
  type        = map(string)
  default     = {}
}

variable "cluster_log_types" {
  description = "EKS control plane log types sent to CloudWatch Logs."
  type        = list(string)
  default     = ["api", "audit", "authenticator", "controllerManager", "scheduler"]
}

variable "log_retention_days" {
  description = "Retention (days) for the EKS control plane log group. Must be a value CloudWatch Logs accepts (e.g. 7, 14, 30, 90)."
  type        = number
  default     = 30
}

variable "cluster_admin_principal_arns" {
  description = "IAM role/user ARNs granted cluster-admin through EKS access entries (human administrators). The admin instance role is always granted access."
  type        = list(string)
  default     = []
}

variable "node_instance_types" {
  description = "Worker instance types. Null selects t3.medium (amd64) or t4g.medium (arm64)."
  type        = list(string)
  default     = null
}

variable "node_desired_size" {
  description = "Desired worker node count."
  type        = number
  default     = 3
}

variable "node_min_size" {
  description = "Minimum worker node count."
  type        = number
  default     = 3
}

variable "node_max_size" {
  description = "Maximum worker node count."
  type        = number
  default     = 4
}

variable "node_disk_size_gb" {
  description = "Size of the encrypted root EBS volume on each worker node."
  type        = number
  default     = 30
}

variable "node_imds_hop_limit" {
  description = "IMDSv2 hop limit on worker nodes. Null (default) selects 1, or 2 when Container Insights is enabled (Fluent Bit pods query IMDS). 1 keeps pods away from the node role's credentials."
  type        = number
  default     = null

  validation {
    condition     = var.node_imds_hop_limit == null ? true : contains([1, 2], var.node_imds_hop_limit)
    error_message = "node_imds_hop_limit must be 1 or 2 (or null for the default)."
  }
}

variable "vpc_cni_pod_identity" {
  description = "Give the VPC CNI (aws-node) its AWS permissions through an EKS Pod Identity role instead of the node IAM role. Set false to fall back to AmazonEKS_CNI_Policy on the node role if nodes fail to become Ready."
  type        = bool
  default     = true
}

# ---------------------------------------------------------------------------
# Administrative instance
# ---------------------------------------------------------------------------

variable "admin_instance_type" {
  description = "Instance type of the private admin host. Null selects t3.small (amd64) or t4g.small (arm64)."
  type        = string
  default     = null
}

variable "admin_ami_id" {
  description = "Pin the admin AMI (Amazon Linux 2023, matching `architecture`). Null resolves the latest AL2023 AMI at creation time; later AMI releases never replace the instance."
  type        = string
  default     = null
}

variable "admin_root_volume_gb" {
  description = "Root volume size of the admin instance. Holds the Terraform/kubectl binaries and the provider mirror."
  type        = number
  default     = 30
}

# ---------------------------------------------------------------------------
# Container images and observability
# ---------------------------------------------------------------------------

variable "enable_container_insights" {
  description = "Opt in to CloudWatch Container Insights: mirrors the add-on images into ECR, adds the logs VPC endpoint and installs the amazon-cloudwatch-observability add-on. Off by default because add-on/image compatibility in an isolated VPC is not verified (see README). Control plane logs and EC2 metrics do not depend on it."
  type        = bool
  default     = false
}

variable "mirrored_images" {
  description = "Public images mirrored into private ECR, keyed by repository name (created as <name>/<key>). `hello-nginx` is the sample app; the rest are used by the CloudWatch add-on. Tags are immutable in ECR."
  type = map(object({
    source = string
    tag    = string
  }))
  default = {
    "hello-nginx" = {
      source = "public.ecr.aws/nginx/nginx-unprivileged"
      tag    = "1.30.6"
    }
    "cloudwatch-agent" = {
      source = "public.ecr.aws/cloudwatch-agent/cloudwatch-agent"
      tag    = "1.300075.0b2061"
    }
    "cloudwatch-agent-operator" = {
      source = "public.ecr.aws/cloudwatch-agent/cloudwatch-agent-operator"
      tag    = "3.9.0"
    }
    "aws-for-fluent-bit" = {
      source = "public.ecr.aws/aws-observability/aws-for-fluent-bit"
      tag    = "3.5.9"
    }
  }
}
