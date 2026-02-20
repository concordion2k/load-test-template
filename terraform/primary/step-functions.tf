# Step Functions State Machine for Orchestrating Distributed Load Tests

resource "aws_sfn_state_machine" "load_test" {
  name     = "${local.name_prefix}-orchestrator"
  role_arn = aws_iam_role.step_functions.arn

  definition = jsonencode({
    Comment = "Orchestrate distributed JMeter load tests across multiple Fargate containers"
    StartAt = "ValidateInput"

    States = {
      ValidateInput = {
        Type = "Pass"
        Parameters = {
          "testId.$"             = "$.testId"
          "jmxFile.$"            = "$.jmxFile"
          "containers.$"         = "$.containers"
          "usersPerContainer.$"  = "$.usersPerContainer"
          "duration.$"           = "$.duration"
          "rampup.$"             = "$.rampup"
          "targetHost.$"         = "$.targetHost"
          "adminEmail.$"         = "States.Format('{}', $.adminEmail)"
          "adminPassword.$"      = "States.Format('{}', $.adminPassword)"
          "resultPrefix.$"       = "$.resultPrefix"
          "bucket"               = aws_s3_bucket.load_tests.id
        }
        Next = "GenerateContainerIndexes"
      }

      GenerateContainerIndexes = {
        Type = "Pass"
        Parameters = {
          "testId.$"             = "$.testId"
          "jmxFile.$"            = "$.jmxFile"
          "containers.$"         = "$.containers"
          "usersPerContainer.$"  = "$.usersPerContainer"
          "duration.$"           = "$.duration"
          "rampup.$"             = "$.rampup"
          "targetHost.$"         = "$.targetHost"
          "adminEmail.$"         = "$.adminEmail"
          "adminPassword.$"      = "$.adminPassword"
          "resultPrefix.$"      = "$.resultPrefix"
          "bucket.$"             = "$.bucket"
          "containerIndexes.$"   = "States.ArrayRange(1, $.containers, 1)"
        }
        Next = "LaunchContainers"
      }

      LaunchContainers = {
        Type           = "Map"
        ItemsPath      = "$.containerIndexes"
        MaxConcurrency = var.max_containers
        Label          = "LaunchContainers"

        ItemSelector = {
          "containerIndex.$"     = "$$.Map.Item.Value"
          "testId.$"             = "$.testId"
          "jmxFile.$"            = "$.jmxFile"
          "usersPerContainer.$"  = "$.usersPerContainer"
          "duration.$"           = "$.duration"
          "rampup.$"             = "$.rampup"
          "targetHost.$"         = "$.targetHost"
          "adminEmail.$"         = "$.adminEmail"
          "adminPassword.$"      = "$.adminPassword"
          "bucket.$"             = "$.bucket"
          "totalContainers.$"    = "$.containers"
          "resultPrefix.$"       = "$.resultPrefix"
        }

        ItemProcessor = {
          ProcessorConfig = {
            Mode          = "DISTRIBUTED"
            ExecutionType = "STANDARD"
          }

          StartAt = "StaggerLaunch"
          States = {
            # Stagger task launches in batches of 20 to stay within
            # Fargate's burst launch rate (100/s) and sustained rate (20/s).
            # All tasks still run concurrently — they just start 3s apart per batch.
            StaggerLaunch = {
              Type = "Choice"
              Choices = [
                {
                  Variable              = "$.containerIndex"
                  NumericLessThanEquals  = 20
                  Next                  = "RunJMeterTask"
                },
                {
                  Variable              = "$.containerIndex"
                  NumericLessThanEquals  = 40
                  Next                  = "WaitBatch2"
                },
                {
                  Variable              = "$.containerIndex"
                  NumericLessThanEquals  = 60
                  Next                  = "WaitBatch3"
                },
                {
                  Variable              = "$.containerIndex"
                  NumericLessThanEquals  = 80
                  Next                  = "WaitBatch4"
                }
              ]
              Default = "WaitBatch5"
            }

            WaitBatch2 = {
              Type    = "Wait"
              Seconds = 3
              Next    = "RunJMeterTask"
            }

            WaitBatch3 = {
              Type    = "Wait"
              Seconds = 6
              Next    = "RunJMeterTask"
            }

            WaitBatch4 = {
              Type    = "Wait"
              Seconds = 9
              Next    = "RunJMeterTask"
            }

            WaitBatch5 = {
              Type    = "Wait"
              Seconds = 12
              Next    = "RunJMeterTask"
            }

            RunJMeterTask = {
              Type     = "Task"
              Resource = "arn:aws:states:::ecs:runTask.sync"
              Parameters = {
                Cluster        = aws_ecs_cluster.load_test.arn
                TaskDefinition = aws_ecs_task_definition.jmeter.arn
                LaunchType     = "FARGATE"

                NetworkConfiguration = {
                  AwsvpcConfiguration = {
                    Subnets        = data.aws_subnets.default.ids
                    SecurityGroups = [aws_security_group.jmeter.id]
                    AssignPublicIp = "ENABLED"
                  }
                }

                Overrides = {
                  ContainerOverrides = [
                    {
                      Name = "jmeter"
                      Environment = [
                        {
                          Name  = "TEST_ID"
                          "Value.$" = "$.testId"
                        },
                        {
                          Name  = "JMX_FILE"
                          "Value.$" = "$.jmxFile"
                        },
                        {
                          Name  = "THREADS"
                          "Value.$" = "States.Format('{}', $.usersPerContainer)"
                        },
                        {
                          Name  = "DURATION"
                          "Value.$" = "States.Format('{}', $.duration)"
                        },
                        {
                          Name  = "RAMPUP"
                          "Value.$" = "States.Format('{}', $.rampup)"
                        },
                        {
                          Name  = "TARGET_HOST"
                          "Value.$" = "$.targetHost"
                        },
                        {
                          Name  = "S3_BUCKET"
                          "Value.$" = "$.bucket"
                        },
                        {
                          Name  = "CONTAINER_INDEX"
                          "Value.$" = "States.Format('{}', $.containerIndex)"
                        },
                        {
                          Name  = "RESULT_PREFIX"
                          "Value.$" = "$.resultPrefix"
                        },
                        {
                          Name  = "ADMIN_EMAIL"
                          "Value.$" = "$.adminEmail"
                        },
                        {
                          Name  = "ADMIN_PASSWORD"
                          "Value.$" = "$.adminPassword"
                        }
                      ]
                    }
                  ]
                }
              }
              ResultSelector = {
                "taskArn.$"       = "$.TaskArn"
                "lastStatus.$"    = "$.LastStatus"
              }
              ResultPath = "$.taskResult"
              End        = true

              Retry = [
                {
                  ErrorEquals     = ["States.TaskFailed"]
                  IntervalSeconds = 10
                  MaxAttempts     = 2
                  BackoffRate     = 2
                }
              ]

              Catch = [
                {
                  ErrorEquals = ["States.ALL"]
                  ResultPath  = "$.error"
                  Next        = "TaskFailed"
                }
              ]
            }

            TaskFailed = {
              Type = "Pass"
              Parameters = {
                "containerIndex.$" = "$.containerIndex"
                "error.$"          = "$.error"
                "status"           = "FAILED"
              }
              End = true
            }
          }
        }

        ResultPath = null
        Next       = "TestComplete"

        Catch = [
          {
            ErrorEquals = ["States.ALL"]
            ResultPath  = "$.mapError"
            Next        = "TestFailed"
          }
        ]
      }

      TestComplete = {
        Type = "Succeed"
      }

      TestFailed = {
        Type  = "Fail"
        Error = "LoadTestFailed"
        Cause = "One or more containers failed to complete the load test"
      }
    }
  })

  logging_configuration {
    log_destination        = "${aws_cloudwatch_log_group.step_functions.arn}:*"
    include_execution_data = true
    level                  = "ALL"
  }

  tags = {
    Name = "Load Test Orchestrator"
  }
}

# CloudWatch Log Group for Step Functions
resource "aws_cloudwatch_log_group" "step_functions" {
  name              = "/aws/states/${local.name_prefix}-orchestrator"
  retention_in_days = var.log_retention_days

  tags = {
    Name = "Load Test Orchestrator Logs"
  }
}
