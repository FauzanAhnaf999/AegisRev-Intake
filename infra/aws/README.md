# AegisRev + OrderBridge on AWS

This Terraform option provisions a private AWS deployment path for the AegisRev intake API and OrderBridge SQS consumer. It uses ECS Fargate, private RDS PostgreSQL, SQS with a dead-letter queue, Secrets Manager, ECR, and a public HTTPS Application Load Balancer for AegisRev. It does not provision OpsLens or RelayOps.

**This configuration is not deployed or cloud-verified.** It is a deployment template for later review in a disposable AWS account. It assumes the AegisRev AWS SQS publisher and the OrderBridge SQS polling adapter are available in the images you provide. The queue contract is `aegisrev-order-accepted` → `orderbridge-order-accepted-dlq`; AegisRev receives `OUTBOX_PROVIDER=aws-sqs` and `SQS_QUEUE_URL`, and OrderBridge receives `SQS_QUEUE_URL`.

## Account and cost warning

Do not assume this stack fits the AWS no-card Free plan. The public ALB, NAT Gateway, RDS PostgreSQL, Fargate tasks, storage, and network transfer can require a Paid plan and incur charges. Charges begin when you apply the infrastructure, even while `deploy_services=false`; RDS, NAT Gateway, and related resources are billable. Review current regional prices before applying:

- [Amazon RDS pricing](https://aws.amazon.com/rds/postgresql/pricing/)
- [Application Load Balancer pricing](https://aws.amazon.com/elasticloadbalancing/pricing/)
- [NAT Gateway pricing](https://aws.amazon.com/vpc/pricing/)
- [Amazon ECS pricing](https://aws.amazon.com/ecs/pricing/)

The default `enable_stack=false` creates no AWS resources. The template uses a single NAT Gateway and single-AZ RDS by default to limit demo cost; neither is a high-availability production topology. Enable Multi-AZ and per-AZ egress for a production service only after reviewing its availability and cost requirements. Set AWS Budgets and billing alerts before applying.

## Security and state

- Terraform uses the AWS provider credential chain; it creates no access keys or static AWS credentials. Prefer IAM Identity Center / AWS SSO (`aws configure sso`, then `aws sso login`).
- ECS tasks run in private subnets without public IPs. Only the ALB is public; it redirects HTTP to HTTPS and routes only the signed webhook and authenticated operation-status paths. An ACM certificate in the selected region is required before enabling services.
- RDS has no public address, requires TLS, uses encrypted storage, automated backups, and an AWS-managed master password. Application tasks never receive the master credential.
- Runtime IAM roles are separate: AegisRev can only send to the accepted-orders queue; OrderBridge can only receive/delete/change visibility/read attributes on that queue. ECS execution roles can pull their own ECR image, write to their own log group, and read only the app's named secrets.
- Secret containers are created without secret versions. Add app database passwords, the 32-byte-minimum webhook secret, and a distinct status API token out-of-band through Secrets Manager after creating restricted application database users. Do not add plaintext values to Terraform variables, plans, state, or source control.
- Terraform state is local unless you configure a remote backend before `terraform init`. Use an encrypted, access-restricted remote state backend with locking for shared use. Keep `.tfstate`, plans, and real `.tfvars` out of Git.

The ALB target health check uses the status route's expected `401` response as a process-liveness check; the service authenticates before querying PostgreSQL. It does not prove database readiness. Add a dedicated readiness check before using this as an operational production health signal.

## Prerequisites

- A disposable AWS account/region with billing enabled and permission to create VPC, NAT, RDS, SQS, ECR, ECS, IAM, Secrets Manager, CloudWatch Logs, and ALB resources.
- AWS CLI v2, Terraform 1.10+, and Docker.
- A domain and validated ACM certificate in the same region if you later enable the public service.
- A private way to initialize the database, create restricted `aegisrev_app` and `orderbridge_app` users, and apply each app's migrations. This folder does not create a bastion or run migrations automatically.

## Provision in stages

1. Sign in through AWS SSO and create a local variables file:

   ```powershell
   aws configure sso
   aws sso login --profile YOUR_PROFILE
   $env:AWS_PROFILE = "YOUR_PROFILE"
   Copy-Item terraform.tfvars.example terraform.tfvars
   ```

2. Set `enable_stack = true`; keep `deploy_services = false`. Review the complete cost-bearing plan before applying:

   ```sh
   terraform init
   terraform fmt -check -recursive
   terraform validate
   terraform plan -out=tfplan
   terraform apply tfplan
   ```

   Terraform creates the network, private database, queues, ECR repositories, secret containers, ECS cluster, IAM roles, and log groups. It creates no running Fargate task at this stage.

3. Build and push immutable image tags to the ECR repository URLs from Terraform outputs. Run the app migration scripts using your approved private database access process. Create each app's restricted DB role and database password separately; do not use the RDS master user in an app task. The initial database is `aegisrev`; create `orderbridge` separately. Add each app password and the AegisRev webhook/status credentials as Secrets Manager secret versions.

   Clone the OrderBridge repository next to AegisRev-Intake, then from this Terraform directory run, for example:

   ```powershell
   $accountId = aws sts get-caller-identity --query Account --output text
   $region = "ap-southeast-1"
   $aegisRepo = terraform output -raw ecr_aegisrev_repository_url
   $orderRepo = terraform output -raw ecr_orderbridge_repository_url
   aws ecr get-login-password --region $region | docker login --username AWS --password-stdin "$accountId.dkr.ecr.$region.amazonaws.com"
   docker build -f ..\..\Dockerfile -t "${aegisRepo}:demo-001" ..\..
   docker push "${aegisRepo}:demo-001"
   docker build -f ..\..\..\OrderBridge\Dockerfile -t "${orderRepo}:demo-001" ..\..\..\OrderBridge
   docker push "${orderRepo}:demo-001"
   ```

   Use a new immutable tag for each image build. Create secret versions in the AWS Console or through a protected secret-entry mechanism; avoid putting secret literals in shell history or command-line arguments.

4. Set `deploy_services = true`, provide the two image URIs (use immutable tags or digests) and a validated `alb_certificate_arn`, then review and apply a second plan. Do not enable this until both app images support the SQS environment contract and all secret versions and database schemas exist.

5. Verify the webhook, authenticated operation-status endpoint, SQS delivery, consumer deduplication, DLQ behavior, logs, and database access in the disposable environment. The Terraform configuration itself does not constitute live verification evidence.

## Cleanup

1. Set `deploy_services = false` and apply to remove the services and ALB.
2. Set `db_deletion_protection = false` and apply before destroying the stack.
3. Review and retain or remove the final RDS snapshot. A final snapshot is created on destroy and continues to incur storage charges until deleted.
4. Delete images from both ECR repositories before `terraform destroy`; repositories intentionally have `force_delete=false` to prevent accidental image loss.
5. Run `terraform destroy` with the same variables and state. SQS queue contents are discarded. Secrets enter a seven-day recovery window and may block reuse of the same secret names until that window ends. Check the account for leftover snapshots, ECR images, ENIs, NAT gateways, or load balancers after destroy.

Never run destroy against a shared account or state. Keep the state file until cleanup is confirmed.
