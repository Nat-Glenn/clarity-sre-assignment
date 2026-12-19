#!/usr/bin/env bash
# Purpose: One-command, repeatable end-to-end deployment of the isolated EKS environment and the
#          hello-world application. No interactive SSH/SSM session is ever used.
# Workflow: Runs on an internet-connected operator machine with AWS credentials. Steps:
#   1  bootstrap the S3 state bucket            (bootstrap-state.sh)
#   2  create/update ONLY the ECR repositories, then refresh outputs so the image manifest is current
#   3  mirror container images into private ECR (mirror-image.sh)
#   4  [opt-in Container Insights only] read-only add-on compatibility preflight
#   5  provision the full infrastructure        (VPC, endpoints, EKS, nodes, admin host, add-ons)
#   6  wait for cluster, node group, admin instance and SSM registration
#   7  build and upload the offline bundle      (prepare-bundle.sh)
#   8  apply the application Terraform on the admin host via SSM Run Command
#   9  verify the application via SSM Run Command
# Inputs (environment): AWS credentials, AWS_REGION, optional NAME / STATE_BUCKET / SSM_TIMEOUT_SECONDS,
#   optional terraform/infrastructure/terraform.tfvars and terraform/application/terraform.tfvars.
# Outputs: Progress on stderr; non-zero exit and the remote stdout/stderr if any step fails.
# Used by: operators (see terraform/README.md). Safe to re-run: every step is idempotent.
#
# Why images are mirrored BEFORE the full apply: add-ons and workloads reference images in private
# ECR by tag. If Terraform created or updated them first (for example after an image version bump on
# a re-run), they would point at tags that do not exist yet and hang until the add-on times out.
# Step 2 uses -target on purpose: it is the one place where a prerequisite must exist before the
# rest of the stack is planned. Everything else is a normal, untargeted apply.

# shellcheck source=common.sh
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"

require_cmd aws terraform docker curl tar unzip
resolve_context
log "Deploying '${NAME}' to account ${ACCOUNT_ID}, region ${REGION} (state bucket: ${STATE_BUCKET})"

# Read-only check, only for the opt-in Container Insights add-on. Compatibility between the add-on
# version AWS selects, its configuration schema and the mirrored images cannot be assumed.
check_container_insights_addon() {
  local k8s_version addon_version schema key
  k8s_version="$(infra_output kubernetes_version)"
  # shellcheck disable=SC2016 # the backticks are JMESPath literals, not shell command substitution
  addon_version="$(aws eks describe-addon-versions --addon-name amazon-cloudwatch-observability \
    --kubernetes-version "${k8s_version}" \
    --query 'addons[0].addonVersions[?compatibilities[?defaultVersion==`true`]].addonVersion | [0]' --output text)"
  [[ -n "${addon_version}" && "${addon_version}" != "None" ]] ||
    die "amazon-cloudwatch-observability has no default version for Kubernetes ${k8s_version}; disable enable_container_insights"

  schema="$(aws eks describe-addon-configuration --addon-name amazon-cloudwatch-observability \
    --addon-version "${addon_version}" --query configurationSchema --output text)"
  for key in repositoryDomainMap containerLogs manager agent; do
    [[ "${schema}" == *"${key}"* ]] ||
      die "add-on ${addon_version} configuration schema has no '${key}': the image overrides in observability.tf do not apply. Disable enable_container_insights or update the overrides."
  done
  log "Container Insights add-on ${addon_version}: schema accepts the image override keys."

  # These components appear in recent chart versions and pull from registries this stack does not mirror.
  for key in kubeStateMetrics nodeExporter; do
    if [[ "${schema}" == *"${key}"* ]]; then
      log "WARNING: add-on ${addon_version} includes '${key}', whose image is NOT mirrored. Its pods may stay in ImagePullBackOff in the isolated VPC."
    fi
  done
}

log "Step 1/9: bootstrap Terraform state bucket"
"${SCRIPTS_DIR}/bootstrap-state.sh" >/dev/null

log "Step 2/9: create ECR repositories and refresh the image manifest"
infra_init
infra_apply \
  -target=module.infrastructure.aws_ecr_repository.mirrored \
  -target=module.infrastructure.aws_ecr_lifecycle_policy.mirrored
infra_refresh_outputs
ARCHITECTURE="$(infra_output architecture)"
export ARCHITECTURE

log "Step 3/9: mirror container images (architecture: ${ARCHITECTURE})"
"${SCRIPTS_DIR}/mirror-image.sh"

if [[ "$(infra_output container_insights_enabled)" == "true" ]]; then
  log "Step 4/9: Container Insights add-on preflight"
  check_container_insights_addon
else
  log "Step 4/9: skipped (Container Insights is opt-in and disabled)"
fi

log "Step 5/9: provision infrastructure"
infra_apply

CLUSTER_NAME="$(infra_output cluster_name)"
NODE_GROUP="$(infra_output node_group_name)"
ADMIN_INSTANCE_ID="$(infra_output admin_instance_id)"
ARTIFACT_BUCKET="$(infra_output artifact_bucket_name)"

log "Step 6/9: wait for cluster, nodes and admin instance"
aws eks wait cluster-active --name "${CLUSTER_NAME}"
aws eks wait nodegroup-active --cluster-name "${CLUSTER_NAME}" --nodegroup-name "${NODE_GROUP}"
aws ec2 wait instance-status-ok --instance-ids "${ADMIN_INSTANCE_ID}"
wait_for_ssm_online "${ADMIN_INSTANCE_ID}"

log "Step 7/9: build and upload offline bundle"
"${SCRIPTS_DIR}/prepare-bundle.sh"

log "Step 8/9: apply application Terraform on the admin host"
ssm_run "${ADMIN_INSTANCE_ID}" "clarity: terraform apply (application)" "$(remote_command apply)" "${ARTIFACT_BUCKET}"

log "Step 9/9: verify application"
ssm_run "${ADMIN_INSTANCE_ID}" "clarity: verify (application)" "$(remote_command verify)" "${ARTIFACT_BUCKET}"

log "Deployment complete and verified from the admin host. Nothing is exposed outside the VPC."
