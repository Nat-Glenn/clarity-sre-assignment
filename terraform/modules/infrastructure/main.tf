# Purpose: Shared data sources and derived values (locals) for the infrastructure module.
# Workflow: Infrastructure stack. Other files in this module read these locals.
# Inputs: Module variables and the caller's AWS account/region.
# Outputs: None; locals only.
# Used by: network.tf, endpoints.tf, eks.tf, admin.tf, ecr.tf, storage.tf, observability.tf.
#
# Module layout:
#   network.tf        VPC, private subnets, route table (no IGW/NAT/public subnets)
#   endpoints.tf      VPC endpoints that make the VPC work without internet
#   ecr.tf            Private ECR repositories for mirrored images
#   storage.tf        Private S3 bucket for deployment artifacts
#   eks.tf            EKS cluster, node group, access entries, core add-ons
#   admin.tf          SSM-managed private admin instance
#   observability.tf  Control plane logs and the Container Insights add-on

data "aws_caller_identity" "current" {}
data "aws_region" "current" {}

data "aws_availability_zones" "available" {
  state = "available"

  # Skip Local Zones and Wavelength zones, which do not support EKS node groups.
  filter {
    name   = "opt-in-status"
    values = ["opt-in-not-required"]
  }
}

locals {
  region     = data.aws_region.current.region
  account_id = data.aws_caller_identity.current.account_id

  availability_zones = slice(data.aws_availability_zones.available.names, 0, var.availability_zone_count)

  # Default: one /24 per AZ carved from the VPC CIDR. Override via private_subnet_cidrs.
  private_subnet_cidrs = length(var.private_subnet_cidrs) > 0 ? var.private_subnet_cidrs : [
    for index in range(var.availability_zone_count) : cidrsubnet(var.vpc_cidr, 8, index)
  ]

  # One architecture knob drives AMI type, instance sizes and binary downloads.
  node_ami_type       = var.architecture == "arm64" ? "AL2023_ARM_64_STANDARD" : "AL2023_x86_64_STANDARD"
  node_instance_types = var.node_instance_types != null ? var.node_instance_types : [var.architecture == "arm64" ? "t4g.medium" : "t3.medium"]
  admin_instance_type = var.admin_instance_type != null ? var.admin_instance_type : (var.architecture == "arm64" ? "t4g.small" : "t3.small")
  admin_ami_arch      = var.architecture == "arm64" ? "arm64" : "x86_64"

  # IMDS hop limit for nodes. 1 stops pods (which are one network hop further away) from reaching the
  # node role's credentials. The only known exception is Container Insights: Fluent Bit pods are not
  # host-networked and call IMDSv2 (its `aws` filter), so that opt-in feature needs 2.
  node_imds_hop_limit = coalesce(var.node_imds_hop_limit, var.enable_container_insights ? 2 : 1)

  # ECR registry host, e.g. 111122223333.dkr.ecr.eu-west-1.amazonaws.com
  ecr_registry = "${local.account_id}.dkr.ecr.${local.region}.amazonaws.com"

  # Images to mirror. CloudWatch images are only needed when Container Insights is enabled.
  # The ECR tag is architecture-qualified (e.g. 1.30.6-amd64) so that, with immutable tags,
  # switching `architecture` can never silently reuse an image built for the other CPU.
  mirrored_images = {
    for key, image in var.mirrored_images : key => merge(image, { target_tag = "${image.tag}-${var.architecture}" })
    if key == "hello-nginx" || var.enable_container_insights
  }

  artifact_bucket_name = "${var.name}-artifacts-${local.account_id}-${local.region}"
}
