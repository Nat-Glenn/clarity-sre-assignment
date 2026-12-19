#!/usr/bin/env bash
# Purpose: Tear down the environment in the correct order: application first (through the admin
#          host, because the cluster API is private), then infrastructure, while keeping the
#          Terraform state bucket unless explicitly asked to delete it.
# Workflow: Runs on an internet-connected operator machine with AWS credentials.
#   1  destroy the application via SSM Run Command (needs the admin host and its bundle)
#   2  destroy the infrastructure (ECR repositories and the artifact bucket are force-deleted
#      by Terraform because force_delete_storage defaults to true)
#   3  remove Container Insights log groups that the CloudWatch agent created outside Terraform
#   4  optionally delete the state bucket and all its versions (--delete-state)
# The application destroy needs a reachable API and the admin host, but NOT healthy worker nodes
# (remote-run.sh only waits for the API on destroy). Pods stuck on a failed node can still delay
# namespace deletion; see the README "Destroy" section.
# Usage: destroy.sh [--yes] [--skip-app] [--delete-state]
#   --yes           do not prompt for confirmation
#   --skip-app      skip step 1 (only if the application state is already empty or the cluster is gone)
#   --delete-state  also delete the state bucket (irreversible; default is to retain it)
# Inputs (environment): same as deploy.sh.
# Outputs: Progress on stderr; non-zero exit on the first failure (nothing later is attempted).
# Used by: operators (see terraform/README.md). Re-running after a partial failure is safe.

# shellcheck source=common.sh
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"

assume_yes=false
skip_app=false
delete_state=false
for arg in "$@"; do
  case "${arg}" in
    --yes) assume_yes=true ;;
    --skip-app) skip_app=true ;;
    --delete-state) delete_state=true ;;
    *) die "unknown argument: ${arg} (usage: destroy.sh [--yes] [--skip-app] [--delete-state])" ;;
  esac
done

require_cmd aws terraform
resolve_context

aws s3api head-bucket --bucket "${STATE_BUCKET}" 2>/dev/null ||
  die "state bucket ${STATE_BUCKET} not found; nothing to destroy (or wrong NAME/AWS_REGION)"

if [[ "${assume_yes}" != true ]]; then
  log "This will DESTROY '${NAME}' in account ${ACCOUNT_ID}, region ${REGION}."
  [[ "${delete_state}" == true ]] && log "It will also PERMANENTLY DELETE the state bucket ${STATE_BUCKET}."
  read -r -p "Type the cluster name (${NAME}) to continue: " answer
  [[ "${answer}" == "${NAME}" ]] || die "confirmation did not match; aborting"
fi

infra_init

if [[ "${skip_app}" != true ]]; then
  log "Step 1/4: destroy application via the admin host"
  ADMIN_INSTANCE_ID="$(infra_output admin_instance_id)"
  ARTIFACT_BUCKET="$(infra_output artifact_bucket_name)"

  # The application state lives in S3 and the private cluster API is only reachable from the admin
  # host, so if that host is unreachable we stop rather than strand the application resources.
  wait_for_ssm_online "${ADMIN_INSTANCE_ID}"

  # Reuse the deployed bundle if it is still in S3; otherwise rebuild it from the current checkout.
  bundle_available=false
  if [[ -f "${GENERATED_DIR}/bundle.env" ]]; then
    bundle_uri="$(sed -n 's/^BUNDLE_S3_URI=//p' "${GENERATED_DIR}/bundle.env")"
    bundle_key="${bundle_uri#s3://"${ARTIFACT_BUCKET}"/}"
    if aws s3api head-object --bucket "${ARTIFACT_BUCKET}" --key "${bundle_key}" >/dev/null 2>&1; then
      bundle_available=true
    fi
  fi
  if [[ "${bundle_available}" != true ]]; then
    "${SCRIPTS_DIR}/prepare-bundle.sh"
  fi
  ssm_run "${ADMIN_INSTANCE_ID}" "clarity: terraform destroy (application)" "$(remote_command destroy)" "${ARTIFACT_BUCKET}"
else
  log "Step 1/4: skipped application destroy (--skip-app)"
fi

log "Step 2/4: destroy infrastructure"
infra_tf destroy -input=false -auto-approve -lock-timeout=5m "${INFRA_VAR_ARGS[@]}"

log "Step 3/4: remove Container Insights log groups created by the CloudWatch agent"
# These are created by the agent at runtime, so Terraform does not own them and would leave them behind.
log_groups="$(aws logs describe-log-groups --log-group-name-prefix "/aws/containerinsights/${NAME}/" \
  --query 'logGroups[].logGroupName' --output text)"
for group in ${log_groups}; do
  log "Deleting log group ${group}"
  aws logs delete-log-group --log-group-name "${group}"
done

if [[ "${delete_state}" == true ]]; then
  log "Step 4/4: delete state bucket ${STATE_BUCKET} (all versions)"
  # Versioned bucket: every object version and delete marker must be removed before the bucket.
  while :; do
    batch="$(aws s3api list-object-versions --bucket "${STATE_BUCKET}" --max-items 500 \
      --query '{Objects: [Versions, DeleteMarkers][][].{Key: Key, VersionId: VersionId}}' --output json)"
    [[ "${batch}" != *'"Objects": null'* && "${batch}" != *'"Objects": []'* ]] || break
    result="$(aws s3api delete-objects --bucket "${STATE_BUCKET}" --delete "${batch}")"
    [[ "${result}" != *'"Errors"'* ]] || die "S3 refused to delete some state objects: ${result}"
  done
  aws s3api delete-bucket --bucket "${STATE_BUCKET}"
else
  log "Step 4/4: state bucket ${STATE_BUCKET} retained (use --delete-state to remove it)"
fi

log "Destroy complete."
