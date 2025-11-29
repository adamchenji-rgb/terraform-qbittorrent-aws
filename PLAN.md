# Migration Plan: EC2 to AWS Lambda for Torrent Downloading

## Executive Summary

Migrate from EC2-based qBittorrent/rTorrent setup to a serverless AWS Lambda architecture for downloading torrents from magnet links and storing them in S3.

## Current Architecture Analysis

### What We Have Now:
- **EC2 Instance**: t3.medium Ubuntu instance with 40GB storage
- **Application**: qBittorrent running in Docker container
- **Provisioning**: Ansible playbook for setup
- **Access**: SSH access via key pair
- **Networking**: Security group with SSH (port 22), qBittorrent WebUI (port 8080), and torrent ports (6881)

### Limitations for Lambda Migration:
- **15-minute timeout**: Lambda functions have a maximum execution time of 15 minutes
- **Storage constraints**: Lambda has limited ephemeral storage (/tmp directory, max 10GB)
- **Protocol challenges**: BitTorrent protocol requires persistent connections and peer discovery
- **Network complexity**: Lambda functions are not ideal for P2P networking

## Proposed Architecture

### Architecture Overview

```
Magnet Links File (S3) 
    ↓
EventBridge/S3 Event Trigger
    ↓
Lambda Function (Orchestrator)
    ↓
    ├─→ Start ECS Fargate Task (Torrent Downloader)
    │       ↓
    │   Downloads to EFS
    │       ↓
    │   Lambda (Upload to S3) or ECS task uploads directly
    ↓
S3 Bucket (Final Storage)
```

### Recommended Hybrid Approach

Since torrenting requires:
1. **Long-running connections** (often hours for large files)
2. **P2P networking** (bidirectional communication)
3. **Stateful sessions** (tracker communication, peer management)

**Best Solution: Lambda + ECS Fargate + EFS**

#### Why Not Pure Lambda?
- Torrents can take hours to download (Lambda max: 15 minutes)
- P2P protocols need persistent connections
- Lambda networking is designed for HTTP/client-server, not P2P

#### Hybrid Architecture Components:

1. **S3 Bucket (Input)**: Store `magnet-links.txt` file
2. **Lambda (Orchestrator)**: 
   - Triggered by S3 file upload or EventBridge schedule
   - Reads magnet links from file
   - Spawns ECS Fargate tasks for each torrent
   - Monitors task completion
   
3. **ECS Fargate Tasks**: 
   - Run containerized torrent client (aria2, transmission-cli, or custom Python torrent client)
   - Mount EFS for temporary storage
   - Download torrents
   - Upload completed files to S3
   - Auto-shutdown on completion

4. **EFS (Shared Storage)**: 
   - Temporary storage for downloads
   - Shared between ECS tasks and optional Lambda cleanup

5. **S3 Bucket (Output)**: Store completed downloads

6. **DynamoDB Table**: Track torrent status, progress, metadata

7. **CloudWatch**: Logging and monitoring

8. **EventBridge**: Optional scheduled triggers for batch processing

## Detailed Component Design

### 1. Input System

**S3 Bucket: `torrent-magnet-links`**
- Structure:
  ```
  magnet-links/
    ├── pending/magnet-links-{timestamp}.txt
    ├── processing/magnet-links-{timestamp}.txt
    └── completed/magnet-links-{timestamp}.txt
  ```

**Magnet Links File Format** (`magnet-links.txt`):
```json
[
  {
    "id": "torrent-001",
    "magnet": "magnet:?xt=urn:btih:...",
    "priority": "high",
    "output_path": "folder1/"
  },
  {
    "id": "torrent-002", 
    "magnet": "magnet:?xt=urn:btih:...",
    "priority": "normal",
    "output_path": "folder2/"
  }
]
```

### 2. Lambda Orchestrator Function

**Function: `torrent-orchestrator`**
- **Runtime**: Python 3.11
- **Memory**: 512 MB
- **Timeout**: 5 minutes
- **Trigger**: S3 event notification on file upload

**Responsibilities**:
- Parse magnet links file from S3
- Validate magnet link format
- Create DynamoDB records for tracking
- Spawn ECS Fargate tasks (one per torrent or batched)
- Move file from `pending/` to `processing/`
- Return task ARNs and tracking IDs

**IAM Permissions**:
- S3: GetObject, PutObject, DeleteObject
- ECS: RunTask, DescribeTasks
- DynamoDB: PutItem, UpdateItem
- CloudWatch Logs: CreateLogGroup, CreateLogStream, PutLogEvents
- EFS: ClientMount (if needed)
- EC2: DescribeNetworkInterfaces (for VPC integration)

### 3. ECS Fargate Task

**Container Image**: Custom Docker image based on Alpine/Ubuntu
- Base: `python:3.11-slim` or `alpine:latest`
- Torrent Client: `aria2c`, `transmission-cli`, or Python `libtorrent`
- AWS SDK: `boto3` for S3 upload
- Utilities: `jq`, `curl`, `aws-cli`

**Task Definition**:
- **CPU**: 512-1024 (.5-1 vCPU)
- **Memory**: 2048-4096 MB
- **Storage**: EFS mount for downloads
- **Network**: VPC with NAT Gateway for internet access
- **IAM Role**: S3 write, DynamoDB update, CloudWatch logs

**Container Logic**:
1. Receive magnet link via environment variable or command
2. Download torrent using aria2c/transmission
3. Monitor download progress → update DynamoDB
4. On completion: upload to S3, update DynamoDB
5. Clean up EFS temporary files
6. Exit (task auto-terminates)

**Dockerfile Example**:
```dockerfile
FROM python:3.11-slim

RUN apt-get update && apt-get install -y \
    aria2 \
    curl \
    && rm -rf /var/lib/apt/lists/*

COPY download_torrent.py /app/
COPY requirements.txt /app/
RUN pip install -r /app/requirements.txt

WORKDIR /app
CMD ["python", "download_torrent.py"]
```

### 4. Shared Storage (EFS)

**EFS File System**: `torrent-downloads-efs`
- **Performance Mode**: General Purpose or Max I/O (depending on concurrent tasks)
- **Throughput Mode**: Bursting or Provisioned
- **Lifecycle Policy**: Transition to IA after 7 days
- **Mount Targets**: One per subnet in VPC

**Directory Structure**:
```
/mnt/efs/
  ├── downloads/
  │     ├── torrent-001/
  │     ├── torrent-002/
  │     └── ...
  └── metadata/
        ├── torrent-001.json
        └── ...
```

### 5. Output Storage

**S3 Bucket: `torrent-downloads-output`**
- **Versioning**: Enabled
- **Lifecycle Rules**: 
  - Transition to S3 Glacier after 90 days (optional)
  - Delete after 365 days (optional)
- **Encryption**: AES-256 or KMS
- **Structure**:
  ```
  downloads/
    ├── 2025/10/31/
    │     ├── torrent-001/file1.mp4
    │     └── torrent-001/file2.srt
    └── 2025/11/01/
          └── torrent-002/video.mkv
  ```

### 6. State Management

**DynamoDB Table**: `torrent-downloads`

**Schema**:
```json
{
  "torrent_id": "STRING (Partition Key)",
  "timestamp": "NUMBER (Sort Key)",
  "magnet_link": "STRING",
  "status": "STRING (pending|downloading|completed|failed)",
  "progress_percent": "NUMBER",
  "ecs_task_arn": "STRING",
  "s3_output_path": "STRING",
  "file_size_bytes": "NUMBER",
  "download_speed": "STRING",
  "created_at": "STRING (ISO8601)",
  "updated_at": "STRING (ISO8601)",
  "completed_at": "STRING (ISO8601)",
  "error_message": "STRING"
}
```

**Indexes**:
- GSI on `status` for querying by status
- GSI on `created_at` for time-based queries

### 7. Monitoring & Status Lambda

**Function: `torrent-status-checker`**
- **Trigger**: EventBridge rule (every 5 minutes)
- **Purpose**: 
  - Query ECS tasks for running downloads
  - Update DynamoDB with latest status
  - Send notifications on completion/failure
  - Clean up stale EFS files

### 8. Optional: Progress Tracking

**Lambda Function: `torrent-progress-updater`**
- Invoked by ECS task or via EventBridge
- Reads progress from EFS metadata files
- Updates DynamoDB with real-time progress

## Infrastructure as Code Structure

### Proposed Terraform File Structure

```
torrent/
├── lambda.tf                    # Lambda functions
├── ecs.tf                       # ECS cluster, task definitions, services
├── efs.tf                       # EFS file system, mount targets
├── s3.tf                        # S3 buckets for input/output
├── dynamodb.tf                  # DynamoDB table for tracking
├── vpc.tf                       # VPC, subnets, NAT gateway, security groups
├── iam.tf                       # IAM roles and policies
├── eventbridge.tf               # EventBridge rules for triggers
├── cloudwatch.tf                # CloudWatch log groups, alarms
├── variables.tf                 # Variables
├── outputs.tf                   # Outputs
├── providers.tf                 # Provider configuration
│
├── lambda/
│   ├── orchestrator/
│   │   ├── handler.py
│   │   ├── requirements.txt
│   │   └── ...
│   └── status-checker/
│       ├── handler.py
│       └── requirements.txt
│
├── docker/
│   ├── Dockerfile
│   ├── download_torrent.py
│   ├── requirements.txt
│   └── entrypoint.sh
│
└── settings/
    └── default.tfvars
```

### Key Terraform Resources

#### Lambda Resources
- `aws_lambda_function.torrent_orchestrator`
- `aws_lambda_function.torrent_status_checker`
- `aws_lambda_permission` (for S3 trigger)
- `aws_cloudwatch_log_group` (for Lambda logs)

#### ECS Resources
- `aws_ecs_cluster.torrent_cluster`
- `aws_ecs_task_definition.torrent_downloader`
- `aws_ecr_repository.torrent_downloader` (for Docker image)

#### Storage Resources
- `aws_s3_bucket.magnet_links_input`
- `aws_s3_bucket.downloads_output`
- `aws_s3_bucket_notification` (for Lambda trigger)
- `aws_efs_file_system.downloads`
- `aws_efs_mount_target` (one per subnet)
- `aws_dynamodb_table.torrent_downloads`

#### Network Resources
- `aws_vpc.torrent_vpc`
- `aws_subnet.private_subnets`
- `aws_subnet.public_subnets`
- `aws_nat_gateway.nat`
- `aws_internet_gateway.igw`
- `aws_route_table` (public and private)
- `aws_security_group.ecs_tasks`
- `aws_security_group.efs`
- `aws_security_group.lambda` (if VPC-enabled)

#### IAM Resources
- `aws_iam_role.lambda_orchestrator_role`
- `aws_iam_role.ecs_task_execution_role`
- `aws_iam_role.ecs_task_role`
- `aws_iam_policy` (various policies)
- `aws_iam_role_policy_attachment` (attachments)

#### EventBridge Resources
- `aws_cloudwatch_event_rule.status_checker_schedule`
- `aws_cloudwatch_event_target.status_checker`

## Workflow

### Workflow Diagram

```
1. User uploads magnet-links.json to S3 (pending/)
        ↓
2. S3 Event triggers Lambda Orchestrator
        ↓
3. Lambda reads file, validates magnet links
        ↓
4. Lambda creates DynamoDB entries (status: pending)
        ↓
5. Lambda spawns ECS Fargate task(s)
        ↓
6. ECS Task starts container with torrent client
        ↓
7. Container downloads torrent to EFS
        ↓  (periodic updates)
8. Container updates DynamoDB with progress
        ↓
9. On completion: Container uploads to S3
        ↓
10. Container updates DynamoDB (status: completed)
        ↓
11. Container cleans up EFS files
        ↓
12. ECS Task terminates
        ↓
13. Status Checker Lambda (runs every 5 min) verifies completion
        ↓
14. Optional: SNS notification on completion
```

### Step-by-Step Process

1. **Upload Magnet Links**:
   ```bash
   aws s3 cp magnet-links.json s3://torrent-magnet-links/pending/
   ```

2. **Lambda Orchestrator Triggered**:
   - Reads `magnet-links.json`
   - Validates each entry
   - Creates DynamoDB record for each torrent
   - Launches ECS Fargate task with environment variables:
     ```
     TORRENT_ID=torrent-001
     MAGNET_LINK=magnet:?xt=urn:btih:...
     S3_OUTPUT_BUCKET=torrent-downloads-output
     S3_OUTPUT_PREFIX=downloads/2025/10/31/
     ```

3. **ECS Task Execution**:
   ```python
   # Pseudo-code for download_torrent.py
   import os
   import boto3
   import libtorrent as lt
   
   torrent_id = os.environ['TORRENT_ID']
   magnet_link = os.environ['MAGNET_LINK']
   s3_bucket = os.environ['S3_OUTPUT_BUCKET']
   
   # Download torrent to EFS
   download_dir = f'/mnt/efs/downloads/{torrent_id}'
   
   # Start download
   session = lt.session()
   params = {'save_path': download_dir}
   handle = lt.add_magnet_uri(session, magnet_link, params)
   
   # Monitor progress, update DynamoDB
   while not handle.is_seed():
       status = handle.status()
       progress = status.progress * 100
       update_dynamodb(torrent_id, progress)
       time.sleep(30)
   
   # Upload to S3
   for root, dirs, files in os.walk(download_dir):
       for file in files:
           s3.upload_file(file_path, s3_bucket, s3_key)
   
   # Update DynamoDB
   update_dynamodb(torrent_id, status='completed')
   
   # Cleanup
   shutil.rmtree(download_dir)
   ```

4. **Status Monitoring**:
   - EventBridge triggers status checker every 5 minutes
   - Queries DynamoDB for active downloads
   - Checks ECS task status
   - Updates DynamoDB if task failed
   - Sends SNS notification on completion

5. **Access Downloads**:
   ```bash
   aws s3 ls s3://torrent-downloads-output/downloads/
   aws s3 cp s3://torrent-downloads-output/downloads/2025/10/31/torrent-001/ . --recursive
   ```

## Cost Estimation

### Monthly Cost Breakdown (Assumptions: 100GB downloads/month, 50 torrents)

| Service | Usage | Estimated Cost |
|---------|-------|----------------|
| **ECS Fargate** | 50 tasks × 2 hours avg × $0.04/vCPU-hour | ~$4.00 |
| **EFS** | 100 GB storage × $0.30/GB-month | $30.00 |
| **S3 Storage** | 100 GB × $0.023/GB | $2.30 |
| **S3 Requests** | Uploads/downloads | $0.50 |
| **Lambda** | Orchestrator + Status Checker | $0.20 |
| **DynamoDB** | On-demand, 50 writes, 500 reads | $0.50 |
| **Data Transfer** | 100 GB out | $9.00 |
| **NAT Gateway** | $0.045/hour + data | $32.40 |
| **CloudWatch Logs** | 1 GB logs | $0.50 |
| **Total** | | **~$79.40/month** |

### Cost Optimization Options:
- **Remove NAT Gateway**: Use VPC Endpoints for S3/DynamoDB (~$7/month savings of NAT data, but still $32/month for NAT Gateway itself - consider S3 Gateway Endpoint which is free)
- **EFS Lifecycle**: Move to IA after 7 days (save 50%+ on EFS)
- **S3 Lifecycle**: Transition to Glacier for archival
- **Reserved Fargate**: For predictable workloads
- **Spot Tasks**: Use Fargate Spot for cost savings (up to 70% cheaper)

### Comparison with Current EC2:
- **Current EC2**: t3.medium = ~$30/month (24/7) + EBS 40GB = ~$4 = **~$34/month**
- **New Serverless**: **~$79/month** (with NAT) or **~$47/month** (optimized)

**Note**: If torrents run <4 hours/day, serverless is competitive. For 24/7 downloading, EC2 may be cheaper unless optimized with Spot instances and no NAT Gateway.

## Migration Steps

### Phase 1: Infrastructure Setup (Week 1)

1. **Create VPC & Networking**
   - Create Terraform files: `vpc.tf`
   - VPC with public/private subnets
   - NAT Gateway or VPC Endpoints
   - Security groups for ECS, EFS, Lambda

2. **Create Storage Resources**
   - Create Terraform files: `s3.tf`, `efs.tf`, `dynamodb.tf`
   - S3 buckets (input, output)
   - EFS file system with mount targets
   - DynamoDB table

3. **Build Docker Image**
   - Create `Dockerfile` with torrent client
   - Write `download_torrent.py` script
   - Build and push to ECR
   - Test locally with Docker

4. **Create ECS Resources**
   - Create Terraform file: `ecs.tf`
   - ECS cluster
   - Task definition referencing ECR image
   - IAM roles for task execution and task role

### Phase 2: Lambda Development (Week 2)

5. **Develop Lambda Functions**
   - Create `lambda/orchestrator/handler.py`
   - Create `lambda/status-checker/handler.py`
   - Implement magnet link parsing
   - Implement ECS task spawning logic
   - Implement DynamoDB operations

6. **Deploy Lambda Infrastructure**
   - Create Terraform file: `lambda.tf`, `iam.tf`
   - Lambda functions
   - IAM roles and policies
   - S3 event notifications

7. **Set Up Monitoring**
   - Create Terraform file: `eventbridge.tf`, `cloudwatch.tf`
   - EventBridge rules
   - CloudWatch log groups
   - Optional: SNS topics for notifications
   - Optional: CloudWatch alarms

### Phase 3: Testing (Week 3)

8. **Unit Testing**
   - Test Lambda functions locally
   - Test Docker container locally
   - Test magnet link file parsing

9. **Integration Testing**
   - Deploy to test environment
   - Upload sample magnet links file
   - Verify ECS task spawning
   - Verify download to EFS
   - Verify S3 upload
   - Verify DynamoDB tracking

10. **End-to-End Testing**
    - Test with real torrents
    - Test concurrent downloads
    - Test error handling (invalid magnet, network issues)
    - Test cleanup processes
    - Verify costs

### Phase 4: Migration & Cleanup (Week 4)

11. **Data Migration**
    - If needed, migrate existing downloads from EC2 to S3
    - Document new process for users

12. **Cutover**
    - Update documentation
    - Deploy to production
    - Monitor for issues

13. **Decommission EC2**
    - Backup any remaining data
    - Terminate EC2 instance
    - Delete EBS volumes
    - Delete security groups
    - Remove EC2-related Terraform code

## Risks & Mitigations

### Risks

1. **15-Minute Lambda Timeout**
   - **Risk**: Lambda cannot complete long-running downloads
   - **Mitigation**: Use ECS Fargate for actual downloads (already in design)

2. **EFS Costs**
   - **Risk**: EFS storage costs can grow if not cleaned up
   - **Mitigation**: Implement aggressive cleanup in ECS tasks, use EFS lifecycle policies

3. **NAT Gateway Costs**
   - **Risk**: NAT Gateway is expensive ($32/month + data transfer)
   - **Mitigation**: Use VPC Endpoints for S3/DynamoDB, consider alternatives

4. **P2P Protocol Limitations**
   - **Risk**: AWS networking may not be optimal for P2P
   - **Mitigation**: Use Fargate with proper networking, consider using seedboxes or VPN

5. **Large File Handling**
   - **Risk**: Very large torrents (100GB+) may fill EFS or take too long
   - **Mitigation**: Set file size limits, use larger EFS, stream uploads to S3

6. **Concurrent Task Limits**
   - **Risk**: ECS/Fargate has task limits per account
   - **Mitigation**: Request limit increases, implement queuing

7. **Torrent Client Reliability**
   - **Risk**: Torrent client may crash or fail
   - **Mitigation**: Implement retry logic, use stable clients (aria2, transmission)

### Mitigations Summary

- Use ECS Fargate for long-running downloads
- Implement automatic cleanup of EFS
- Use VPC Endpoints instead of NAT Gateway where possible
- Implement retry and error handling
- Set up CloudWatch alarms for failures
- Use DynamoDB to track all operations
- Implement proper logging

## Alternative Architectures Considered

### Option 1: Pure Lambda (NOT RECOMMENDED)
- **Pros**: Simplest, lowest cost for short jobs
- **Cons**: 15-min timeout, no P2P support, limited storage
- **Verdict**: Not feasible for torrents

### Option 2: Lambda + Step Functions + EC2 Spot Instances
- **Pros**: Cost-effective, Step Functions for orchestration
- **Cons**: More complex, EC2 startup overhead
- **Verdict**: Viable but more complex than ECS

### Option 3: Lambda + AWS Batch + EC2 Spot
- **Pros**: Designed for batch jobs, cost-effective
- **Cons**: Complexity, EC2 overhead
- **Verdict**: Good alternative to ECS Fargate

### Option 4: ECS Fargate + EventBridge (Recommended)
- **Pros**: Serverless compute, no EC2 management, good for long tasks
- **Cons**: More expensive than pure Lambda or Spot instances
- **Verdict**: **Best balance of simplicity and capability**

### Option 5: Keep EC2 but add S3 sync
- **Pros**: Minimal changes, proven to work
- **Cons**: Always-on costs, manual management
- **Verdict**: Valid if cost is primary concern and always-on downloading needed

## Recommendations

### Primary Recommendation: **ECS Fargate + Lambda Orchestrator**

**Reasons**:
1. ✅ Handles long-running downloads (no 15-min limit)
2. ✅ Serverless (no EC2 to manage)
3. ✅ Auto-scaling (spawn tasks on demand)
4. ✅ Proper P2P networking support
5. ✅ Pay only for actual download time
6. ✅ Integrates well with S3, DynamoDB
7. ✅ CloudWatch monitoring built-in

### Secondary Recommendation (Cost-Optimized): **ECS with Fargate Spot**

Same as primary but use Fargate Spot for:
- Up to 70% cost savings
- Acceptable for non-critical downloads
- Handles interruptions gracefully

### Fallback Recommendation: **Enhanced EC2 with Auto-Scaling**

If serverless proves too expensive:
- Keep EC2 but use Auto Scaling Group
- Use spot instances (save 70%)
- Auto-start on S3 upload event
- Auto-shutdown when idle
- Add S3 sync to automatically upload completed downloads

## Next Steps

1. **Review this plan** and provide feedback
2. **Approve architecture** or suggest modifications
3. **Estimate usage patterns** (torrents/month, file sizes, download times)
4. **Decide on cost tolerance** (pure cost vs. convenience)
5. **Begin Phase 1** implementation if approved

## Questions to Answer Before Implementation

1. **Average torrent size**: How large are typical downloads? (affects EFS sizing)
2. **Download frequency**: How many torrents per day/week?
3. **Concurrent downloads**: How many simultaneous downloads needed?
4. **Retention requirements**: How long to keep files in S3?
5. **Privacy requirements**: Do we need VPN/seedbox integration?
6. **Budget constraints**: What's the acceptable monthly cost?
7. **Legal compliance**: Are all torrents legal content? (affects architecture decisions)

## Conclusion

Migrating from EC2 to a pure Lambda solution is **not feasible** for torrent downloading due to Lambda's 15-minute timeout and P2P protocol requirements. 

The **recommended approach** is a **hybrid serverless architecture** using:
- **Lambda** for orchestration and monitoring
- **ECS Fargate** for actual torrent downloading
- **EFS** for temporary storage
- **S3** for permanent storage
- **DynamoDB** for state tracking

This provides a good balance between serverless benefits (no EC2 management, auto-scaling, pay-per-use) while handling the technical requirements of P2P torrenting.

**Estimated timeline**: 3-4 weeks
**Estimated monthly cost**: $47-79 (optimized vs. standard)
**Maintenance**: Low (serverless, auto-scaling)

---

*Document created: October 31, 2025*
*Status: Draft - Pending Approval*
