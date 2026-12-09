-- AegisRev Intake local MVP schema. Apply this file to a fresh PostgreSQL DB.
-- Outbox claims/publish/retry statements live in outbox/schema.sql and use this
-- exact integration_outbox table definition.

CREATE TABLE IF NOT EXISTS webhook_acceptance (
  provider text NOT NULL,
  event_id text NOT NULL,
  fingerprint char(64) NOT NULL,
  operation_id uuid NOT NULL UNIQUE,
  accepted_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (provider, event_id)
);

CREATE TABLE IF NOT EXISTS orders (
  id uuid PRIMARY KEY,
  source_provider text NOT NULL,
  source_event_id text NOT NULL,
  account_id text NOT NULL,
  deal_id text NOT NULL,
  amount_minor bigint NOT NULL CHECK (amount_minor >= 0),
  currency char(3) NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (source_provider, source_event_id)
);

CREATE TABLE IF NOT EXISTS operation_status (
  operation_id uuid PRIMARY KEY REFERENCES webhook_acceptance(operation_id),
  order_id uuid NOT NULL UNIQUE REFERENCES orders(id),
  correlation_id text NOT NULL,
  status text NOT NULL DEFAULT 'accepted'
    CHECK (status IN ('accepted', 'processing', 'completed', 'needs_attention')),
  failure_code text,
  updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS integration_outbox (
  id uuid PRIMARY KEY,
  event_id text NOT NULL UNIQUE,
  event_type text NOT NULL,
  schema_version text NOT NULL,
  aggregate_type text NOT NULL,
  aggregate_id text NOT NULL,
  correlation_id text NOT NULL,
  payload jsonb NOT NULL,
  status text NOT NULL DEFAULT 'pending'
    CHECK (status IN ('pending', 'processing', 'published', 'dead')),
  attempt_count integer NOT NULL DEFAULT 0 CHECK (attempt_count >= 0),
  available_at timestamptz NOT NULL DEFAULT now(),
  locked_by text,
  lock_token uuid,
  locked_until timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  published_at timestamptz,
  last_error_code text,
  CHECK (
    (status = 'processing' AND locked_by IS NOT NULL AND lock_token IS NOT NULL AND locked_until IS NOT NULL)
    OR (status <> 'processing' AND locked_by IS NULL AND lock_token IS NULL AND locked_until IS NULL)
  ),
  CHECK ((status = 'published') = (published_at IS NOT NULL))
);

CREATE INDEX IF NOT EXISTS integration_outbox_ready_idx
  ON integration_outbox (available_at, created_at)
  WHERE status = 'pending';
CREATE INDEX IF NOT EXISTS integration_outbox_expired_lease_idx
  ON integration_outbox (locked_until)
  WHERE status = 'processing';
