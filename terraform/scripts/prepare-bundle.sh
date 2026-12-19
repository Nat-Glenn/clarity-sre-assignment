#!/usr/bin/env bash
# Purpose: Build and upload the offline deployment bundle that lets the isolated admin instance
#          run the application Terraform without any internet access.
# Workflow: Step 5 of deploy.sh (and reused by destroy.sh). Needs internet (downloads tools and
#           provider packages) plus AWS credentials (reads infrastructure outputs, uploads to S3).
# Inputs:
#   Infrastructure stack outputs (cluster endpoint/CA, buckets, architecture, admin instance).
#   terraform/.generated/mirrored-images.txt  from mirror-image.sh (digest-pinned app image).
#   terraform/application/terraform.tfvars    optional overrides (copied if present).
#   TERRAFORM_VERSION (default 1.15.8), KUBECTL_VERSION (default v1.36.8; keep within one minor
#   version of the cluster).
# Outputs: s3://<artifact bucket>/bundles/<sha256>/bundle.tgz and terraform/.generated/bundle.env
#          (BUNDLE_S3_URI, BUNDLE_SHA256). Bundle contents:
#            bin/terraform, bin/kubectl         linux binaries for the admin host's architecture
#            terraform-providers/               filesystem mirror (`terraform providers mirror`)
#            terraform/application/ + modules/  the application configuration and lock file
#            application/infrastructure.auto.tfvars.json  infrastructure outputs (no secrets)
#            deploy.env, remote-run.sh
# Used by: scripts/deploy.sh, scripts/destroy.sh.
#
# Integrity: downloaded binaries are verified against the vendors' published SHA-256 checksums,
# and the SSM command re-verifies the bundle's SHA-256 on the admin host before unpacking it.

# shellcheck source=common.sh
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"

require_cmd aws terraform curl tar unzip awk
resolve_context

TERRAFORM_VERSION="${TERRAFORM_VERSION:-1.15.8}"
KUBECTL_VERSION="${KUBECTL_VERSION:-v1.36.8}"
CACHE_DIR="${GENERATED_DIR}/cache"
STAGE_DIR="${GENERATED_DIR}/stage"
BUNDLE_ROOT="${STAGE_DIR}/clarity-bundle"
mkdir -p "${CACHE_DIR}"

infra_init >/dev/null
ARCHITECTURE="$(infra_output architecture)"
CLUSTER_NAME="$(infra_output cluster_name)"
CLUSTER_ENDPOINT="$(infra_output cluster_endpoint)"
CLUSTER_CA="$(infra_output cluster_certificate_authority_data)"
ARTIFACT_BUCKET="$(infra_output artifact_bucket_name)"
APP_REPO="$(infra_output app_image_repository_name)"
NODE_COUNT="$(infra_output node_desired_size)"

# The image reference must be the digest-pinned one produced by mirror-image.sh. If that file is
# missing (for example when destroy.sh rebuilds a bundle on a fresh checkout), fall back to the newest
# image in the repository: Terraform only needs a valid reference there, and no Docker is required.
APP_IMAGE=""
if [[ -f "${GENERATED_DIR}/mirrored-images.txt" ]]; then
  APP_IMAGE="$(awk -F'\t' -v repo="${APP_REPO}" '$1 == repo { print $2 }' "${GENERATED_DIR}/mirrored-images.txt")"
fi
if [[ -z "${APP_IMAGE}" ]]; then
  newest_digest="$(aws ecr describe-images --repository-name "${APP_REPO}" \
    --query 'sort_by(imageDetails, &imagePushedAt)[-1].imageDigest' --output text 2>/dev/null || true)"
  [[ "${newest_digest}" == sha256:* ]] || die "no mirrored image found for ${APP_REPO}; run scripts/mirror-image.sh first"
  APP_IMAGE="$(infra_output ecr_registry)/${APP_REPO}@${newest_digest}"
  log "No local mirror record; using newest image in ECR: ${APP_IMAGE}"
fi

download_verified() { # url, destination, expected sha256
  local url="$1" dest="$2" expected="$3"
  if [[ ! -f "${dest}" || "$(sha256_of "${dest}")" != "${expected}" ]]; then
    log "Downloading ${url}"
    curl -fsSL --retry 3 -o "${dest}" "${url}"
  fi
  [[ "$(sha256_of "${dest}")" == "${expected}" ]] || die "checksum mismatch for ${url}"
}

rm -rf "${STAGE_DIR}"
mkdir -p "${BUNDLE_ROOT}/bin" "${BUNDLE_ROOT}/terraform/modules"

# --- Terraform binary (linux/<arch>) ----------------------------------------------------------
tf_zip="terraform_${TERRAFORM_VERSION}_linux_${ARCHITECTURE}.zip"
tf_sums_url="https://releases.hashicorp.com/terraform/${TERRAFORM_VERSION}/terraform_${TERRAFORM_VERSION}_SHA256SUMS"
tf_expected="$(curl -fsSL --retry 3 "${tf_sums_url}" | awk -v f="${tf_zip}" '$2 == f { print $1 }')"
[[ -n "${tf_expected}" ]] || die "no checksum for ${tf_zip} in ${tf_sums_url}"
download_verified "https://releases.hashicorp.com/terraform/${TERRAFORM_VERSION}/${tf_zip}" "${CACHE_DIR}/${tf_zip}" "${tf_expected}"
unzip -p "${CACHE_DIR}/${tf_zip}" terraform >"${BUNDLE_ROOT}/bin/terraform"

# --- kubectl (linux/<arch>) -------------------------------------------------------------------
kubectl_url="https://dl.k8s.io/release/${KUBECTL_VERSION}/bin/linux/${ARCHITECTURE}/kubectl"
kubectl_expected="$(curl -fsSL --retry 3 "${kubectl_url}.sha256" | tr -d '[:space:]')"
download_verified "${kubectl_url}" "${CACHE_DIR}/kubectl_${KUBECTL_VERSION}_${ARCHITECTURE}" "${kubectl_expected}"
cp "${CACHE_DIR}/kubectl_${KUBECTL_VERSION}_${ARCHITECTURE}" "${BUNDLE_ROOT}/bin/kubectl"
chmod 0755 "${BUNDLE_ROOT}/bin/terraform" "${BUNDLE_ROOT}/bin/kubectl"

# --- Application configuration (no state, no local .terraform, no generated files) -------------
export COPYFILE_DISABLE=1 # stop macOS tar adding ._ metadata files
tar -C "${TERRAFORM_DIR}" --exclude='.terraform' --exclude='*.tfstate*' --exclude='*.auto.tfvars.json' \
  -cf - application modules/application | tar -C "${BUNDLE_ROOT}/terraform" -xf -

cat >"${BUNDLE_ROOT}/terraform/application/infrastructure.auto.tfvars.json" <<EOF
{
  "region": "${REGION}",
  "cluster_name": "${CLUSTER_NAME}",
  "cluster_endpoint": "${CLUSTER_ENDPOINT}",
  "cluster_certificate_authority_data": "${CLUSTER_CA}",
  "image": "${APP_IMAGE}"
}
EOF

# --- Offline provider mirror for the admin host's platform --------------------------------------
# `providers mirror` needs modules installed (hence init) and honours the committed lock file, so the
# mirrored provider version is the one pinned in .terraform.lock.hcl. The local .terraform directory
# only holds this machine's platform, so it is removed before packaging.
log "Mirroring Terraform providers for linux_${ARCHITECTURE}..."
terraform -chdir="${BUNDLE_ROOT}/terraform/application" init -backend=false -input=false >/dev/null
terraform -chdir="${BUNDLE_ROOT}/terraform/application" providers mirror \
  -platform="linux_${ARCHITECTURE}" "${BUNDLE_ROOT}/terraform-providers" >/dev/null
rm -rf "${BUNDLE_ROOT}/terraform/application/.terraform"

# --- Remote settings and entry point ----------------------------------------------------------
cat >"${BUNDLE_ROOT}/deploy.env" <<EOF
REGION=${REGION}
CLUSTER_NAME=${CLUSTER_NAME}
STATE_BUCKET=${STATE_BUCKET}
EXPECTED_NODE_COUNT=${NODE_COUNT}
EOF
cp "${SCRIPTS_DIR}/remote-run.sh" "${BUNDLE_ROOT}/remote-run.sh"
chmod 0755 "${BUNDLE_ROOT}/remote-run.sh"

# --- Package and upload -----------------------------------------------------------------------
bundle_file="${GENERATED_DIR}/bundle.tgz"
tar -C "${STAGE_DIR}" --exclude='._*' -czf "${bundle_file}" clarity-bundle
bundle_sha="$(sha256_of "${bundle_file}")"
bundle_uri="s3://${ARTIFACT_BUCKET}/bundles/${bundle_sha}/bundle.tgz"

log "Uploading bundle ($(du -h "${bundle_file}" | cut -f1)) to ${bundle_uri}"
aws s3 cp "${bundle_file}" "${bundle_uri}" --only-show-errors

cat >"${GENERATED_DIR}/bundle.env" <<EOF
BUNDLE_S3_URI=${bundle_uri}
BUNDLE_SHA256=${bundle_sha}
EOF
log "Bundle ready: ${bundle_uri}"
