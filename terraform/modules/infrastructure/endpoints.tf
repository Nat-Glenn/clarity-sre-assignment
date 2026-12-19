# Purpose: VPC endpoints that let nodes, pods and the admin instance work with no internet path.
# Workflow: Infrastructure stack. Nodes and the admin host depend on these to bootstrap.
# Inputs: VPC, subnets and route table from network.tf; bucket names for the S3 policy.
# Outputs: Endpoints only (security group is exported for reference).
# Used by: eks.tf and admin.tf (via depends_on).
#
# Endpoint evaluation (why each exists):
#   ecr.api, ecr.dkr  Pull private images; also AWS-published add-on images (vpc-cni, coredns, ...).
#   s3 (gateway)      ECR image layers live in S3; also Terraform state and deployment artifacts.
#   ec2               EKS-optimised AMI sets the node DNS name via EC2 APIs; VPC CNI manages ENIs.
#   eks               Node bootstrap (nodeadm) and `aws eks` calls from the admin host.
#   eks-auth          EKS Pod Identity: the agent on every node fetches pod credentials here
#                     (VPC CNI and, when enabled, the CloudWatch add-on).
#   sts               Backend/identity calls (GetCallerIdentity) from Terraform and the AWS CLI.
#   logs              Only when enable_container_insights: the agent and Fluent Bit write to
#                     CloudWatch Logs. Not needed for EKS control plane logs.
#   ssm, ssmmessages  SSM Agent registration and Run Command (admin host). SSM Agent >= 3.3.40
#                     uses ssmmessages instead of ec2messages, so ec2messages is not created.
# Deliberately NOT created:
#   monitoring        Container Insights ships metrics as embedded-metric-format log events through
#                     `logs`, so PutMetricData is not required. Add it if you later push custom metrics.
#   oidc-eks          Only needed for IRSA; this stack uses Pod Identity instead.
#   kms, ecs, etc.    ECR encrypts server-side; nothing in this stack calls them.

locals {
  interface_endpoint_services = toset(concat(
    [
      "ecr.api",
      "ecr.dkr",
      "ec2",
      "eks",
      "eks-auth",
      "sts",
      "ssm",
      "ssmmessages",
    ],
    # Control plane logs are written by EKS itself, so only the opt-in Container Insights agents need this.
    var.enable_container_insights ? ["logs"] : [],
  ))

  # Buckets that AWS itself uses for ECR layers and SSM Agent. Gateway endpoint policies are
  # deny-by-default for anything not listed, so these must be explicit (per AWS docs). Patch
  # Manager buckets are omitted because this stack does not use patching.
  ecr_layer_bucket_object_arn = "arn:aws:s3:::prod-${local.region}-starport-layer-bucket/*"
  ssm_managed_bucket_object_arns = [
    "arn:aws:s3:::amazon-ssm-${local.region}/*",
    "arn:aws:s3:::aws-ssm-${local.region}/*",
    "arn:aws:s3:::${local.region}-birdwatcher-prod/*",
  ]
}

resource "aws_security_group" "endpoints" {
  name_prefix = "${var.name}-vpce-"
  description = "HTTPS from inside the VPC to interface endpoints"
  vpc_id      = aws_vpc.main.id

  tags = { Name = "${var.name}-vpce" }

  lifecycle {
    create_before_destroy = true
  }
}

# Nodes and the admin host live in this VPC, so the VPC CIDR is the tightest practical source
# (the EKS-created cluster security group is not known until after the cluster exists).
resource "aws_vpc_security_group_ingress_rule" "endpoints_https" {
  security_group_id = aws_security_group.endpoints.id
  description       = "HTTPS from the VPC"
  cidr_ipv4         = aws_vpc.main.cidr_block
  ip_protocol       = "tcp"
  from_port         = 443
  to_port           = 443
}

resource "aws_vpc_endpoint" "interface" {
  for_each = local.interface_endpoint_services

  vpc_id              = aws_vpc.main.id
  service_name        = "com.amazonaws.${local.region}.${each.key}"
  vpc_endpoint_type   = "Interface"
  subnet_ids          = aws_subnet.private[*].id
  security_group_ids  = [aws_security_group.endpoints.id]
  private_dns_enabled = true

  tags = { Name = "${var.name}-${each.key}" }
}

# Least-privilege gateway policy: only our buckets plus the AWS-managed buckets listed above.
# The default policy would allow any bucket in any account through this VPC.
data "aws_iam_policy_document" "s3_endpoint" {
  statement {
    sid       = "AwsManagedBucketsReadOnly"
    effect    = "Allow"
    actions   = ["s3:GetObject"]
    resources = concat([local.ecr_layer_bucket_object_arn], local.ssm_managed_bucket_object_arns)

    principals {
      type        = "*"
      identifiers = ["*"]
    }
  }

  statement {
    sid    = "OwnBucketsObjects"
    effect = "Allow"
    actions = [
      "s3:GetObject",
      "s3:PutObject",
      "s3:DeleteObject",
      "s3:AbortMultipartUpload",
      "s3:ListMultipartUploadParts",
    ]
    resources = [
      "${aws_s3_bucket.artifacts.arn}/*",
      "arn:aws:s3:::${var.state_bucket_name}/*",
    ]

    principals {
      type        = "*"
      identifiers = ["*"]
    }
  }

  statement {
    sid    = "OwnBucketsList"
    effect = "Allow"
    actions = [
      "s3:ListBucket",
      "s3:GetBucketLocation",
      "s3:GetEncryptionConfiguration", # SSM Agent checks encryption before uploading command output
      "s3:ListBucketMultipartUploads",
    ]
    resources = [aws_s3_bucket.artifacts.arn, "arn:aws:s3:::${var.state_bucket_name}"]

    principals {
      type        = "*"
      identifiers = ["*"]
    }
  }
}

resource "aws_vpc_endpoint" "s3" {
  vpc_id            = aws_vpc.main.id
  service_name      = "com.amazonaws.${local.region}.s3"
  vpc_endpoint_type = "Gateway"
  route_table_ids   = [aws_route_table.private.id]
  policy            = data.aws_iam_policy_document.s3_endpoint.json

  tags = { Name = "${var.name}-s3" }
}
