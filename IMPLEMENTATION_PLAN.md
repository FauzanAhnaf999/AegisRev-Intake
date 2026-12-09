# AegisRev Intake — Implementation Plan

## Implementation status (2026-12-09)

The baseline and milestone gates below describe the design decisions for this service. Implemented and locally verified: canonical signed webhook contract and validation, durable PostgreSQL acceptance with an outbox, authenticated operation status, leased at-least-once publishing to Pub/Sub or SQS, and focused unit, adapter, and PostgreSQL tests. GCP Terraform formatting and validation pass; AWS Terraform formatting passes but provider schema validation could not complete because the AWS provider download stalled. No cloud resources, hosted CI run, or live CRM/queue integration has been verified. Remaining integration work includes connecting consumed orders to the OrderBridge workflow and verifying each cloud transport in a disposable account.

## Product and use case

**AegisRev Intake** accepts a signed “deal won” event from a CRM, translates it into a stable internal order, and gives Sales Operations a reliable way to see whether that event was accepted. Finance Operations benefits because duplicate CRM deliveries cannot silently create duplicate invoices downstream. A platform engineer can trace a single event through acceptance and publication.

The motivating situation is routine in a real revenue operation: a CRM webhook times out after the receiving service committed its work. The CRM retries. The service must return the original operation for an identical event, reject a changed payload that reuses the same event identity, and avoid losing downstream work if a process crashes after committing the order.

**Primary users:** a CRM integration owner configuring the sender; a Sales or Finance Operations user checking a stalled deal; and an engineer investigating a delivery failure. The MVP focuses on the integration owner and engineer, with status data shaped for an operator console owned by another app.

This service is a proposed bounded application and can later be extracted into its own repository. Keep its README runnable on its own and explain the business scenario without calling it a portfolio project.

## What exists and what the implementation must resolve

The folder already has a Node.js/TypeScript service scaffold, PostgreSQL adapter, synthetic webhook endpoint, OpenAPI and JSON Schema contracts, example payloads, an outbox schema, and retry/signature helpers. The current endpoint uses an in-memory mock trust boundary and its database store has not been exercised against PostgreSQL.

Before adding more features, reconcile these concrete mismatches:

- The OpenAPI contract uses `/v1/webhooks/crm/deals-won`, `Idempotency-Key`, signature headers, a `202` first acceptance, a `200` identical replay, a `409` conflicting replay, and an operation status endpoint. The running server exposes `/webhooks/mock-crm/deal-won`, performs no signature check, and does not implement status lookup.
- The idempotency logic currently returns `202` for duplicates, while the documented API promises `200` and `replayed: true`.
- `src/postgres-store.ts` inserts an outbox shape different from `outbox/schema.sql`; the migrations must establish one authoritative schema and event identity contract.
- The acceptance response claims durable acceptance only when order, idempotency record, and outbox entry commit atomically. Make that property true in the database implementation.

Do not quietly change the contract to fit the current code. Select and document one canonical behavior, then align code, OpenAPI, examples, and README.

## MVP boundary

Build one local, runnable integration service with PostgreSQL and a deterministic mock CRM sender. It should:

1. Accept a canonical `deal.won` event after schema, size, timestamp and provider-authentication checks.
2. Persist the event fingerprint, operation ID, order and outbox event in one transaction.
3. Make replay behavior deterministic: identical key and payload returns the same operation; same key with changed canonical payload returns `409`.
4. Publish the outbox event to a local downstream adapter at least once, reclaim expired leases after a crash, and avoid holding a database transaction open during network I/O.
5. Expose operation status so a caller can distinguish “durably accepted” from “downstream processing completed.”
6. Emit structured logs with operation ID and correlation ID, while excluding secrets and raw signed request headers.

Use synthetic identifiers and amounts only. The MVP does not need a live Salesforce/HubSpot integration, real billing, a distributed rate-limit service, a production cloud environment, a queue service, or exactly-once delivery. Use a mock provider signature secret supplied locally; real provider signature formats belong in isolated adapters backed by the provider’s official specification.

## Architecture and request flow

Use the existing TypeScript/Node.js service and PostgreSQL because the contract, service code and domain artifacts already use them. PostgreSQL is the durable boundary for idempotency and the transactional outbox; a memory store is useful for unit tests but cannot demonstrate crash recovery or concurrent delivery correctness. Keep provider-specific authentication and mapping in an adapter so canonical contracts do not inherit one CRM’s payload details.

Request flow:

`Mock CRM → raw-body signature and freshness verification → JSON/schema/business validation → canonical mapping → transaction (idempotency + order + outbox) → 202/replay response → outbox publisher → downstream mock consumer → operation status`

A duplicate can arrive before or after publication. Its response must refer to the original operation. The consumer also deduplicates by stable event ID because publisher delivery is at least once. If downstream delivery has an unknown outcome, reconcile by stable key before another side effect; if lookup is unavailable, surface an operator-review state rather than resending blindly.

Set explicit body-size, signature freshness, retry attempt, timeout, lease, and idempotency-retention limits. Keep currency as an ISO code and amount in integer minor units. Validate currencies against an explicit supported set; do not infer tax or settlement rules.

## Milestones and demo gates

### 0. Contract and persistence alignment

Choose canonical path, headers, response codes, event identity, fingerprint canonicalization, retention, and error response shape. Update OpenAPI, JSON Schema, fixtures, SQL migrations, TypeScript types and README from those decisions. Resolve the mismatch between the two outbox definitions and decide whether `event_id` is globally unique or scoped by source.

**Gate:** a reviewer can compare contract and implementation behavior for success, replay, conflict, invalid signature, invalid event and unavailable database. A migration applies cleanly to a fresh local database.

### 1. Correct durable webhook acceptance

Implement provider authentication over exact raw request bytes and timestamp before JSON business processing. Validate the canonical schema and business constraints. Store the normalized provider/event key and canonical request fingerprint under a unique constraint. Commit the idempotency record, order and outbox row atomically. Return the established response semantics and stable operation ID.

**Gate:** the demo sends a valid event and shows one persisted order/outbox row; an identical resend returns the same operation ID; a changed payload with the same key returns 409; an invalid signature, unsupported version, malformed payload, or oversized body causes no business write.

### 2. Reliable outbox and status

Build a bounded publisher that claims rows with leases, publishes outside database transactions, acknowledges only with the current lease token, and retries transient failures with bounded backoff and jitter. Expose a status endpoint backed by durable operation state. Add a local consumer that deduplicates events.

**Gate:** kill the publisher after commit and demonstrate that restart delivers the pending event. Simulate a crash after delivery but before acknowledgment and show that redelivery does not repeat the consumer effect. Exhausted retries are visible as `NEEDS_ATTENTION` with a sanitized failure category.

### 3. Operator-ready handoff

Return stable operation and correlation identifiers and document how the downstream workflow (Pillar 2) consumes `order.accepted`. Agree on event fields and state transitions with that service before calling the integration complete. Ensure the status payload gives the operator the next useful fact without exposing customer payloads or secrets.

**Gate:** one event can be traced in local structured logs from request to outbox delivery using its correlation ID. A status lookup distinguishes accepted, processing, needs-attention and completed.

### 4. Release-quality repository handoff

Make the app start from a clean checkout using documented commands and a local Postgres service. Run schema validation, typecheck, unit tests, Postgres integration tests and a smoke request in CI. Include a concise architecture diagram, a failure/recovery walkthrough, configuration reference, troubleshooting notes, and the limitations of mock integrations.

**Gate:** a new contributor can reproduce the success, duplicate and crash-recovery scenarios using the README alone. CI commands match the repository’s actual scripts; hosted CI is described as passing only after a real run.

## Data security and operations

- Verify provider signatures against raw bytes with constant-time comparison and a bounded timestamp window. Keep the mock secret in an environment variable; never commit it.
- Redact authorization headers, signature values, tokens and unnecessary customer fields from logs and errors. Do not log raw webhook bodies by default.
- Parameterize SQL. Scope credentials to the service; use a separate least-privilege publisher identity if the deployment demonstrates it.
- Use unique constraints and short transactions for idempotency. Do not claim “exactly once”; document at-least-once delivery plus idempotent effects.
- Bound payload size, attempts, network timeouts, publisher leases and status responses. Sanitize provider error codes before persistence.
- Retain synthetic event data only for the documented demo period. Define retention and deletion policy before using real SaaS data.
- Include runbooks for signature rejection, duplicate conflict, database outage, expired lease, rate limit, exhausted retry and ambiguous downstream outcome.

## Dependencies and ownership boundaries

Pillar 1 owns the canonical intake contract, request authentication boundary, durable acceptance, outbox publication contract and operation status. Pillar 2 owns order-to-cash state transitions, provisioning, invoice reconciliation and business recovery. Define the event contract together; Pillar 1 should not embed finance policy or control invoice retries directly. Pillar 3 may inspect incidents and recommend actions, but cannot bypass authorized service APIs. Pillar 4 owns the operator experience, delivery checks and evidence; it must read actual status/log data rather than fabricate production traces.

## Relevance to the target roles

This app can demonstrate concrete skills called for by the DoiT Applied Software Engineer (AI-Native) role: TypeScript/Node backend work, REST and event contracts, webhook/SaaS integration boundaries, schema validation, idempotency, failure recovery, PostgreSQL, CI, and observable cross-system handoffs. It also maps to common European platform and business-systems engineering roles that value reliable integrations, durable workflows, clear API contracts, operational ownership and written English documentation.

The evidence should be the running failure scenarios, code, test/CI results and design decisions—not a list of technologies. Keep the README explicit about simulated CRM and downstream systems, and never present the local demo as production experience or a live enterprise deployment.

## Decisions still required before implementation

1. Canonical API path and response semantics: adopt the current OpenAPI contract or revise it once with a recorded decision.
2. Webhook provider identity and signature format for the mock; use provider documentation before implementing any real connector.
3. Idempotency-key normalization, canonical JSON fingerprint rules, collision behavior and retention period.
4. Single source of truth for outbox SQL and the exact event ID passed to consumers.
5. Whether operation status is served by this app or a shared read model owned by Pillar 2.
6. Local development command, database container approach, and supported Node/PostgreSQL versions.
