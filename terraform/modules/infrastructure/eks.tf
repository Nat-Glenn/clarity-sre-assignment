# Purpose: The EKS control plane (private endpoint only), its managed node group, IAM roles,
#          access entries for administrators/deployers and the core add-ons.
# Workflow: Infrastructure stack. The application stack deploys onto this cluster.
# Inputs: Network, endpoints and ECR from sibling files; EKS/node variables.
# Outputs: Cluster name/endpoint/CA (consumed by outputs.tf).
# Used by: observability.tf (add-on), admin.tf (access entry), scripts via outputs.
#
# Ordering that matters in an isolated VPC:
#   1. Endpoints exist (nodes need ECR/S3/EC2/EKS to bootstrap).
#   2. vpc-cni, kube-proxy and eks-pod-identity-agent are created BEFORE the node group so
#      nodes can become Ready as soon as they join. vpc-cni gets its IAM permissions from Pod
#      Identity, so aws-node waits (and retries) for the agent after the nodes join.
#   3. coredns and the CloudWatch add-on are created AFTER the node group (they need nodes).

# ---------------------------------------------------------------------------
# Cluster
# ---------------------------------------------------------------------------

data "aws_iam_policy_document" "eks_assume" {
  statement {
    actions = ["sts:AssumeRole"]

    principals {
      type        = "Service"
      identifiers = ["eks.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "cluster" {
  name               = "${var.name}-cluster"
  assume_role_policy = data.aws_iam_policy_document.eks_assume.json
}

resource "aws_iam_role_policy_attachment" "cluster" {
  role       = aws_iam_role.cluster.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonEKSClusterPolicy"
}

# ADDITIONAL security group, attached to the control plane ENIs only (not to nodes). EKS also creates
# its own "cluster security group" (eks-cluster-sg-*; aws_eks_cluster.this.vpc_config[0].cluster_security_group_id)
# that is attached to those ENIs AND to the managed nodes, with an allow-all rule from itself, which is
# what lets nodes reach the API. This additional group only admits the admin instance on 443.
resource "aws_security_group" "cluster_api" {
  name_prefix = "${var.name}-api-"
  description = "Private EKS API access from the admin instance"
  vpc_id      = aws_vpc.main.id

  tags = { Name = "${var.name}-cluster-api" }

  lifecycle {
    create_before_destroy = true
  }
}

resource "aws_eks_cluster" "this" {
  name     = var.name
  version  = var.kubernetes_version
  role_arn = aws_iam_role.cluster.arn

  # Core add-ons are managed explicitly below (pinned/compatible, ordered before nodes).
  bootstrap_self_managed_addons = false

  enabled_cluster_log_types = var.cluster_log_types

  vpc_config {
    subnet_ids              = aws_subnet.private[*].id
    security_group_ids      = [aws_security_group.cluster_api.id]
    endpoint_private_access = true
    endpoint_public_access  = false
  }

  # API-only authentication: access is granted through EKS access entries (no aws-auth ConfigMap).
  # The creator is not made admin; the external Terraform caller never needs Kubernetes access.
  access_config {
    authentication_mode                         = "API"
    bootstrap_cluster_creator_admin_permissions = false
  }

  depends_on = [
    aws_iam_role_policy_attachment.cluster,
    aws_cloudwatch_log_group.cluster,
  ]
}

# ---------------------------------------------------------------------------
# Access entries (who can use the Kubernetes API)
# ---------------------------------------------------------------------------

locals {
  # The admin instance deploys the application; named humans/roles can administer the cluster.
  # AmazonEKSClusterAdminPolicy is used because the application stack creates a namespace,
  # which is cluster-scoped. See README "Security decisions" for the narrower alternative.
  cluster_admin_principals = merge(
    { admin-instance = aws_iam_role.admin.arn },
    { for index, arn in var.cluster_admin_principal_arns : "admin-${index}" => arn }
  )
}

resource "aws_eks_access_entry" "admin" {
  for_each = local.cluster_admin_principals

  cluster_name  = aws_eks_cluster.this.name
  principal_arn = each.value
  type          = "STANDARD"
}

resource "aws_eks_access_policy_association" "admin" {
  for_each = local.cluster_admin_principals

  cluster_name  = aws_eks_cluster.this.name
  principal_arn = each.value
  policy_arn    = "arn:aws:eks::aws:cluster-access-policy/AmazonEKSClusterAdminPolicy"

  access_scope {
    type = "cluster"
  }

  depends_on = [aws_eks_access_entry.admin]
}

# ---------------------------------------------------------------------------
# EKS Pod Identity trust (shared by the VPC CNI and CloudWatch add-on roles)
# ---------------------------------------------------------------------------

data "aws_iam_policy_document" "pods_assume" {
  statement {
    actions = ["sts:AssumeRole", "sts:TagSession"]

    principals {
      type        = "Service"
      identifiers = ["pods.eks.amazonaws.com"]
    }
  }
}

# The VPC CNI manages ENIs and IPs, which is powerful. With Pod Identity only the aws-node service
# account gets these permissions, instead of every pod that can reach the node role through IMDS.
resource "aws_iam_role" "vpc_cni" {
  count = var.vpc_cni_pod_identity ? 1 : 0

  name               = "${var.name}-vpc-cni"
  assume_role_policy = data.aws_iam_policy_document.pods_assume.json
}

resource "aws_iam_role_policy_attachment" "vpc_cni" {
  count = var.vpc_cni_pod_identity ? 1 : 0

  role       = aws_iam_role.vpc_cni[0].name
  policy_arn = "arn:aws:iam::aws:policy/AmazonEKS_CNI_Policy"
}

# ---------------------------------------------------------------------------
# Core add-ons (versions default to what AWS publishes as compatible with kubernetes_version)
# ---------------------------------------------------------------------------

locals {
  addons_before_nodes = toset(["vpc-cni", "kube-proxy", "eks-pod-identity-agent"])
  addons_after_nodes  = toset(["coredns"])
}

data "aws_eks_addon_version" "core" {
  for_each = setunion(local.addons_before_nodes, local.addons_after_nodes)

  addon_name         = each.key
  kubernetes_version = var.kubernetes_version
  most_recent        = false # false returns the AWS default version for this Kubernetes version
}

resource "aws_eks_addon" "before_nodes" {
  for_each = local.addons_before_nodes

  cluster_name                = aws_eks_cluster.this.name
  addon_name                  = each.key
  addon_version               = lookup(var.addon_versions, each.key, data.aws_eks_addon_version.core[each.key].version)
  resolve_conflicts_on_create = "OVERWRITE"
  resolve_conflicts_on_update = "OVERWRITE"

  # Only vpc-cni gets a Pod Identity association (the agent add-on itself uses the node role, which
  # AmazonEKSWorkerNodePolicy allows to call eks-auth:AssumeRoleForPodIdentity).
  dynamic "pod_identity_association" {
    for_each = each.key == "vpc-cni" && var.vpc_cni_pod_identity ? [1] : []

    content {
      role_arn        = aws_iam_role.vpc_cni[0].arn
      service_account = "aws-node"
    }
  }

  # Add-on images come from AWS-owned ECR accounts, which the ECR/S3 endpoints can reach.
  depends_on = [aws_vpc_endpoint.interface, aws_vpc_endpoint.s3, aws_iam_role_policy_attachment.vpc_cni]
}

resource "aws_eks_addon" "after_nodes" {
  for_each = local.addons_after_nodes

  cluster_name                = aws_eks_cluster.this.name
  addon_name                  = each.key
  addon_version               = lookup(var.addon_versions, each.key, data.aws_eks_addon_version.core[each.key].version)
  resolve_conflicts_on_create = "OVERWRITE"
  resolve_conflicts_on_update = "OVERWRITE"

  depends_on = [aws_eks_node_group.main]
}

# ---------------------------------------------------------------------------
# Worker nodes
# ---------------------------------------------------------------------------

data "aws_iam_policy_document" "ec2_assume" {
  statement {
    actions = ["sts:AssumeRole"]

    principals {
      type        = "Service"
      identifiers = ["ec2.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "node" {
  name               = "${var.name}-node"
  assume_role_policy = data.aws_iam_policy_document.ec2_assume.json
}

# Minimal managed policies for a node: join the cluster and pull from ECR. The VPC CNI policy is
# only attached to the node role when the Pod Identity fallback is chosen (vpc_cni_pod_identity = false).
# SSM is intentionally NOT attached: workers are not administered through SSM.
resource "aws_iam_role_policy_attachment" "node" {
  for_each = toset(concat(
    [
      "arn:aws:iam::aws:policy/AmazonEKSWorkerNodePolicy",
      "arn:aws:iam::aws:policy/AmazonEC2ContainerRegistryPullOnly",
    ],
    var.vpc_cni_pod_identity ? [] : ["arn:aws:iam::aws:policy/AmazonEKS_CNI_Policy"],
  ))

  role       = aws_iam_role.node.name
  policy_arn = each.value
}

resource "aws_launch_template" "node" {
  name_prefix = "${var.name}-node-"

  # IMDSv2 only. Hop limit 1 keeps pods away from IMDS; 2 is used only when Container Insights
  # needs it (see local.node_imds_hop_limit in main.tf).
  metadata_options {
    http_endpoint               = "enabled"
    http_tokens                 = "required"
    http_put_response_hop_limit = local.node_imds_hop_limit
  }

  block_device_mappings {
    device_name = "/dev/xvda"

    ebs {
      volume_size           = var.node_disk_size_gb
      volume_type           = "gp3"
      encrypted             = true
      delete_on_termination = true
    }
  }

  tag_specifications {
    resource_type = "instance"
    tags          = { Name = "${var.name}-node" }
  }

  tag_specifications {
    resource_type = "volume"
    tags          = { Name = "${var.name}-node" }
  }
}

resource "aws_eks_node_group" "main" {
  cluster_name    = aws_eks_cluster.this.name
  node_group_name = "${var.name}-default"
  node_role_arn   = aws_iam_role.node.arn
  subnet_ids      = aws_subnet.private[*].id

  ami_type       = local.node_ami_type
  instance_types = local.node_instance_types

  scaling_config {
    desired_size = var.node_desired_size
    min_size     = var.node_min_size
    max_size     = var.node_max_size
  }

  update_config {
    max_unavailable = 1
  }

  launch_template {
    id      = aws_launch_template.node.id
    version = aws_launch_template.node.latest_version
  }

  depends_on = [
    aws_iam_role_policy_attachment.node,
    aws_eks_addon.before_nodes,
    aws_vpc_endpoint.interface,
    aws_vpc_endpoint.s3,
  ]
}
