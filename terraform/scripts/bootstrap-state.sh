#!/usr/bin/env bash
# Purpose: Create (idempotently) the S3 bucket that stores Terraform state for BOTH stacks.
# Workflow: Step 1 of deploy.sh. It deliberately uses the AWS CLI instead of Terraform so there
#           is no chicken-and-egg problem (a Terraform-managed state bucket needs state) and no
#           local state file to look after. State is never stored in a bucket the stacks destroy.
# Inputs (environment):
#   AWS_REGION, NAME            See common.sh
#   STATE_ALLOWED_PRINCIPAL_ARNS  Optional comma-separated IAM role/user ARNs. When set, a bucket
#                               policy DENIES all other principals (plus the admin instance role).
#                               Include your own deploying role or you will lock yourself out.
# Outputs: The bucket name on stdout. Bucket features: SSE-S3 encryption, versioning, public
#          access fully blocked, TLS-only policy, noncurrent-version expiry.
# Used by: scripts/deploy.sh (or run once by hand).
#
# Locking: Terraform >= 1.10 locks via an S3 object (`use_lockfile = true`), so no DynamoDB table.

# shellcheck source=common.sh
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"

resolve_context

bucket_exists() {
  local output
  if output="$(aws s3api head-bucket --bucket "${STATE_BUCKET}" 2>&1)"; then
    return 0
  fi
  # A 404 means "does not exist"; anything else (e.g. 403) means the name is taken by someone else.
  [[ "${output}" == *"404"* || "${output}" == *"Not Found"* ]] && return 1
  die "bucket ${STATE_BUCKET} exists but is not accessible to you: ${output}"
}

if bucket_exists; then
  log "State bucket ${STATE_BUCKET} already exists; re-applying settings."
else
  log "Creating state bucket ${STATE_BUCKET} in ${REGION}..."
  if [[ "${REGION}" == "us-east-1" ]]; then
    aws s3api create-bucket --bucket "${STATE_BUCKET}" --object-ownership BucketOwnerEnforced >/dev/null
  else
    aws s3api create-bucket --bucket "${STATE_BUCKET}" --object-ownership BucketOwnerEnforced \
      --create-bucket-configuration "LocationConstraint=${REGION}" >/dev/null
  fi
fi

aws s3api put-public-access-block --bucket "${STATE_BUCKET}" \
  --public-access-block-configuration \
  BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true

aws s3api put-bucket-versioning --bucket "${STATE_BUCKET}" \
  --versioning-configuration Status=Enabled

aws s3api put-bucket-encryption --bucket "${STATE_BUCKET}" \
  --server-side-encryption-configuration \
  '{"Rules":[{"ApplyServerSideEncryptionByDefault":{"SSEAlgorithm":"AES256"},"BucketKeyEnabled":true}]}'

aws s3api put-bucket-lifecycle-configuration --bucket "${STATE_BUCKET}" \
  --lifecycle-configuration '{"Rules":[{"ID":"expire-old-state-versions","Status":"Enabled","Filter":{},"NoncurrentVersionExpiration":{"NoncurrentDays":90},"AbortIncompleteMultipartUpload":{"DaysAfterInitiation":1}}]}'

# Bucket policy: always require TLS. Optionally restrict access to named principals.
policy_file="$(mktemp)"
trap 'rm -f "${policy_file}"' EXIT

restrict_statement=""
if [[ -n "${STATE_ALLOWED_PRINCIPAL_ARNS:-}" ]]; then
  # The admin role does not exist yet; matching on its ARN string is fine because the condition
  # is evaluated against the caller's ARN at request time.
  allowed="\"arn:aws:iam::${ACCOUNT_ID}:role/${NAME}-admin\""
  IFS=',' read -r -a arns <<<"${STATE_ALLOWED_PRINCIPAL_ARNS}"
  for arn in "${arns[@]}"; do
    allowed="${allowed},\"${arn}\""
  done
  restrict_statement=",{\"Sid\":\"RestrictToAllowedPrincipals\",\"Effect\":\"Deny\",\"Principal\":\"*\",\"Action\":\"s3:*\",\"Resource\":[\"arn:aws:s3:::${STATE_BUCKET}\",\"arn:aws:s3:::${STATE_BUCKET}/*\"],\"Condition\":{\"StringNotLike\":{\"aws:PrincipalArn\":[${allowed}]}}}"
  log "Restricting state bucket access to: ${STATE_ALLOWED_PRINCIPAL_ARNS} and ${NAME}-admin"
fi

cat >"${policy_file}" <<EOF
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Sid": "DenyInsecureTransport",
      "Effect": "Deny",
      "Principal": "*",
      "Action": "s3:*",
      "Resource": ["arn:aws:s3:::${STATE_BUCKET}", "arn:aws:s3:::${STATE_BUCKET}/*"],
      "Condition": {"Bool": {"aws:SecureTransport": "false"}}
    }${restrict_statement}
  ]
}
EOF
aws s3api put-bucket-policy --bucket "${STATE_BUCKET}" --policy "file://${policy_file}"

aws s3api put-bucket-tagging --bucket "${STATE_BUCKET}" \
  --tagging "TagSet=[{Key=Project,Value=${NAME}},{Key=ManagedBy,Value=bootstrap-state.sh},{Key=Purpose,Value=terraform-state}]"

log "State backend ready: s3://${STATE_BUCKET} (keys: infrastructure/terraform.tfstate, application/terraform.tfstate)"
printf '%s\n' "${STATE_BUCKET}"
