# Transactional outbox contract

`schema.sql` defines the persistence boundary for the webhook service and its publisher. The webhook handler inserts its canonical domain change and one `integration_outbox` row in the same PostgreSQL transaction. It returns `202 Accepted` only after that transaction commits. If the transaction rolls back, neither write remains.

## Publisher protocol

1. In a short transaction, claim due rows with `FOR UPDATE SKIP LOCKED`, assign a fresh `lock_token` and finite lease, increment `attempt_count`, then commit.
2. Publish outside the database transaction. Include the stable `event_id` as the downstream deduplication key and propagate `correlation_id`.
3. Acknowledge by `id` and `lock_token`. If no row is updated, the lease was lost; do not claim success.
4. For transient failures, schedule a bounded exponential delay with jitter and a sanitized error code. After the configured maximum attempts, mark the event `dead` for operator review.
5. A restarted publisher reclaims expired `processing` leases. A crash after delivery but before acknowledgement can cause redelivery, so downstream consumers must be idempotent.

Do not hold a database transaction open while calling a broker or SaaS API. A lease should exceed the expected publish timeout, and the worker should stop or renew work before the lease expires. Configure batch size, lease, timeout, attempt budget and retry ceiling from environment-specific settings.

## Integration surface

The webhook inserts `event_id`, `event_type`, `schema_version`, `aggregate_type`, `aggregate_id`, `correlation_id`, and canonical `payload`; it may omit lifecycle columns and use defaults. `event_id` is globally unique. Use the same stable identifier across republishing. The outbox stores canonical events, never raw credentials or provider signature headers.

The schema uses `gen_random_uuid()` for lease tokens (available in supported modern PostgreSQL versions). The application supplies primary row UUIDs. `:name` markers in the SQL are parameter placeholders for illustration and must be adapted to the chosen PostgreSQL driver. Run the claim and status updates through parameterized queries.

This schema is a proposed interface. It has not yet been applied to a database or exercised by an application. Add a migration runner and integration test with PostgreSQL when the service scaffold is chosen.
