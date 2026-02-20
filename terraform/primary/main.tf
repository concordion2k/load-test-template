# AWS Distributed Load Testing Infrastructure
# This Terraform configuration creates the infrastructure needed to run
# distributed JMeter load tests using AWS Fargate.

terraform {
  required_version = ">= 1.0.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
  }

  backend "s3" {
    # Configured via -backend-config flags in deploy.sh
  }
}

provider "aws" {
  region = var.aws_region

  default_tags {
    tags = {
      Project     = "load-tests"
      Environment = var.environment
      ManagedBy   = "terraform"
    }
  }
}

# Data sources
data "aws_caller_identity" "current" {}
data "aws_region" "current" {}

# Use default VPC for simplicity (can be customized)
data "aws_vpc" "default" {
  default = true
}

data "aws_subnets" "default" {
  filter {
    name   = "vpc-id"
    values = [data.aws_vpc.default.id]
  }
}

# Local variables
locals {
  account_id = data.aws_caller_identity.current.account_id
  region     = data.aws_region.current.name

  name_prefix = "load-test"

  common_tags = {
    Project     = "load-tests"
    Environment = var.environment
  }
}
