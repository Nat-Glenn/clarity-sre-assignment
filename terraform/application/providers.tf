# Purpose: Configure the Kubernetes provider to reach the PRIVATE EKS endpoint with short-lived
#          AWS credentials.
# Workflow: Application stack.
# Inputs: Cluster endpoint/CA/name from infrastructure outputs (via infrastructure.auto.tfvars.json).
# Outputs: None.
# Used by: modules/application resources.
#
# Authentication uses the provider's `exec` plugin to run `aws eks get-token`. The provider
# calls it whenever it needs a token, so a fresh ~15-minute token is obtained on demand and
# long applies never fail on expiry. (A token captured once at plan time, for example from
# `data.aws_eks_cluster_auth`, can expire mid-operation.) Credentials come from the admin
# instance profile; nothing is stored in the repository or state.

provider "kubernetes" {
  host                   = var.cluster_endpoint
  cluster_ca_certificate = base64decode(var.cluster_certificate_authority_data)

  exec {
    api_version = "client.authentication.k8s.io/v1beta1"
    command     = "aws"
    args        = ["eks", "get-token", "--cluster-name", var.cluster_name, "--region", var.region]
  }
}
