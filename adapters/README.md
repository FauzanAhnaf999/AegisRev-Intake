# Adapter reliability helpers

This dependency-free Node.js module is the reference boundary for external webhook/provider calls. Run its checks from the repository root with:

```sh
node --test adapters/reliability.test.mjs
```

## Webhook authentication

`verifyHmacWebhook` accepts the exact raw request bytes, Unix timestamp in seconds, provider secret and a hex `sha256=` signature. It rejects stale timestamps and uses constant-time byte comparison. Providers often use different signature formats; implement a separate adapter per provider and use that provider's documented signed message format. Do not parse and reserialize JSON before verification. Keep secrets in a secret manager and rotate them. The local mock must be clearly marked as unauthenticated test traffic; a correlation ID does not authenticate a caller.

`computeHmacSignature` exists to generate deterministic local fixtures. It is not a production secret-management mechanism.

## Downstream requests

`callWithRetry` passes a stable idempotency key and `AbortSignal` to the transport. The transport must honor the signal to enforce the timeout. It retries only 408, 425, 429, and 5xx responses with bounded full jitter, and respects numeric `Retry-After` seconds within the configured ceiling. Set max attempts, timeout and delay values from service configuration. Never retry a non-idempotent effect without provider-side idempotency support.

A network error after sending is ambiguous: the provider may have completed the action. Supply `reconcileAmbiguous` to query by stable key before another send. If the provider offers no idempotency key or lookup, route ambiguous outcomes to operator review rather than automatically resending. Persist each attempt and sanitized error category in the caller's operation record; this helper deliberately emits no logs.

The helper does not implement a distributed rate limiter. Share rate limits across workers with a provider-aware token bucket or queue in the service layer, honoring `Retry-After`; a per-process sleep is insufficient across replicas. Circuit breaking and alerting also belong at the service boundary.

## Covered behavior

Tests exercise raw-body HMAC verification, stale timestamps, bounded jitter, 429 handling, stable keys and reconciliation of ambiguous outcomes. These are helper-level tests; a provider sandbox and PostgreSQL integration test are still needed before calling a real SaaS API.
