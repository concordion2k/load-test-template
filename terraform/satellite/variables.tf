# Variables for Satellite Region Load Testing Infrastructure

variable "aws_region" {
  description = "AWS region to deploy satellite resources"
  type        = string
}

variable "primary_region" {
  description = "Primary region where S3 bucket and ECR repos live"
  type        = string
  default     = "us-east-1"
}

variable "primary_s3_bucket_name" {
  description = "Name of the S3 bucket in the primary region"
  type        = string
}

variable "primary_s3_bucket_arn" {
  description = "ARN of the S3 bucket in the primary region"
  type        = string
}

variable "primary_ecr_repository_url" {
  description = "ECR repository URL for the JMeter image in the primary region"
  type        = string
}

variable "environment" {
  description = "Environment name"
  type        = string
  default     = "dev"
}

variable "max_containers" {
  description = "Maximum number of concurrent Fargate containers in this region"
  type        = number
  default     = 32
}

variable "jmeter_cpu" {
  description = "CPU units for JMeter Fargate task (1024 = 1 vCPU)"
  type        = number
  default     = 2048
}

variable "jmeter_memory" {
  description = "Memory (MiB) for JMeter Fargate task"
  type        = number
  default     = 16384
}

variable "log_retention_days" {
  description = "CloudWatch log retention in days"
  type        = number
  default     = 14
}
