# Purpose: Private ECR repositories that hold mirrored public images. Isolated nodes cannot
#          reach public registries, so every image they run is copied here first.
# Workflow: Infrastructure stack; populated by scripts/mirror-image.sh.
# Inputs: local.mirrored_images (hello-nginx plus the CloudWatch add-on images), force_delete_storage.
# Outputs: Repository names/URLs and the mirror manifest (see outputs.tf).
# Used by: eks.tf/observability.tf (image locations), scripts/mirror-image.sh, the application stack.

resource "aws_ecr_repository" "mirrored" {
  for_each = local.mirrored_images

  name = "${var.name}/${each.key}"

  # Tags cannot be overwritten, so a tag always means the same bytes. Deployments also pin by digest.
  image_tag_mutability = "IMMUTABLE"
  force_delete         = var.force_delete_storage

  image_scanning_configuration {
    scan_on_push = true
  }

  # KMS with the AWS-managed key (aws/ecr): encrypted at rest and audited, no key to manage.
  encryption_configuration {
    encryption_type = "KMS"
  }
}

resource "aws_ecr_lifecycle_policy" "mirrored" {
  for_each = aws_ecr_repository.mirrored

  repository = each.value.name

  policy = jsonencode({
    rules = [
      {
        rulePriority = 1
        description  = "Expire untagged images after 7 days"
        selection = {
          tagStatus   = "untagged"
          countType   = "sinceImagePushed"
          countUnit   = "days"
          countNumber = 7
        }
        action = { type = "expire" }
      },
      {
        rulePriority = 2
        description  = "Keep the 10 most recent images"
        selection = {
          tagStatus   = "any"
          countType   = "imageCountMoreThan"
          countNumber = 10
        }
        action = { type = "expire" }
      }
    ]
  })
}
