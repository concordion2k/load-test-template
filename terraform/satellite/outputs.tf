# Outputs for Satellite Region

output "state_machine_arn" {
  description = "Step Functions state machine ARN"
  value       = aws_sfn_state_machine.load_test.arn
}

output "ecs_cluster_arn" {
  description = "ECS cluster ARN"
  value       = aws_ecs_cluster.load_test.arn
}

output "ecs_cluster_name" {
  description = "ECS cluster name"
  value       = aws_ecs_cluster.load_test.name
}

output "aws_region" {
  description = "AWS region"
  value       = local.region
}

output "max_containers" {
  description = "Maximum containers for this region"
  value       = var.max_containers
}
