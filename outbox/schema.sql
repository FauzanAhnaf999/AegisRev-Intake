-- PostgreSQL transactional outbox for accepted canonical events.
-- The application inserts an event in the same transaction as its domain write.
-- Delivery is at least once; consumers must deduplicate using event_id.

CREATE TABLE IF NOT EXISTS integration_outbox (
    id UUID PRIMARY KEY,
    event_id TEXT NOT NULL UNIQUE,
    event_type TEXT NOT NULL,
    schema_version TEXT NOT NULL,
    aggregate_type TEXT NOT NULL,
    aggregate_id TEXT NOT NULL,
    correlation_id TEXT NOT NULL,
    payload JSONB NOT NULL,
    status TEXT NOT NULL DEFAULT 'pending'
        CHECK (status IN ('pending', 'processing', 'published', 'dead')),
    attempt_count INTEGER NOT NULL DEFAULT 0 CHECK (attempt_count >= 0),
    available_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    locked_by TEXT,
    lock_token UUID,
    locked_until TIMESTAMPTZ,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    published_at TIMESTAMPTZ,
    last_error_code TEXT,
    CHECK (
        (status = 'processing' AND locked_by IS NOT NULL AND lock_token IS NOT NULL AND locked_until IS NOT NULL)
        OR (status <> 'processing' AND locked_by IS NULL AND lock_token IS NULL AND locked_until IS NULL)
    ),
    CHECK ((status = 'published') = (published_at IS NOT NULL))
);

-- Keeps claims efficient while ignoring events that are not due yet.
CREATE INDEX IF NOT EXISTS integration_outbox_ready_idx
    ON integration_outbox (available_at, created_at)
    WHERE status = 'pending';

-- Allows recovery of work whose publisher lease expired after a crash.
CREATE INDEX IF NOT EXISTS integration_outbox_expired_lease_idx
    ON integration_outbox (locked_until)
    WHERE status = 'processing';

-- Claim a bounded batch in a short transaction. Commit before network I/O.
-- Bind :worker_id, :lease_seconds, and :batch_size from trusted worker config.
WITH candidates AS (
    SELECT id
    FROM integration_outbox
    WHERE (status = 'pending' AND available_at <= now())
       OR (status = 'processing' AND locked_until <= now())
    ORDER BY available_at, created_at
    FOR UPDATE SKIP LOCKED
    LIMIT :batch_size
)
UPDATE integration_outbox AS o
SET status = 'processing',
    attempt_count = o.attempt_count + 1,
    locked_by = :worker_id,
    lock_token = gen_random_uuid(),
    locked_until = now() + make_interval(secs => :lease_seconds),
    last_error_code = NULL
FROM candidates AS c
WHERE o.id = c.id
RETURNING o.*;

-- Mark a delivery successful only if this worker still owns the current lease.
UPDATE integration_outbox
SET status = 'published',
    published_at = now(),
    locked_by = NULL,
    lock_token = NULL,
    locked_until = NULL
WHERE id = :id
  AND status = 'processing'
  AND lock_token = :lock_token;

-- Retry after a transient error. The worker computes a bounded exponential
-- delay with jitter and supplies a sanitized error code (never raw secrets).
UPDATE integration_outbox
SET status = CASE WHEN attempt_count >= :max_attempts THEN 'dead' ELSE 'pending' END,
    available_at = CASE
        WHEN attempt_count >= :max_attempts THEN available_at
        ELSE now() + make_interval(secs => :retry_delay_seconds)
    END,
    locked_by = NULL,
    lock_token = NULL,
    locked_until = NULL,
    last_error_code = :sanitized_error_code
WHERE id = :id
  AND status = 'processing'
  AND lock_token = :lock_token;
