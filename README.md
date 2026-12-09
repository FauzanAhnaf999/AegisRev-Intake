# AegisRev Intake

AegisRev Intake receives a CRM deal-won event and records one durable order request for downstream business systems. Sales Operations can check whether a deal was accepted; integration engineers can distinguish a safe retry from a changed event that needs investigation. Finance uses the resulting order event as an input to its billing workflow.

This is useful when a CRM times out waiting for a webhook response and resends the same event. The service returns the original operation for an identical replay and rejects changed content under the same event identity, preventing duplicate order requests. It accepts events; it does not provision customer access, calculate tax, issue invoices, or collect payment.

## Local use case

A fictional CRM sends a signed `deal.won` event for a EUR subscription. The integration owner starts AegisRev Intake and sends the event. The service validates the provider signature and event, then commits the idempotency record, order, operation status and outbox event in one PostgreSQL transaction. The caller receives an operation ID only after that transaction commits.

Send the same event again to model a CRM retry. AegisRev returns the same operation ID and marks the response as replayed. Change the amount while keeping the event ID to model an inconsistent sender retry; AegisRev returns `409 Conflict`. All sample identifiers and amounts are synthetic.

## Requirements

- Node.js 22 or later
- PostgreSQL 15 or later, running locally
- `psql` available on your PATH

## Start the service

From this folder, install dependencies and configure a local database and a demo-only signing secret. Apply the versioned migrations before starting the server:

```powershell
npm ci
$env:DATABASE_URL = 'postgres://postgres:postgres@localhost:5432/aegisrev'
$env:WEBHOOK_SECRET = 'local-demo-secret-change-me-please-32-bytes-minimum'
$env:STATUS_API_TOKEN = 'local-status-token-demo-only-never-use-in-deployment-0123456789'
npm run migrate
npm run typecheck
npm run dev
```

The service listens on `http://127.0.0.1:3001` by default. Keep it running in that terminal. Use a disposable local database and never reuse the example credentials outside this demo. Both `WEBHOOK_SECRET` and the separate `STATUS_API_TOKEN` must be at least 32 bytes; use fresh cryptographically random values for each real environment and store them in a secret manager. Set `PORT` to change the listener port. `DATABASE_URL`, `WEBHOOK_SECRET` and `STATUS_API_TOKEN` are required.

## Send a synthetic CRM event

Open a second terminal in this folder and set the same local secret:

```powershell
$env:WEBHOOK_SECRET = 'local-demo-secret-change-me-please-32-bytes-minimum'
node .\scripts\send-demo-event.mjs
```

The sender loads [`examples/deal-won-event.valid.json`](examples/deal-won-event.valid.json), signs the exact request bytes using the demo HMAC convention, and sends the canonical event to `POST /v1/webhooks/crm/deals-won`.

Expected behavior:

- First send: `202 Accepted`, one operation ID, `replayed: false`.
- Send it again: `200 OK`, the same operation ID, `replayed: true`.
- Send a changed amount with the same event ID: `409 Conflict`.

```powershell
node .\scripts\send-demo-event.mjs
node .\scripts\send-demo-event.mjs
node .\scripts\send-demo-event.mjs --conflict
```

The conflict example changes the amount by 100 minor units while retaining the provider and event ID. To start with a fresh event, edit a copy of the fixture with a new `eventId` and `dealId`, or reset the disposable database after stopping the service.

Use the `operationId` from the response to check durable acceptance. Set the same local operations token in this terminal and send it as a bearer credential:

```powershell
$headers = @{ Authorization = "Bearer $env:STATUS_API_TOKEN" }
Invoke-RestMethod 'http://127.0.0.1:3001/v1/operations/<operation-id>' -Headers $headers
```

The initial status is `ACCEPTED`. It becomes a downstream processing status only when the outbox publisher and consumer are running.

## Optional cloud outbox publisher

The transactional outbox publisher is disabled by default. Set `OUTBOX_PUBLISHER_ENABLED=true` to start it. `OUTBOX_PROVIDER` selects the transport; it defaults to `google-pubsub` to preserve the existing GCP path. Supported values are `google-pubsub` and `aws-sqs`; invalid values fail startup instead of silently disabling delivery.

For Google Pub/Sub, configure Application Default Credentials for a disposable project, set `PUBSUB_TOPIC` to the accepted-orders topic, and grant only `roles/pubsub.publisher` on that topic. For AWS SQS, set `OUTBOX_PROVIDER=aws-sqs`, `AWS_REGION`, and `SQS_QUEUE_URL`. The AWS SDK uses its default credential chain, so deployed workloads should use an attached IAM task/runtime role with `sqs:SendMessage` scoped to the target queue. Do not put static access keys in source code or application environment variables. The example queue URL in `.env.example` is a placeholder.

Both adapters send the same JSON `order.accepted` v1.0 envelope as the message body and the same stable `eventId`, `eventType`, `schemaVersion`, `aggregateType`, `aggregateId`, and `correlationId` metadata. SQS FIFO queues additionally receive deterministic group and deduplication IDs; standard queues still require consumer idempotency. The AWS queue should attach `orderbridge-order-accepted-dlq` through an SQS redrive policy. The outbox worker claims rows with `FOR UPDATE SKIP LOCKED`, commits a lease before network I/O, acknowledges only with the current lease token, and retries transient failures with bounded backoff before marking an exhausted row `dead`.

Delivery is **at least once**. If a broker accepts a message but the database acknowledgement fails, the lease expires and the event can be published again. Consumers must deduplicate using the stable event `source` and `eventId`; broker message IDs are not the deduplication key. The OrderBridge folder contains the PostgreSQL consumer adapter, but the consumer is not deployed or connected to a live AWS or GCP queue here.

Run publisher and config tests without cloud credentials:

```powershell
npm run typecheck
npm test
node --test adapters/reliability.test.mjs
```

The publisher tests inject a fake SQS client and never send messages or access a cloud account.

## Request contract

The API contract is in [`openapi.yaml`](openapi.yaml); the canonical JSON Schema and valid/invalid fixtures are under [`schemas/`](schemas/) and [`examples/`](examples/). Runtime validation rejects unknown properties, requires an RFC 3339 timestamp, and requires a positive integer amount in minor units, matching the database constraint. The idempotency key is `<source>:<eventId>`, scoped to the authenticated provider. The HMAC demo signature must be `sha256=` followed by the hex digest of a ten-digit Unix timestamp, a period, and the exact raw request bytes, using `WEBHOOK_SECRET`; requests outside the five-minute timestamp window are rejected.

A `202` response means the event is durably accepted for asynchronous work. It does not mean provisioning or billing completed. Downstream delivery is at least once, so consumers must deduplicate by stable event ID. Correlation IDs aid investigation and do not authenticate a request.

## Troubleshooting

- **`401 Unauthorized` on the webhook:** verify the sender and server use the same `WEBHOOK_SECRET`; check that the local machine clock is current.
- **`401 Unauthorized` on operation status:** send the configured `STATUS_API_TOKEN` as a bearer token. Keep it separate from the CRM signing secret.
- **`400 Bad Request`:** compare the payload with the canonical schema, ensure it has no extra properties and a positive `amountMinor`, and check the idempotency key matches `source:eventId`.
- **`409 Conflict`:** the event identity already exists with a different canonical payload. Investigate the source event; do not alter it and resend under the same ID.
- **`413 Payload Too Large`:** the request exceeds the configured 64 KiB body limit.
- **`503 Acceptance unavailable`:** check PostgreSQL connectivity and schema setup, then retry with the same idempotency key.
- **Connection refused:** make sure the service is running and the sender targets the configured `PORT`.

## Repository layout

- `src/`: webhook validation, HTTP handling and PostgreSQL acceptance store.
- `migrations/`: append-only, versioned PostgreSQL schema changes; apply with `npm run migrate`.
- `outbox/`: publisher claim/retry SQL notes.
- `openapi.yaml`, `schemas/`, `examples/`: API and event contracts.
- `adapters/`: raw-body HMAC, retry and ambiguous-outcome helper.
- `scripts/`: deterministic local CRM sender.

## Current boundaries

The CRM and downstream systems are simulated. The webhook path and signature verification are implemented for the local HMAC demo; a real CRM connector must use that provider's official signing specification. Operation status can report acceptance, but downstream status only becomes meaningful once a publisher and consumer are running together. Both Google Pub/Sub and AWS SQS publishers are implemented and unit-tested with fake clients; neither has been connected to a live queue or deployed from this workspace.
