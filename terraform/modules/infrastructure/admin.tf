# Purpose: A small private EC2 "admin" instance inside the VPC. It is the only place that can
#          reach the private EKS API, so it runs the application Terraform. Reached through
#          SSM Run Command only: no public IP, no inbound rules, no SSH.
# Workflow: Infrastructure stack; used by scripts/deploy.sh and destroy.sh via SSM.
# Inputs: Network/endpoints, artifact and state bucket names, cluster ARN.
# Outputs: Instance id and role (consumed by eks.tf access entries and outputs.tf).
# Used by: eks.tf (access entry), endpoints.tf (via SG references), scripts via outputs.
#
# The instance needs no internet: Amazon Linux 2023 already ships the AWS CLI and SSM Agent,
# and Terraform, kubectl and provider packages arrive through the private S3 artifact bucket.

data "aws_ssm_parameter" "al2023_ami" {
  count = var.admin_ami_id == null ? 1 : 0

  name = "/aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-${local.admin_ami_arch}"
}

# ---------------------------------------------------------------------------
# IAM
# ---------------------------------------------------------------------------

resource "aws_iam_role" "admin" {
  name               = "${var.name}-admin"
  assume_role_policy = data.aws_iam_policy_document.ec2_assume.json
}

resource "aws_iam_instance_profile" "admin" {
  name = "${var.name}-admin"
  role = aws_iam_role.admin.name
}

# Registers the instance with Systems Manager and enables Run Command.
resource "aws_iam_role_policy_attachment" "admin_ssm" {
  role       = aws_iam_role.admin.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

data "aws_iam_policy_document" "admin" {
  statement {
    sid       = "ReadDeploymentBundles"
    actions   = ["s3:GetObject"]
    resources = ["${aws_s3_bucket.artifacts.arn}/bundles/*"]
  }

  # SSM Agent uploads full Run Command output here (the API only returns 24 KB).
  statement {
    sid = "WriteRunCommandOutput"
    actions = [
      "s3:PutObject",
      "s3:AbortMultipartUpload",
      "s3:ListMultipartUploadParts",
    ]
    resources = ["${aws_s3_bucket.artifacts.arn}/ssm-output/*"]
  }

  statement {
    sid       = "InspectArtifactBucket"
    actions   = ["s3:GetEncryptionConfiguration", "s3:ListBucketMultipartUploads", "s3:GetBucketLocation"]
    resources = [aws_s3_bucket.artifacts.arn]
  }

  # The admin host can only touch the APPLICATION state (and its lock file), never the
  # infrastructure state. Infrastructure outputs reach it as a tfvars file in the bundle.
  statement {
    sid     = "ApplicationStateObjects"
    actions = ["s3:GetObject", "s3:PutObject", "s3:DeleteObject"]
    resources = [
      "arn:aws:s3:::${var.state_bucket_name}/application/*",
    ]
  }

  statement {
    sid       = "ApplicationStateList"
    actions   = ["s3:ListBucket"]
    resources = ["arn:aws:s3:::${var.state_bucket_name}"]

    condition {
      test     = "StringLike"
      variable = "s3:prefix"
      values   = ["application/*", "env:/*"]
    }
  }

  # SSM Agent downloads documents/updates from AWS-managed buckets; with a VPC endpoint these
  # must be allowed explicitly on the instance profile (AWS Systems Manager docs).
  statement {
    sid       = "SsmAgentManagedBuckets"
    actions   = ["s3:GetObject"]
    resources = local.ssm_managed_bucket_object_arns
  }

  statement {
    sid       = "DescribeCluster"
    actions   = ["eks:DescribeCluster"]
    resources = [aws_eks_cluster.this.arn]
  }
}

resource "aws_iam_role_policy" "admin" {
  name   = "deployment-access"
  role   = aws_iam_role.admin.id
  policy = data.aws_iam_policy_document.admin.json
}

# ---------------------------------------------------------------------------
# Network access
# ---------------------------------------------------------------------------

resource "aws_security_group" "admin" {
  name_prefix = "${var.name}-admin-"
  description = "Admin instance: no inbound, HTTPS outbound inside the VPC and to S3 only"
  vpc_id      = aws_vpc.main.id

  tags = { Name = "${var.name}-admin" }

  lifecycle {
    create_before_destroy = true
  }
}

# Interface endpoints and the EKS API endpoint ENIs are inside the VPC.
resource "aws_vpc_security_group_egress_rule" "admin_vpc_https" {
  security_group_id = aws_security_group.admin.id
  description       = "HTTPS to VPC endpoints and the private EKS API"
  cidr_ipv4         = aws_vpc.main.cidr_block
  ip_protocol       = "tcp"
  from_port         = 443
  to_port           = 443
}

# Gateway endpoints are reached via the S3 managed prefix list, not a VPC CIDR.
resource "aws_vpc_security_group_egress_rule" "admin_s3_https" {
  security_group_id = aws_security_group.admin.id
  description       = "HTTPS to S3 through the gateway endpoint"
  prefix_list_id    = aws_vpc_endpoint.s3.prefix_list_id
  ip_protocol       = "tcp"
  from_port         = 443
  to_port           = 443
}

resource "aws_vpc_security_group_ingress_rule" "cluster_api_from_admin" {
  security_group_id            = aws_security_group.cluster_api.id
  description                  = "Kubernetes API from the admin instance"
  referenced_security_group_id = aws_security_group.admin.id
  ip_protocol                  = "tcp"
  from_port                    = 443
  to_port                      = 443
}

# ---------------------------------------------------------------------------
# Instance
# ---------------------------------------------------------------------------

resource "aws_instance" "admin" {
  ami                         = var.admin_ami_id != null ? var.admin_ami_id : data.aws_ssm_parameter.al2023_ami[0].value
  instance_type               = local.admin_instance_type
  subnet_id                   = aws_subnet.private[0].id
  vpc_security_group_ids      = [aws_security_group.admin.id]
  iam_instance_profile        = aws_iam_instance_profile.admin.name
  associate_public_ip_address = false

  metadata_options {
    http_endpoint               = "enabled"
    http_tokens                 = "required" # IMDSv2 only
    http_put_response_hop_limit = 1
  }

  root_block_device {
    volume_size = var.admin_root_volume_gb
    volume_type = "gp3"
    encrypted   = true
  }

  tags = { Name = "${var.name}-admin" }

  # SSM registration needs ssm/ssmmessages endpoints; create them first so the agent registers on first boot.
  depends_on = [
    aws_vpc_endpoint.interface,
    aws_iam_role_policy_attachment.admin_ssm,
  ]

  lifecycle {
    # "Latest AL2023" moves over time; never replace a working admin host because of a new AMI.
    ignore_changes = [ami]
  }
}
