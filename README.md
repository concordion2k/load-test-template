# Distributed Load Test Template

Multi-region, AWS-based distributed load testing infrastructure using Apache JMeter, ECS Fargate, and Step Functions. Includes a sample Google Search load test.

## Prerequisites

- Apache JMeter 5.6+ installed
- Java 11+ installed
- AWS CLI configured
- Terraform >= 1.0.0

### Install JMeter

**macOS (Homebrew):**
```bash
brew install jmeter
```

**Download from Apache:**
https://jmeter.apache.org/download_jmeter.cgi

## Sample Test: Google Search

The included test (`tests/google-search-load-test.jmx`) simulates users performing Google searches:

1. **Load Homepage** - Navigate to google.com
2. **Generate Search Query** - Randomly select from 15 predefined queries
3. **Perform Search** - Execute the search
4. **Click Result** - Click a random search result (if available)
5. **Return to Homepage** - Navigate back

Each step includes realistic think times (1-3 seconds).

## Running Tests Locally

### GUI Mode (for debugging)

```bash
jmeter -t tests/google-search-load-test.jmx
```

### Command Line Mode

**Default settings (1 user, 1s ramp-up, 10-min duration):**
```bash
jmeter -n -t tests/google-search-load-test.jmx \
  -l results.jtl \
  -e -o html-report
```

**Custom thread count and duration:**
```bash
jmeter -n -t tests/google-search-load-test.jmx \
  -Jthreads=100 \
  -Jrampup=60 \
  -Jduration=300 \
  -l results.jtl
```

**Test against a different host:**
```bash
jmeter -n -t tests/google-search-load-test.jmx \
  -Jtarget.host="example.com" \
  -l results.jtl
```

### Configuration Parameters

| Parameter | CLI Flag | Default | Description |
|-----------|----------|---------|-------------|
| Threads | `-Jthreads` | 1 | Number of virtual users |
| Ramp-up | `-Jrampup` | 1 | Seconds to start all threads |
| Duration | `-Jduration` | 600 | Test duration in seconds |

---

## AWS Multi-Region Distributed Load Testing

For tests exceeding 5,000 concurrent users, use the AWS-based distributed testing infrastructure. This runs JMeter across multiple ECS Fargate containers in multiple regions, orchestrated by per-region Step Functions and a GitHub Actions workflow.

### Architecture

```mermaid
flowchart TB
    subgraph GH["GitHub Actions"]
        Upload["Upload JMX to S3"]
        StartAll["Start Step Functions<br/>in ALL regions"]
        Poll["Poll all executions"]
        Agg["Run Result Aggregator<br/>in primary region"]
        Download["Download and archive results"]
        Upload --> StartAll --> Poll --> Agg --> Download
    end

    subgraph Primary["us-east-1 - Primary"]
        SF1["Step Functions<br/>(Distributed Map)"]
        ECS1["ECS Fargate<br/>N containers"]
        S3[("S3 Bucket<br/>Test files + Results")]
        ECR[("ECR<br/>Docker images")]
        AggTask["Result Aggregator<br/>ECS Task"]
        SF1 --> ECS1
    end

    subgraph Sat1["Region 2 - Satellite"]
        SF2["Step Functions<br/>(Distributed Map)"]
        ECS2["ECS Fargate<br/>N containers"]
        SF2 --> ECS2
    end

    subgraph Sat2["Region 3 - Satellite"]
        SF3["Step Functions<br/>(Distributed Map)"]
        ECS3["ECS Fargate<br/>N containers"]
        SF3 --> ECS3
    end

    StartAll --> SF1 & SF2 & SF3
    ECS1 & ECS2 & ECS3 -->|"results/{testId}/{region}/"| S3
    ECS2 & ECS3 -->|"pull image"| ECR
    Agg --> AggTask --> S3
    S3 --> Download
```

### Region Configuration

Regions are defined in `config/regions.json`:

```json
{
  "primary_region": "us-east-1",
  "regions": {
    "us-east-1": { "max_containers": 100, "is_primary": true },
    "us-east-2": { "max_containers": 100 },
    "ap-south-1": { "max_containers": 30 }
  }
}
```

### Scaling Capacity

Each container runs with **2 vCPU and 16GB RAM**, optimized for high thread counts. To increase capacity, add more regions to `config/regions.json` or request higher Fargate vCPU quotas:

```bash
./scripts/request-vcpu-quota.sh              # Request 200 vCPU in all regions
./scripts/request-vcpu-quota.sh --vcpus 300  # Custom amount
```

### Task Launch Orchestration

Step Functions use **Distributed Map** mode to launch all containers concurrently. Tasks are launched in staggered batches of 20 every 3 seconds to stay within Fargate's burst launch rate quota.

### Directory Structure

```
config/
  regions.json              # Region configuration
docker/
  jmeter/
    Dockerfile              # JMeter container image
    entrypoint.sh           # Container entrypoint
  result-aggregator/
    Dockerfile              # Aggregator container image
    entrypoint.sh
    index.py                # Report generation logic
    run.py                  # Aggregator runner
terraform/
  primary/                  # Primary region infrastructure
    main.tf, variables.tf, outputs.tf
    s3.tf, ecr.tf, ecs.tf, iam.tf, step-functions.tf
  satellite/                # Satellite region infrastructure
    main.tf, variables.tf, outputs.tf
    ecs.tf, iam.tf, step-functions.tf
scripts/
  deploy.sh                 # Multi-region deployment orchestrator
  request-vcpu-quota.sh     # Request Fargate vCPU quota increases
tests/
  *.jmx                     # JMeter test plans
  load-test.properties      # JMeter properties
```

### Infrastructure Setup

#### 1. Configure GitHub OIDC

Before deploying, update the GitHub OIDC trust policy in `terraform/primary/iam.tf` to match your GitHub organization:

```hcl
# Replace YOUR_ORG with your GitHub org/user
"token.actions.githubusercontent.com:sub": "repo:YOUR_ORG/*:*"
```

#### 2. Initial Deployment (Local - One Time)

```bash
# Set AWS credentials
eval $(aws configure export-credentials --profile <your-profile> --format env)

# Review the plan first
./scripts/deploy.sh --plan

# Deploy all regions
./scripts/deploy.sh
```

The deploy script will:
1. Bootstrap an S3 bucket for terraform state (`load-test-terraform-state-{account_id}`)
2. Deploy the primary region (S3, ECR, ECS, Step Functions, IAM)
3. Capture primary outputs (bucket name, ECR URL, etc.)
4. Deploy each satellite region using primary outputs as variables

**Deploy script options:**

```
./scripts/deploy.sh [OPTIONS]

  --config FILE           Path to regions config (default: config/regions.json)
  --plan                  Run terraform plan instead of apply
  --destroy               Destroy all infrastructure (satellites first, then primary)
  --primary-only          Only deploy the primary region
  --satellite-only REGION Only deploy a specific satellite region
  --auto-approve          Skip terraform apply confirmation prompts
```

#### 3. Build and Push Docker Images

After Terraform outputs the ECR repository URLs, build and push both images.

> **Note for ARM Mac users:** Add `--platform linux/amd64` to the build commands since Fargate runs on x86_64.

```bash
# Get ECR login
aws ecr get-login-password --region us-east-1 | docker login --username AWS --password-stdin <account-id>.dkr.ecr.us-east-1.amazonaws.com

# JMeter container
docker build --platform linux/amd64 -t <account-id>.dkr.ecr.us-east-1.amazonaws.com/jmeter-load-test:latest docker/jmeter/
docker push <account-id>.dkr.ecr.us-east-1.amazonaws.com/jmeter-load-test:latest

# Result Aggregator container
docker build --platform linux/amd64 -t <account-id>.dkr.ecr.us-east-1.amazonaws.com/jmeter-load-test-result-aggregator:latest docker/result-aggregator/
docker push <account-id>.dkr.ecr.us-east-1.amazonaws.com/jmeter-load-test-result-aggregator:latest
```

#### 4. Upload Test File to S3

```bash
aws s3 cp tests/google-search-load-test.jmx s3://<bucket-name>/tests/
```

#### 5. Configure GitHub Secrets

Add these secrets to your GitHub repository:

| Secret | Required | Description |
|--------|----------|-------------|
| `AWS_ROLE_ARN` | Yes | IAM role ARN for load test execution |
| `AWS_TERRAFORM_ROLE_ARN` | Yes | IAM role ARN for terraform CI/CD |
| `LOAD_TEST_S3_BUCKET` | Yes | S3 bucket name from terraform output |

Get the role ARNs from terraform output:
```bash
cd terraform/primary
terraform output github_actions_role_arn
terraform output github_actions_terraform_role_arn
```

### CI/CD Workflows

Three GitHub Actions workflows manage the load testing infrastructure:

#### Distributed Load Tests (`load-tests-distributed.yml`)

Manually triggered workflow that runs multi-region load tests.

Go to **Actions** > **Distributed Load Tests** > **Run workflow**:

| Input | Default | Description |
|-------|---------|-------------|
| users_per_container | 2000 | Virtual users per container |
| rampup | 300 | Ramp-up time in seconds |
| duration | 600 | Test duration in seconds |
| target_host | www.google.com | Target host |
| jmx_file | google-search-load-test.jmx | Test file name |

Container counts are driven by `config/regions.json` - not configurable per-run.

#### Docker Images (`load-test-docker.yml`)

Triggered on changes to `docker/**`:

- **PR to main:** Build both images (no push) to verify they compile
- **Merge to main:** Build and push both images to ECR with `sha` and `latest` tags

#### Terraform Infrastructure (`load-test-terraform.yml`)

Triggered on changes to `terraform/**` or `config/regions.json`:

- **PR to main:** Run `deploy.sh --plan` across all regions
- **Merge to main:** Run `deploy.sh --auto-approve` to apply across all regions

### Viewing Results

Results are stored in S3 under `results/<test-id>/`:

```
results/
  test-20240115-143022/
    us-east-1/
      1/
        results.jtl
        summary.json
        jmeter.log
    us-east-2/
      ...
    combined/
      results.jtl
    report.html               # Interactive HTML report
    summary.json              # Aggregated statistics
```

The **report.html** includes:
- Test configuration (regions, containers per region, threads, ramp-up, duration)
- Overall statistics (total requests, success/error rates, throughput)
- Response time distribution chart
- Per-request breakdown with percentiles (p50, p90, p95, p99)
- Error breakdown by request type and response code

```bash
# Download HTML report
aws s3 cp s3://<bucket>/results/<test-id>/report.html ./

# Download all results
aws s3 cp s3://<bucket>/results/<test-id>/ ./results/ --recursive
```

### Cleanup

To destroy all infrastructure across all regions:

```bash
./scripts/deploy.sh --destroy
```

This destroys satellite regions first, then the primary region.

**Note:** Empty the S3 bucket before destroying, or Terraform will fail.

## Troubleshooting

| Issue | Cause | Solution |
|-------|-------|----------|
| Out of memory | Too many threads | Reduce thread count or use distributed testing |
| Test runs forever | Missing duration parameter | Ensure `-Jduration` is set |
| AWS credentials expired | STS token timeout | Re-run `eval $(aws configure export-credentials ...)` |
| Region STS error | Region not enabled | Enable the region in AWS Console > Account > AWS Regions |
| Terraform "already exists" | State not migrated to S3 | Run `terraform state push -force` with local state file |

### JVM Tuning for High Load

For tests with 2,000+ threads, increase JMeter heap size:

```bash
export JVM_ARGS="-Xms2g -Xmx4g"
jmeter -n -t tests/google-search-load-test.jmx -Jthreads=3000 -l results.jtl
```
