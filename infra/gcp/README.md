# AegisRev Intake on Google Cloud

This Terraform foundation maps to the DoiT role's GCP stack: Cloud Run, Cloud SQL for PostgreSQL, Pub/Sub, Terraform, containers, Secret Manager and least-privilege IAM. It can provision AegisRev Intake and the OrderBridge push consumer in one disposable project, with separate databases and service identities. Cloud SQL uses private IP only; both Cloud Run services use Direct VPC egress for private ranges.

**This infrastructure has not been applied to a cloud project.** There is no configured project, billing account, credentials, image or secret version in this workspace. Terraform validation passed locally; no cloud resources have been created. Cloud SQL and Cloud Run can incur costs. Use a disposable project, review the plan and cleanup instructions, and do not apply it against a shared environment.

## Event flow

1. AegisRev accepts a signed CRM event and writes the acceptance, order and outbox row in one PostgreSQL transaction.
2. When explicitly enabled, the AegisRev publisher leases pending outbox rows, publishes stable event IDs to Pub/Sub, and acknowledges by lease token. Delivery is at least once.
3. An authenticated OIDC push subscription forwards `order.accepted` to the OrderBridge Cloud Run handler. Cloud Run IAM authenticates the caller before the handler runs.
4. OrderBridge validates the event and transactionally deduplicates `(source, eventId)` while creating canonical account/order/workflow/audit records. It returns 2xx only after the transaction commits. Transient failures are retried; deliveries that exceed the retry limit go to the dead-letter topic.

The publisher and subscriber are disabled by default. Terraform rejects enabling the publisher unless both Cloud Run services and the push subscription are enabled. The handler path is `/internal/pubsub/order-accepted`.

## Prerequisites

- Disposable Google Cloud project with billing enabled.
- `gcloud`, Docker and Terraform >= 1.6.
- Permissions to enable APIs and create Cloud Run, Cloud SQL, Artifact Registry, Secret Manager, Pub/Sub and IAM resources.

Never commit service-account keys, Terraform state, `.tfvars` containing secrets or local `.env` files. Terraform creates empty secret containers only; add secret versions securely after the first infrastructure apply, including separate webhook and status API credentials. The Cloud SQL application users are deliberately created separately with restricted grants; do not use the built-in database administrator in the services.

## Bootstrap in stages

From this directory:

```sh
cp terraform.tfvars.example terraform.tfvars
# Set project_id. Keep deploy_service, enable_orderbridge_subscriber,
# and enable_pubsub_publisher false for the foundation apply.
gcloud auth application-default login
gcloud config set project YOUR_DISPOSABLE_PROJECT
terraform init
terraform fmt -check -recursive
terraform validate
terraform plan -out=tfplan
terraform apply tfplan
```

The example variables keep a billable-resource confirmation gate disabled. After reviewing current GCP costs, configuring billing and budget alerts in a disposable project, explicitly set `confirm_billable_resources = true` in your local tfvars before planning. The foundation then creates APIs, a dedicated VPC and subnet, private-service networking, Artifact Registry, a private-IP Cloud SQL instance and two databases, secret containers, Pub/Sub topics and runtime identities. It does not deploy either Cloud Run service on the first apply. Direct VPC egress keeps Cloud SQL off the public internet; public application egress does not use a NAT gateway.

Build and push images from each repository root after configuring Artifact Registry authentication. Clone OrderBridge next to this repository before building its image:

```sh
docker build -t asia-southeast2-docker.pkg.dev/YOUR_PROJECT/aegisrev/aegisrev-intake:demo .
docker push asia-southeast2-docker.pkg.dev/YOUR_PROJECT/aegisrev/aegisrev-intake:demo

docker build -f ../OrderBridge/Dockerfile -t asia-southeast2-docker.pkg.dev/YOUR_PROJECT/aegisrev/orderbridge-consumer:demo ../OrderBridge
docker push asia-southeast2-docker.pkg.dev/YOUR_PROJECT/aegisrev/orderbridge-consumer:demo
```
Add separate database passwords, webhook signing secret and status API token as Secret Manager versions. Create separate migration-owner and runtime roles for each database; run migrations with the owner role, and give the runtime role only the table and sequence permissions needed by that service. Do not run migrations as the Cloud Run runtime user. Apply the versioned migrations to their matching databases over Cloud SQL Auth Proxy or another secure connection; Cloud Run startup does not run migrations automatically. Keep the status token separate from the webhook key and send it only as a bearer token to the operation-status endpoint. Both application secrets must meet the 32-byte minimum enforced by AegisRev.

Set the image URIs in `terraform.tfvars`, set `deploy_service = true` and `enable_orderbridge_subscriber = true`, then run `terraform plan` and review it before applying. Verify the push subscription delivers to the handler and that duplicate events are safe. Only then set `enable_pubsub_publisher = true` in a separate reviewed plan/apply. The push identity receives Cloud Run invoke permission; AegisRev receives publisher permission only on the accepted-orders topic.

## Security and operations

- Cloud Run services use dedicated service identities. Database passwords and webhook keys are read from Secret Manager; Terraform does not store their plaintext.
- Pub/Sub push authentication uses a dedicated service account and OIDC audience matching the OrderBridge service URL. The Cloud Run IAM binding restricts invocation to that identity.
- The dead-letter policy allows up to ten delivery attempts. Inspect and replay DLQ events only after resolving the cause and confirming consumer idempotency.
- Public AegisRev invocation is opt-in via `allow_unauthenticated`, which defaults to false. If an external CRM must reach the service, explicitly enable it only after reviewing rate limits/abuse controls and the operation-status endpoint exposure; webhook requests still require a fresh valid HMAC signature.
- Cloud SQL has no public IPv4 address and requires encrypted client connections. Cloud Run is limited to three instances per service to bound scaling and database connections for the demo.
- The apps use synthetic business data and mock provider effects. This setup is not production readiness evidence.

## Local migration and verification

PostgreSQL migration smoke checks can run without cloud credentials:

```powershell
..\..\scripts\test-migrations.ps1
..\..\..\OrderBridge\scripts\test-postgres.ps1
```

The first script creates and removes its own temporary PostgreSQL cluster, applies the AegisRev migration twice, and checks the database API behavior. The second does the same for OrderBridge persistence and consumer deduplication.

## Cleanup and current limits

Cloud SQL continues to incur charges while provisioned. After capturing any evidence, run `terraform destroy` with the same state and verify resources are removed. Cloud SQL deletion protection is enabled; review and deliberately disable it before a planned destroy. Never destroy a shared project or another owner's resources.

Terraform formatting and validation must pass before use. No GCP apply, live push delivery or deployed environment has been verified. The consumer handler and Terraform push subscription are implemented, but no Pub/Sub subscriber has been deployed here. Dashboards, alerts, automated cloud migration deployment and production identity integration remain follow-up work. Cloud SQL and VPC networking incur charges for provisioned resources; inspect the plan and use the documented destroy path after a demo.
