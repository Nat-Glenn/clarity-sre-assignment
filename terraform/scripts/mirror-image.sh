#!/usr/bin/env bash
# Purpose: Copy public container images into the private ECR repositories so isolated EKS nodes
#          can pull them through the ECR and S3 VPC endpoints. A fully isolated VPC cannot reach
#          internet registries, so this must run on an internet-connected machine.
# Workflow: Step 4 of deploy.sh (after the ECR repositories exist, before the application and the
#           CloudWatch add-on need the images).
# Inputs:
#   $1               Manifest file, one image per line: <source image> <ecr repository> <source tag> <ecr tag>
#                    (default: `terraform output image_mirror_manifest` of the infrastructure stack)
#   ARCHITECTURE     amd64 (default) or arm64. Must match the node/admin architecture; deploy.sh
#                    takes it from the infrastructure outputs.
#   AWS_REGION, NAME See common.sh
# Outputs: Prints one digest-pinned reference per image (<registry>/<repo>@sha256:...) on stdout and
#          writes "<repo><TAB><reference>" lines to terraform/.generated/mirrored-images.txt.
# Used by: scripts/deploy.sh (can also be run by hand; safe to re-run).
#
# Behaviour notes:
#  - Pulls with --platform linux/${ARCHITECTURE} and verifies the pulled image's architecture.
#  - ECR tags are immutable: an existing tag is never overwritten; its digest is reused.
#  - The tag is architecture-qualified by Terraform (e.g. 1.30.6-amd64); never `latest`.
#  - Requires Docker (or a compatible CLI) running locally.

# shellcheck source=common.sh
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"

require_cmd aws docker
resolve_context

ARCHITECTURE="${ARCHITECTURE:-amd64}"
case "${ARCHITECTURE}" in
  amd64 | arm64) ;;
  *) die "ARCHITECTURE must be amd64 or arm64 (got: ${ARCHITECTURE})" ;;
esac

manifest="${1:-}"
if [[ -z "${manifest}" ]]; then
  manifest="${GENERATED_DIR}/image-manifest.txt"
  infra_init >/dev/null
  infra_output image_mirror_manifest >"${manifest}"
fi
[[ -s "${manifest}" ]] || die "manifest is empty or missing: ${manifest}"

registry="${ACCOUNT_ID}.dkr.ecr.${REGION}.amazonaws.com"
result_file="${GENERATED_DIR}/mirrored-images.txt"
: >"${result_file}"

log "Authenticating Docker to ${registry}..."
aws ecr get-login-password --region "${REGION}" |
  docker login --username AWS --password-stdin "${registry}" >/dev/null

ecr_digest() {
  aws ecr describe-images --repository-name "$1" --image-ids "imageTag=$2" \
    --query 'imageDetails[0].imageDigest' --output text 2>/dev/null || true
}

# `|| [[ -n ... ]]` keeps the last line when the manifest has no trailing newline (terraform output -raw).
while read -r source_image repo source_tag target_tag || [[ -n "${source_image:-}" ]]; do
  [[ -n "${source_image}" ]] || continue
  [[ "${source_tag}" != "latest" && "${target_tag}" != "latest" ]] || die "refusing to mirror the 'latest' tag (${source_image})"

  digest="$(ecr_digest "${repo}" "${target_tag}")"
  if [[ "${digest}" == sha256:* ]]; then
    log "${repo}:${target_tag} already in ECR (immutable tag); reusing ${digest}"
  else
    log "Pulling ${source_image}:${source_tag} for linux/${ARCHITECTURE}..."
    docker pull --platform "linux/${ARCHITECTURE}" "${source_image}:${source_tag}" >/dev/null

    pulled_arch="$(docker image inspect --format '{{.Architecture}}' "${source_image}:${source_tag}")"
    [[ "${pulled_arch}" == "${ARCHITECTURE}" ]] ||
      die "architecture mismatch for ${source_image}:${source_tag}: got ${pulled_arch}, nodes need ${ARCHITECTURE}"

    docker tag "${source_image}:${source_tag}" "${registry}/${repo}:${target_tag}"
    log "Pushing ${registry}/${repo}:${target_tag}..."
    docker push "${registry}/${repo}:${target_tag}" >/dev/null

    digest="$(ecr_digest "${repo}" "${target_tag}")"
    [[ "${digest}" == sha256:* ]] || die "could not read digest of ${repo}:${target_tag} after push"
  fi

  reference="${registry}/${repo}@${digest}"
  printf '%s\t%s\n' "${repo}" "${reference}" >>"${result_file}"
  printf '%s\n' "${reference}"
done <"${manifest}"

log "Mirrored image references written to ${result_file}"
