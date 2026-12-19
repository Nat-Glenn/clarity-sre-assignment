#!/usr/bin/env bash
# Purpose: Run the application Terraform and the post-deployment checks ON the private admin
#          instance, using only files from the deployment bundle (no internet, no package repos).
# Workflow: Steps 6-8 of deploy.sh / destroy.sh. It is packaged into the bundle by
#           prepare-bundle.sh and started through SSM Run Command (never by hand or SSH).
# Inputs: $1 = apply | destroy | verify.  deploy.env (next to this script) provides REGION,
#         CLUSTER_NAME, STATE_BUCKET and EXPECTED_NODE_COUNT. The instance profile provides AWS
#         credentials (IMDSv2); the bundle provides terraform, kubectl and the provider mirror.
# Outputs: Human-readable progress on stdout/stderr (captured by SSM); exit code != 0 on failure.
# Used by: SSM AWS-RunShellScript documents sent by scripts/deploy.sh and scripts/destroy.sh.
#
# Readiness: `apply` and `verify` require the expected number of Ready nodes. `destroy` only
# requires a reachable API, so a degraded node group cannot block tearing the application down.
# Both waits retry through temporary API connectivity failures instead of aborting on the first one.
#
# Offline guarantees: Terraform installs providers only from the bundle's filesystem mirror
# (direct registry access is excluded in terraform.rc), and the Terraform checkpoint call is disabled.

set -euo pipefail

BUNDLE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
source "${BUNDLE_DIR}/deploy.env"

ACTION="${1:-}"
APP_DIR="${BUNDLE_DIR}/terraform/application"
FORWARD_PORT=18080
API_TIMEOUT_SECONDS="${API_TIMEOUT_SECONDS:-300}"
NODE_TIMEOUT_SECONDS="${NODE_TIMEOUT_SECONDS:-900}"

# SSM Run Command starts with a minimal environment.
export HOME="${HOME:-/root}"
export PATH="${BUNDLE_DIR}/bin:/usr/local/bin:/usr/bin:/bin"
export AWS_REGION="${REGION}" AWS_DEFAULT_REGION="${REGION}"
export CHECKPOINT_DISABLE=1 TF_IN_AUTOMATION=1 TF_INPUT=0
export KUBECONFIG="${BUNDLE_DIR}/kubeconfig"
export TF_CLI_CONFIG_FILE="${BUNDLE_DIR}/terraform.rc"

log() { printf '[remote %s] %s\n' "$(date -u +%H:%M:%S)" "$*"; }
die() {
  log "ERROR: $*"
  exit 1
}

write_terraform_cli_config() {
  # Providers come only from the bundled mirror; the registry is explicitly excluded.
  cat >"${TF_CLI_CONFIG_FILE}" <<EOF
provider_installation {
  filesystem_mirror {
    path    = "${BUNDLE_DIR}/terraform-providers"
    include = ["registry.terraform.io/*/*"]
  }
  direct {
    exclude = ["registry.terraform.io/*/*"]
  }
}
EOF
}

terraform_init() {
  log "terraform init (offline provider mirror, S3 backend)"
  terraform -chdir="${APP_DIR}" init -input=false -reconfigure \
    -backend-config="bucket=${STATE_BUCKET}" \
    -backend-config="key=application/terraform.tfstate" \
    -backend-config="region=${REGION}" \
    -backend-config="encrypt=true" \
    -backend-config="use_lockfile=true"
}

configure_kubectl() {
  aws eks update-kubeconfig --name "${CLUSTER_NAME}" --region "${REGION}" --kubeconfig "${KUBECONFIG}" >/dev/null
}

# Waits until the private API answers. Individual kubectl failures (DNS, TLS, timeouts while the
# endpoint ENIs or credentials settle) are expected early on, so they are retried, not fatal.
wait_for_api() {
  local deadline=$(($(date +%s) + API_TIMEOUT_SECONDS)) last_error=""
  log "Waiting for the Kubernetes API (up to ${API_TIMEOUT_SECONDS}s)..."
  while :; do
    if last_error="$(kubectl get --raw=/readyz --request-timeout=10s 2>&1)"; then
      log "Kubernetes API is reachable."
      return 0
    fi
    if (($(date +%s) >= deadline)); then
      die "Kubernetes API not reachable after ${API_TIMEOUT_SECONDS}s. Last error: ${last_error}"
    fi
    sleep 10
  done
}

# Waits for the expected number of Ready nodes. A failed kubectl call is treated as "not yet",
# with the last error kept for the final message. (A bare pipeline here would abort the whole
# script on the first transient failure because of `set -e` and `pipefail`.)
wait_for_nodes() {
  local deadline=$(($(date +%s) + NODE_TIMEOUT_SECONDS)) nodes="" ready=0 last_error=""
  log "Waiting for ${EXPECTED_NODE_COUNT} worker node(s) to be Ready (up to ${NODE_TIMEOUT_SECONDS}s)..."
  while :; do
    if nodes="$(kubectl get nodes --no-headers --request-timeout=15s 2>&1)"; then
      last_error=""
      ready="$(printf '%s\n' "${nodes}" | awk '$2 == "Ready"' | wc -l | tr -d ' ')"
      if ((ready >= EXPECTED_NODE_COUNT)); then
        kubectl get nodes -o wide --request-timeout=15s || true
        return 0
      fi
    else
      last_error="${nodes}"
      log "kubectl get nodes failed (will retry): ${last_error}"
    fi
    if (($(date +%s) >= deadline)); then
      printf '%s\n' "${nodes}" >&2
      die "only ${ready}/${EXPECTED_NODE_COUNT} nodes Ready after ${NODE_TIMEOUT_SECONDS}s${last_error:+. Last API error: ${last_error}}"
    fi
    sleep 10
  done
}

do_apply() {
  terraform -chdir="${APP_DIR}" apply -input=false -auto-approve -lock-timeout=5m
}

do_destroy() {
  terraform -chdir="${APP_DIR}" destroy -input=false -auto-approve -lock-timeout=5m
}

tf_output() { terraform -chdir="${APP_DIR}" output -raw "$1"; }

do_verify() {
  local namespace service port replicas greeting ready type zones_needed pod_zones node_zones body pf_pid=""
  namespace="$(tf_output namespace)"
  service="$(tf_output service_name)"
  port="$(tf_output service_port)"
  replicas="$(tf_output replicas)"
  greeting="$(tf_output greeting)"

  log "Waiting for deployment ${namespace}/${service} to roll out..."
  kubectl -n "${namespace}" rollout status "deployment/${service}" --timeout=300s

  ready="$(kubectl -n "${namespace}" get deployment "${service}" -o jsonpath='{.status.readyReplicas}')"
  [[ "${ready:-0}" == "${replicas}" ]] || die "expected ${replicas} ready replicas, found ${ready:-0}"
  log "OK: ${ready}/${replicas} replicas ready"

  type="$(kubectl -n "${namespace}" get service "${service}" -o jsonpath='{.spec.type}')"
  [[ "${type}" == "ClusterIP" ]] || die "service type is ${type}, expected ClusterIP (internal only)"
  log "OK: Service is ClusterIP (not exposed outside the cluster)"

  # Replicas should land in as many AZs as exist among the nodes (up to the replica count).
  node_zones="$(kubectl get nodes -o jsonpath='{range .items[*]}{.metadata.labels.topology\.kubernetes\.io/zone}{"\n"}{end}' | sort -u | wc -l | tr -d ' ')"
  pod_zones="$(
    for node in $(kubectl -n "${namespace}" get pods -l "app.kubernetes.io/name=${service}" -o jsonpath='{.items[*].spec.nodeName}'); do
      kubectl get node "${node}" -o jsonpath='{.metadata.labels.topology\.kubernetes\.io/zone}{"\n"}'
    done | sort -u | wc -l | tr -d ' '
  )"
  zones_needed=$((replicas < node_zones ? replicas : node_zones))
  ((pod_zones >= zones_needed)) || die "pods span ${pod_zones} AZ(s), expected at least ${zones_needed}"
  log "OK: pods span ${pod_zones} availability zone(s)"

  log "Requesting the page through the Service (kubectl port-forward on the admin host)..."
  kubectl -n "${namespace}" port-forward "service/${service}" "${FORWARD_PORT}:${port}" >/tmp/clarity-port-forward.log 2>&1 &
  pf_pid=$!
  trap 'kill "${pf_pid}" 2>/dev/null || true' EXIT
  body=""
  for _ in $(seq 1 20); do
    body="$(curl -fsS --max-time 3 "http://127.0.0.1:${FORWARD_PORT}/" 2>/dev/null || true)"
    [[ -n "${body}" ]] && break
    sleep 2
  done
  [[ "${body}" == *"${greeting}"* ]] || die "page did not contain '${greeting}'. Got: ${body:-<empty>}"
  log "OK: page contains '${greeting}'"

  # Container Insights is opt-in and unverified in the isolated VPC, so it is reported, not enforced.
  if kubectl get namespace amazon-cloudwatch >/dev/null 2>&1; then
    log "Container Insights pods (informational):"
    kubectl -n amazon-cloudwatch get pods || true
    if kubectl -n amazon-cloudwatch get pods --no-headers 2>/dev/null | awk '$3 != "Running" && $3 != "Completed"' | grep -q .; then
      log "WARNING: some Container Insights pods are not Running (check for ImagePullBackOff: its images must be mirrored to ECR)."
    fi
  else
    log "Container Insights not installed (opt-in, disabled by default)."
  fi
  log "VERIFICATION PASSED"
}

case "${ACTION}" in
  apply | destroy | verify) ;;
  *) die "usage: remote-run.sh apply|destroy|verify" ;;
esac

write_terraform_cli_config
# `|| true`: head may close the pipe early, which pipefail would report as a failure.
terraform version | head -1 || true
kubectl version --client | head -1 || true
configure_kubectl
wait_for_api
case "${ACTION}" in
  destroy) kubectl get nodes --request-timeout=15s || log "could not list nodes; continuing with destroy" ;;
  *) wait_for_nodes ;;
esac
terraform_init

case "${ACTION}" in
  apply) do_apply ;;
  destroy) do_destroy ;;
  verify) do_verify ;;
esac
