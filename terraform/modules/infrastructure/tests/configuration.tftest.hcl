# Purpose: Offline checks of the infrastructure module's conditional logic (hop limit, endpoints,
#          node policies, Container Insights gating, VPC CNI identity) using a mocked AWS provider.
# Workflow: Local validation only: `terraform -chdir=terraform/modules/infrastructure test`.
#           Needs no AWS credentials and creates nothing; it does NOT prove runtime behaviour.
# Inputs: Variable overrides per run block below.
# Outputs: pass/fail per assertion.
# Used by: developers before changing modules/infrastructure.

mock_provider "aws" {
  mock_data "aws_availability_zones" {
    defaults = {
      names = ["eu-west-1a", "eu-west-1b", "eu-west-1c", "eu-west-1d"]
    }
  }
  mock_data "aws_region" {
    defaults = {
      region = "eu-west-1"
      name   = "eu-west-1"
    }
  }
  mock_data "aws_caller_identity" {
    defaults = {
      account_id = "111122223333"
    }
  }
  mock_data "aws_eks_addon_version" {
    defaults = {
      version = "v1.0.0-eksbuild.1"
    }
  }
  mock_data "aws_iam_policy_document" {
    defaults = {
      json = "{\"Version\":\"2012-10-17\",\"Statement\":[]}"
    }
  }
}

variables {
  state_bucket_name = "test-state-bucket"
}

run "defaults_are_basic_and_least_privilege" {
  command = plan

  assert {
    condition     = aws_launch_template.node.metadata_options[0].http_put_response_hop_limit == 1
    error_message = "Default node IMDS hop limit must be 1."
  }
  assert {
    condition     = aws_launch_template.node.metadata_options[0].http_tokens == "required"
    error_message = "IMDSv2 must be required on nodes."
  }
  assert {
    condition     = length(aws_eks_addon.cloudwatch) == 0
    error_message = "Container Insights add-on must be off by default."
  }
  assert {
    condition     = !contains(keys(aws_vpc_endpoint.interface), "logs") && length(aws_vpc_endpoint.interface) == 8
    error_message = "Default endpoints must be the 8 core interface endpoints (no logs)."
  }
  assert {
    condition     = length(aws_iam_role_policy_attachment.node) == 2 && !contains(keys(aws_iam_role_policy_attachment.node), "arn:aws:iam::aws:policy/AmazonEKS_CNI_Policy")
    error_message = "Node role must not carry the CNI policy when Pod Identity is used."
  }
  assert {
    condition     = length(aws_iam_role.vpc_cni) == 1 && length(aws_ecr_repository.mirrored) == 1
    error_message = "Expect a VPC CNI role and only the app image repository by default."
  }
  assert {
    condition = (
      length(aws_eks_addon.before_nodes["vpc-cni"].pod_identity_association) == 1 &&
      one(aws_eks_addon.before_nodes["vpc-cni"].pod_identity_association).service_account == "aws-node" &&
      length(aws_eks_addon.before_nodes["kube-proxy"].pod_identity_association) == 0
    )
    error_message = "Only vpc-cni (service account aws-node) should get a Pod Identity association."
  }
  assert {
    condition     = aws_eks_cluster.this.vpc_config[0].endpoint_public_access == false && aws_eks_cluster.this.vpc_config[0].endpoint_private_access == true
    error_message = "Cluster endpoint must be private only."
  }
}

run "container_insights_opt_in" {
  command = plan

  variables {
    enable_container_insights = true
  }

  assert {
    condition     = aws_launch_template.node.metadata_options[0].http_put_response_hop_limit == 2
    error_message = "Hop limit 2 is the documented exception when Container Insights is enabled."
  }
  assert {
    condition     = contains(keys(aws_vpc_endpoint.interface), "logs") && length(aws_vpc_endpoint.interface) == 9
    error_message = "logs endpoint must exist when Container Insights is enabled."
  }
  assert {
    condition     = length(aws_eks_addon.cloudwatch) == 1 && length(aws_ecr_repository.mirrored) == 4
    error_message = "Add-on and the 4 mirrored image repositories expected when enabled."
  }
}

run "explicit_hop_limit_wins" {
  command = plan

  variables {
    enable_container_insights = true
    node_imds_hop_limit       = 1
  }

  assert {
    condition     = aws_launch_template.node.metadata_options[0].http_put_response_hop_limit == 1
    error_message = "An explicit node_imds_hop_limit must override the default."
  }
}

run "vpc_cni_node_role_fallback" {
  command = plan

  variables {
    vpc_cni_pod_identity = false
  }

  assert {
    condition = (
      contains(keys(aws_iam_role_policy_attachment.node), "arn:aws:iam::aws:policy/AmazonEKS_CNI_Policy") &&
      length(aws_iam_role.vpc_cni) == 0 &&
      length(aws_eks_addon.before_nodes["vpc-cni"].pod_identity_association) == 0
    )
    error_message = "Fallback must attach the CNI policy to the node role and drop the Pod Identity role."
  }
}
