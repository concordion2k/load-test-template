# ECR Repository for JMeter Docker Image

resource "aws_ecr_repository" "jmeter" {
  name                 = var.ecr_repository_name
  image_tag_mutability = "MUTABLE"

  image_scanning_configuration {
    scan_on_push = true
  }

  encryption_configuration {
    encryption_type = "AES256"
  }

  tags = {
    Name = "JMeter Load Test Image"
  }
}

# Lifecycle policy to clean up old images
resource "aws_ecr_lifecycle_policy" "jmeter" {
  repository = aws_ecr_repository.jmeter.name

  policy = jsonencode({
    rules = [
      {
        rulePriority = 1
        description  = "Keep last 10 images"
        selection = {
          tagStatus     = "any"
          countType     = "imageCountMoreThan"
          countNumber   = 10
        }
        action = {
          type = "expire"
        }
      }
    ]
  })
}

# Cross-region pull policy for satellite ECS execution roles
resource "aws_ecr_repository_policy" "jmeter_cross_region" {
  repository = aws_ecr_repository.jmeter.name

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid    = "AllowSatellitePull"
        Effect = "Allow"
        Principal = {
          AWS = "arn:aws:iam::${data.aws_caller_identity.current.account_id}:root"
        }
        Action = [
          "ecr:GetDownloadUrlForLayer",
          "ecr:BatchGetImage",
          "ecr:BatchCheckLayerAvailability"
        ]
        Condition = {
          ArnLike = {
            "aws:PrincipalArn" = "arn:aws:iam::${data.aws_caller_identity.current.account_id}:role/${local.name_prefix}-satellite-*"
          }
        }
      }
    ]
  })
}

# Output the repository URL for building and pushing images
output "ecr_repository_url" {
  description = "ECR repository URL for JMeter image"
  value       = aws_ecr_repository.jmeter.repository_url
}

# ECR Repository for Result Aggregator Docker Image
resource "aws_ecr_repository" "result_aggregator" {
  name                 = "${var.ecr_repository_name}-result-aggregator"
  image_tag_mutability = "MUTABLE"

  image_scanning_configuration {
    scan_on_push = true
  }

  encryption_configuration {
    encryption_type = "AES256"
  }

  tags = {
    Name = "Result Aggregator Image"
  }
}

resource "aws_ecr_lifecycle_policy" "result_aggregator" {
  repository = aws_ecr_repository.result_aggregator.name

  policy = jsonencode({
    rules = [
      {
        rulePriority = 1
        description  = "Keep last 10 images"
        selection = {
          tagStatus     = "any"
          countType     = "imageCountMoreThan"
          countNumber   = 10
        }
        action = {
          type = "expire"
        }
      }
    ]
  })
}

output "result_aggregator_repository_url" {
  description = "ECR repository URL for result aggregator image"
  value       = aws_ecr_repository.result_aggregator.repository_url
}
