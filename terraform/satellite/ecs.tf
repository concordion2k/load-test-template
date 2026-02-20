# ECS Cluster and Task Definition for Satellite Region

resource "aws_ecs_cluster" "load_test" {
  name = "${local.name_prefix}-cluster"

  setting {
    name  = "containerInsights"
    value = "enabled"
  }

  tags = {
    Name = "Load Test Cluster - Satellite"
  }
}

resource "aws_ecs_cluster_capacity_providers" "load_test" {
  cluster_name = aws_ecs_cluster.load_test.name

  capacity_providers = ["FARGATE", "FARGATE_SPOT"]

  default_capacity_provider_strategy {
    base              = 1
    weight            = 1
    capacity_provider = "FARGATE"
  }
}

# CloudWatch Log Group for JMeter containers
resource "aws_cloudwatch_log_group" "jmeter" {
  name              = "/ecs/${local.name_prefix}/jmeter"
  retention_in_days = var.log_retention_days

  tags = {
    Name = "JMeter Container Logs - Satellite"
  }
}

# ECS Task Definition - pulls image from primary region ECR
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
      image     = "${var.primary_ecr_repository_url}:latest"
      essential = true

      environment = [
        {
          name  = "AWS_REGION"
          value = local.region
        },
        {
          name  = "S3_REGION"
          value = var.primary_region
        },
        {
          name  = "S3_BUCKET"
          value = var.primary_s3_bucket_name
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
    }
  ])

  tags = {
    Name = "JMeter Load Test Task - Satellite"
  }
}

# Security Group for Fargate tasks
resource "aws_security_group" "jmeter" {
  name        = "${local.satellite_prefix}-jmeter-sg"
  description = "Security group for JMeter Fargate tasks (satellite)"
  vpc_id      = data.aws_vpc.default.id

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = {
    Name = "JMeter Fargate Security Group - Satellite"
  }
}
