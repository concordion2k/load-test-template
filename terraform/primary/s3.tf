# S3 Bucket for JMeter test files and results

resource "aws_s3_bucket" "load_tests" {
  bucket = var.s3_bucket_name != "" ? var.s3_bucket_name : "${local.name_prefix}-${local.account_id}-${local.region}"

  tags = {
    Name = "Load Test Storage"
  }
}

resource "aws_s3_bucket_versioning" "load_tests" {
  bucket = aws_s3_bucket.load_tests.id

  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "load_tests" {
  bucket = aws_s3_bucket.load_tests.id

  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

resource "aws_s3_bucket_public_access_block" "load_tests" {
  bucket = aws_s3_bucket.load_tests.id

  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

# Lifecycle rule to clean up old results
resource "aws_s3_bucket_lifecycle_configuration" "load_tests" {
  count  = var.results_retention_days > 0 ? 1 : 0
  bucket = aws_s3_bucket.load_tests.id

  rule {
    id     = "cleanup-old-results"
    status = "Enabled"

    filter {
      prefix = "results/"
    }

    expiration {
      days = var.results_retention_days
    }

    noncurrent_version_expiration {
      noncurrent_days = 30
    }
  }
}

# Bucket policy allowing satellite ECS task roles cross-region access
resource "aws_s3_bucket_policy" "satellite_access" {
  bucket = aws_s3_bucket.load_tests.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid    = "AllowSatelliteECSTaskAccess"
        Effect = "Allow"
        Principal = {
          AWS = "arn:aws:iam::${local.account_id}:root"
        }
        Action = [
          "s3:GetObject",
          "s3:PutObject",
          "s3:ListBucket"
        ]
        Resource = [
          aws_s3_bucket.load_tests.arn,
          "${aws_s3_bucket.load_tests.arn}/*"
        ]
        Condition = {
          ArnLike = {
            "aws:PrincipalArn" = "arn:aws:iam::${local.account_id}:role/${local.name_prefix}-satellite-*"
          }
        }
      }
    ]
  })

  depends_on = [aws_s3_bucket_public_access_block.load_tests]
}

# Create folder structure
resource "aws_s3_object" "tests_folder" {
  bucket = aws_s3_bucket.load_tests.id
  key    = "tests/"
  source = "/dev/null"
}

resource "aws_s3_object" "results_folder" {
  bucket = aws_s3_bucket.load_tests.id
  key    = "results/"
  source = "/dev/null"
}
