# ECS Cluster and Task Definition for JMeter Load Testing

resource "aws_ecs_cluster" "load_test" {
  name = var.ecs_cluster_name

  setting {
    name  = "containerInsights"
    value = "enabled"
  }

  tags = {
    Name = "Load Test Cluster"
  }
}

resource "aws_ecs_cluster_capacity_providers" "load_test" {
  cluster_name = aws_ecs_cluster.load_test.name

  capacity_providers = ["FARGATE", "FARGATE_SPOT"]

  default_capacity_provider_strategy {
    base              = 1
    weight            = 1
    capacity_provider = "FARGATE"  # Use on-demand for reliability during load tests
  }
}

# CloudWatch Log Group for JMeter containers
resource "aws_cloudwatch_log_group" "jmeter" {
  name              = "/ecs/${local.name_prefix}/jmeter"
  retention_in_days = var.log_retention_days

  tags = {
    Name = "JMeter Container Logs"
  }
}

# CloudWatch Log Group for Result Aggregator
resource "aws_cloudwatch_log_group" "result_aggregator" {
  name              = "/ecs/${local.name_prefix}/result-aggregator"
  retention_in_days = var.log_retention_days

  tags = {
    Name = "Result Aggregator Logs"
  }
}

# ECS Task Definition
resource "aws_ecs_task_definition" "jmeter" {
  family                   = "${local.name_prefix}-jmeter"
  requires_compatibilities = ["FARGATE"]
  network_mode             = "awsvpc"
  cpu                      = var.jmeter_cpu
  memory                   = var.jmeter_memory
  execution_role_arn       = aws_iam_role.ecs_task_execution.arn
  task_role_arn            = aws_iam_role.ecs_task.arn

  container_definitions = jsonencode([
    {
      name      = "jmeter"
      image     = "${aws_ecr_repository.jmeter.repository_url}:latest"
      essential = true

      environment = [
        {
          name  = "AWS_REGION"
          value = local.region
        },
        {
          name  = "S3_BUCKET"
          value = aws_s3_bucket.load_tests.id
        }
      ]

      logConfiguration = {
        logDriver = "awslogs"
        options = {
          "awslogs-group"         = aws_cloudwatch_log_group.jmeter.name
          "awslogs-region"        = local.region
          "awslogs-stream-prefix" = "jmeter"
        }
      }

      # No health check for batch jobs - JMeter runs to completion
      # Health checks cause issues because JMeter takes time to start
      # and the process may finish before health checks pass
    }
  ])

  tags = {
    Name = "JMeter Load Test Task"
  }
}

# ECS Task Definition for Result Aggregation
resource "aws_ecs_task_definition" "result_aggregator" {
  family                   = "${local.name_prefix}-result-aggregator"
  requires_compatibilities = ["FARGATE"]
  network_mode             = "awsvpc"
  cpu                      = 4096
  memory                   = 30720
  execution_role_arn       = aws_iam_role.ecs_task_execution.arn
  task_role_arn            = aws_iam_role.ecs_task.arn

  ephemeral_storage {
    size_in_gib = 50
  }

  container_definitions = jsonencode([
    {
      name      = "result-aggregator"
      image     = "${aws_ecr_repository.result_aggregator.repository_url}:latest"
      essential = true

      environment = [
        {
          name  = "AWS_REGION"
          value = local.region
        },
        {
          name  = "S3_BUCKET"
          value = aws_s3_bucket.load_tests.id
        }
      ]

      logConfiguration = {
        logDriver = "awslogs"
        options = {
          "awslogs-group"         = aws_cloudwatch_log_group.result_aggregator.name
          "awslogs-region"        = local.region
          "awslogs-stream-prefix" = "result-aggregator"
        }
      }
    }
  ])

  tags = {
    Name = "Result Aggregator Task"
  }
}

# Security Group for Fargate tasks
resource "aws_security_group" "jmeter" {
  name        = "${local.name_prefix}-jmeter-sg"
  description = "Security group for JMeter Fargate tasks"
  vpc_id      = data.aws_vpc.default.id

  # Outbound traffic to anywhere (needed to reach target API)
  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = {
    Name = "JMeter Fargate Security Group"
  }
}
