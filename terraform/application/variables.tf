# Purpose: Inputs of the application root configuration.
# Workflow: Application stack. The first five come from infrastructure outputs: scripts/prepare-bundle.sh
#           writes them to infrastructure.auto.tfvars.json inside the deployment bundle. The rest are
#           optional overrides (terraform.tfvars).
# Inputs/outputs: None beyond the variables themselves.
# Used by: providers.tf, main.tf.

# --- From the infrastructure stack (generated; do not edit by hand) ---

variable "region" {
  description = "AWS region of the EKS cluster (used by `aws eks get-token`)."
  type        = string
}

variable "cluster_name" {
  description = "EKS cluster name."
  type        = string
}

variable "cluster_endpoint" {
  description = "Private EKS API endpoint URL."
  type        = string
}

variable "cluster_certificate_authority_data" {
  description = "Base64-encoded cluster CA certificate."
  type        = string
}

variable "image" {
  description = "Digest-pinned private ECR image reference produced by scripts/mirror-image.sh."
  type        = string
}

# --- Optional overrides ---

variable "namespace" {
  description = "Application namespace."
  type        = string
  default     = "hello-world"
}

variable "replicas" {
  description = "Number of NGINX replicas."
  type        = number
  default     = 3
}

variable "greeting" {
  description = "Text shown on the HTML page."
  type        = string
  default     = "Hello World from Clarity EKS"
}
