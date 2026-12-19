# Purpose: Private S3 bucket that carries deployment artifacts (Terraform/kubectl binaries,
#          the offline provider mirror, application Terraform code) to the admin instance,
#          and receives SSM Run Command output.
# Workflow: Infrastructure stack; written by scripts/prepare-bundle.sh, read by the admin host.
# Inputs: force_delete_storage.
# Outputs: Bucket name/ARN.
# Used by: admin.tf (IAM policy), endpoints.tf (S3 endpoint policy), scripts/*.sh via outputs.
#
# Terraform state is NOT stored here. State lives in a separate bucket created by
# scripts/bootstrap-state.sh so that destroying this stack can never delete state.

resource "aws_s3_bucket" "artifacts" {
  bucket        = local.artifact_bucket_name
  force_destroy = var.force_delete_storage

  tags = { Name = local.artifact_bucket_name }
}

resource "aws_s3_bucket_public_access_block" "artifacts" {
  bucket = aws_s3_bucket.artifacts.id

  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_ownership_controls" "artifacts" {
  bucket = aws_s3_bucket.artifacts.id

  rule {
    object_ownership = "BucketOwnerEnforced"
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "artifacts" {
  bucket = aws_s3_bucket.artifacts.id

  rule {
    bucket_key_enabled = true

    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

# Bundles are content-addressed and disposable, so expire them instead of versioning.
resource "aws_s3_bucket_lifecycle_configuration" "artifacts" {
  bucket = aws_s3_bucket.artifacts.id

  rule {
    id     = "expire-old-artifacts"
    status = "Enabled"

    filter {}

    expiration {
      days = 30
    }

    abort_incomplete_multipart_upload {
      days_after_initiation = 1
    }
  }
}

data "aws_iam_policy_document" "artifacts_bucket" {
  statement {
    sid       = "DenyInsecureTransport"
    effect    = "Deny"
    actions   = ["s3:*"]
    resources = [aws_s3_bucket.artifacts.arn, "${aws_s3_bucket.artifacts.arn}/*"]

    principals {
      type        = "*"
      identifiers = ["*"]
    }

    condition {
      test     = "Bool"
      variable = "aws:SecureTransport"
      values   = ["false"]
    }
  }
}

resource "aws_s3_bucket_policy" "artifacts" {
  bucket = aws_s3_bucket.artifacts.id
  policy = data.aws_iam_policy_document.artifacts_bucket.json

  # Public access block must exist first or policy creation can race with it.
  depends_on = [aws_s3_bucket_public_access_block.artifacts]
}
