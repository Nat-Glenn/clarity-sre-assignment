# Purpose: CloudWatch observability for the isolated cluster:
#            - Always on: EKS control plane logs (log group with configurable retention) and the
#              standard EC2 metrics CloudWatch collects automatically. Neither needs VPC endpoints.
#            - Opt-in (enable_container_insights, default false): Container Insights through the
#              amazon-cloudwatch-observability add-on, with its images mirrored into private ECR.
# Workflow: Infrastructure stack. deploy.sh mirrors the images BEFORE the full apply, so the add-on
#           is created or updated only after the images it references exist in ECR.
# Inputs: enable_container_insights, mirrored_images, log_retention_days, addon_versions.
# Outputs: Log group name (outputs.tf).
# Used by: eks.tf (cluster depends on the log group).
#
# Container Insights status: NOT verified, hence opt-in. What is established and what is not:
#   - The four pinned images exist on public.ecr.aws for linux/amd64 and linux/arm64 (checked
#     against the registry), and their repository names match the Helm chart.
#   - NOT established: that these tags are the ones the add-on version AWS selects for
#     kubernetes_version expects; that its configuration schema accepts the override keys below;
#     and that the add-on pulls no other image. The upstream chart also enables kube-state-metrics
#     and node-exporter (registry.k8s.io / quay.io) in recent versions; this stack does not mirror
#     those, so they would fail to start in the isolated VPC. deploy.sh runs a read-only schema
#     preflight (aws eks describe-addon-configuration) and warns about these components.
#
# Why images are overridden: the add-on's default images live on public.ecr.aws, which isolated
# nodes cannot reach. The chart builds each image as
#   <repositoryDomainMap[region] or repositoryDomainMap.public>/<repository>:<tag>
# so pointing `public` at our private registry makes it pull the mirrored copies.

# ---------------------------------------------------------------------------
# Control plane logs
# ---------------------------------------------------------------------------

# Created explicitly (not by EKS) so retention is managed and the group is deleted with the stack.
resource "aws_cloudwatch_log_group" "cluster" {
  name              = "/aws/eks/${var.name}/cluster"
  retention_in_days = var.log_retention_days
}

# ---------------------------------------------------------------------------
# Container Insights add-on
# ---------------------------------------------------------------------------

locals {
  # Mirror target for add-on images: <account>.dkr.ecr.<region>.amazonaws.com/<name>/<repo>:<tag>
  cloudwatch_image_domain = "${local.ecr_registry}/${var.name}"

  cloudwatch_image_overrides = {
    for key in ["cloudwatch-agent", "cloudwatch-agent-operator", "aws-for-fluent-bit"] : key => {
      repository          = key
      tag                 = "${var.mirrored_images[key].tag}-${var.architecture}" # matches the mirrored ECR tag
      repositoryDomainMap = { public = local.cloudwatch_image_domain }
    }
  }

  cloudwatch_addon_configuration = {
    agent         = { image = local.cloudwatch_image_overrides["cloudwatch-agent"] }
    manager       = { image = local.cloudwatch_image_overrides["cloudwatch-agent-operator"] }
    containerLogs = { fluentBit = { image = local.cloudwatch_image_overrides["aws-for-fluent-bit"] } }
  }
}

data "aws_eks_addon_version" "cloudwatch" {
  count = var.enable_container_insights ? 1 : 0

  addon_name         = "amazon-cloudwatch-observability"
  kubernetes_version = var.kubernetes_version
  most_recent        = false
}

# EKS Pod Identity: the agent's service account gets only CloudWatchAgentServerPolicy,
# instead of attaching that policy to every pod on the node role (trust policy: eks.tf).
resource "aws_iam_role" "cloudwatch_agent" {
  count = var.enable_container_insights ? 1 : 0

  name               = "${var.name}-cloudwatch-agent"
  assume_role_policy = data.aws_iam_policy_document.pods_assume.json
}

resource "aws_iam_role_policy_attachment" "cloudwatch_agent" {
  count = var.enable_container_insights ? 1 : 0

  role       = aws_iam_role.cloudwatch_agent[0].name
  policy_arn = "arn:aws:iam::aws:policy/CloudWatchAgentServerPolicy"
}

resource "aws_eks_addon" "cloudwatch" {
  count = var.enable_container_insights ? 1 : 0

  cluster_name                = aws_eks_cluster.this.name
  addon_name                  = "amazon-cloudwatch-observability"
  addon_version               = lookup(var.addon_versions, "amazon-cloudwatch-observability", data.aws_eks_addon_version.cloudwatch[0].version)
  configuration_values        = jsonencode(local.cloudwatch_addon_configuration)
  resolve_conflicts_on_create = "OVERWRITE"
  resolve_conflicts_on_update = "OVERWRITE"

  pod_identity_association {
    role_arn        = aws_iam_role.cloudwatch_agent[0].arn
    service_account = "cloudwatch-agent"
  }

  timeouts {
    create = "20m"
    update = "20m"
  }

  # Needs schedulable nodes, DNS, the Pod Identity agent, and the ECR repositories. The images
  # themselves are pushed by mirror-image.sh before this resource is applied.
  depends_on = [
    aws_eks_addon.after_nodes,
    aws_eks_addon.before_nodes,
    aws_iam_role_policy_attachment.cloudwatch_agent,
    aws_ecr_repository.mirrored,
  ]
}
