# Variables for AWS Distributed Load Testing Infrastructure

variable "aws_region" {
  description = "AWS region to deploy resources"
  type        = string
  default     = "us-east-1"
}

variable "environment" {
  description = "Environment name (e.g., dev, staging, prod)"
  type        = string
  default     = "dev"
}

variable "s3_bucket_name" {
  description = "Name of the S3 bucket for test files and results"
  type        = string
  default     = ""  # Will be auto-generated if empty
}

variable "ecr_repository_name" {
  description = "Name of the ECR repository for JMeter image"
  type        = string
  default     = "jmeter-load-test"
}

variable "ecs_cluster_name" {
  description = "Name of the ECS cluster"
  type        = string
  default     = "load-test-cluster"
}

variable "jmeter_cpu" {
  description = "CPU units for JMeter Fargate task (1024 = 1 vCPU)"
  type        = number
  default     = 2048  # 2 vCPU (25 tasks × 2 vCPU = 50 vCPU, within 64 vCPU limit)
}

variable "jmeter_memory" {
  description = "Memory (MiB) for JMeter Fargate task"
  type        = number
  default     = 16384  # 16 GB
}

variable "max_containers" {
  description = "Maximum number of concurrent Fargate containers"
  type        = number
  default     = 100
}

variable "default_users_per_container" {
  description = "Default number of virtual users per container"
  type        = number
  default     = 2000
}

variable "log_retention_days" {
  description = "CloudWatch log retention in days"
  type        = number
  default     = 14
}

variable "results_retention_days" {
  description = "S3 results retention in days (0 = keep forever)"
  type        = number
  default     = 90
}

variable "admin_email" {
  description = "Admin email for test cleanup (optional, can be passed at runtime)"
  type        = string
  default     = ""
  sensitive   = true
}

variable "admin_password" {
  description = "Admin password for test cleanup (optional, can be passed at runtime)"
  type        = string
  default     = ""
  sensitive   = true
}
