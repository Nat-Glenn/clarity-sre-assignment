# Purpose: Fully private network: a VPC with private subnets and a route table that has no
#          internet route. No Internet Gateway, NAT Gateway, public subnet or public IP exists.
# Workflow: Infrastructure stack (foundation for everything else).
# Inputs: vpc_cidr, availability_zone_count, private_subnet_cidrs.
# Outputs: VPC, subnets and route table consumed by endpoints.tf, eks.tf and admin.tf.
# Used by: Every other file in this module.

resource "aws_vpc" "main" {
  cidr_block = var.vpc_cidr

  # Both are required for interface endpoint private DNS and for EKS private endpoint resolution.
  enable_dns_support   = true
  enable_dns_hostnames = true

  tags = { Name = "${var.name}-vpc" }

  lifecycle {
    precondition {
      condition     = length(var.private_subnet_cidrs) == 0 || length(var.private_subnet_cidrs) == var.availability_zone_count
      error_message = "private_subnet_cidrs must be empty or contain exactly availability_zone_count entries."
    }
  }
}

# The default security group is emptied so nothing can accidentally rely on it.
resource "aws_default_security_group" "default" {
  vpc_id = aws_vpc.main.id

  tags = { Name = "${var.name}-default-unused" }
}

resource "aws_subnet" "private" {
  count = var.availability_zone_count

  vpc_id                  = aws_vpc.main.id
  availability_zone       = local.availability_zones[count.index]
  cidr_block              = local.private_subnet_cidrs[count.index]
  map_public_ip_on_launch = false

  tags = {
    Name                              = "${var.name}-private-${local.availability_zones[count.index]}"
    "kubernetes.io/role/internal-elb" = "1"
  }
}

# A single route table is enough: the only routes are the implicit local route and the
# prefix-list route that the S3 gateway endpoint adds automatically.
resource "aws_route_table" "private" {
  vpc_id = aws_vpc.main.id

  tags = { Name = "${var.name}-private" }
}

resource "aws_route_table_association" "private" {
  count = var.availability_zone_count

  subnet_id      = aws_subnet.private[count.index].id
  route_table_id = aws_route_table.private.id
}
