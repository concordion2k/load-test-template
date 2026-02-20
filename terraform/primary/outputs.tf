# Outputs for AWS Distributed Load Testing Infrastructure

output "s3_bucket_name" {
  description = "S3 bucket name for test files and results"
  value       = aws_s3_bucket.load_tests.id
}

output "s3_bucket_arn" {
  description = "S3 bucket ARN"
  value       = aws_s3_bucket.load_tests.arn
}

output "ecr_repository_name" {
  description = "ECR repository name for JMeter image"
  value       = aws_ecr_repository.jmeter.name
}

output "result_aggregator_repository_name" {
  description = "ECR repository name for result aggregator image"
  value       = aws_ecr_repository.result_aggregator.name
}

output "ecs_cluster_name" {
  description = "ECS cluster name"
  value       = aws_ecs_cluster.load_test.name
}

output "ecs_cluster_arn" {
  description = "ECS cluster ARN"
  value       = aws_ecs_cluster.load_test.arn
}

output "state_machine_arn" {
  description = "Step Functions state machine ARN"
  value       = aws_sfn_state_machine.load_test.arn
}

output "state_machine_name" {
  description = "Step Functions state machine name"
  value       = aws_sfn_state_machine.load_test.name
}

output "github_actions_role_arn" {
  description = "IAM role ARN for GitHub Actions"
  value       = aws_iam_role.github_actions.arn
}

output "github_actions_terraform_role_arn" {
  description = "IAM role ARN for GitHub Actions Terraform CI/CD"
  value       = aws_iam_role.github_actions_terraform.arn
}

output "aws_region" {
  description = "AWS region"
  value       = local.region
}

output "account_id" {
  description = "AWS account ID"
  value       = local.account_id
}

# Instructions output
output "setup_instructions" {
  description = "Next steps to complete setup"
  value       = <<-EOF

    ============================================
    AWS Distributed Load Testing Setup Complete
    ============================================

    Next steps:

    1. Build and push the JMeter Docker image:
       cd docker/jmeter
       aws ecr get-login-password --region ${local.region} | docker login --username AWS --password-stdin ${aws_ecr_repository.jmeter.repository_url}
       docker build -t ${aws_ecr_repository.jmeter.repository_url}:latest .
       docker push ${aws_ecr_repository.jmeter.repository_url}:latest

    2. Build and push the Result Aggregator Docker image:
       aws ecr get-login-password --region ${local.region} | docker login --username AWS --password-stdin ${aws_ecr_repository.result_aggregator.repository_url}
       cd docker/result-aggregator
       docker build -t ${aws_ecr_repository.result_aggregator.repository_url}:latest .
       docker push ${aws_ecr_repository.result_aggregator.repository_url}:latest

    3. Upload your JMeter test file to S3:
       aws s3 cp tests/google-search-load-test.jmx s3://${aws_s3_bucket.load_tests.id}/tests/

    4. Add these GitHub Secrets to your repository:
       - AWS_ROLE_ARN: ${aws_iam_role.github_actions.arn}
       - AWS_REGION: ${local.region}
       - LOAD_TEST_STATE_MACHINE_ARN: ${aws_sfn_state_machine.load_test.arn}
       - LOAD_TEST_S3_BUCKET: ${aws_s3_bucket.load_tests.id}

    5. Run a distributed load test:
       aws stepfunctions start-execution \
         --state-machine-arn ${aws_sfn_state_machine.load_test.arn} \
         --input '{"testId":"test-001","jmxFile":"s3://${aws_s3_bucket.load_tests.id}/tests/google-search-load-test.jmx","containers":50,"usersPerContainer":2000,"duration":600,"rampup":300,"targetHost":"www.google.com","adminEmail":"","adminPassword":""}'

    ============================================
  EOF
}
