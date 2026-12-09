import assert from "node:assert/strict";
import { randomUUID } from "node:crypto";
import test from "node:test";
import { Pool } from "pg";
import { PostgresOutboxRepository, publishOutboxBatch, type OutboxEvent } from "../src/outbox-worker.js";

const databaseUrl = process.env.DATABASE_URL;
test("PostgreSQL outbox lease fences stale workers and retries to dead after bounded attempts", { skip: !databaseUrl }, async () => {
  const pool = new Pool({ connectionString: databaseUrl });
  const repository = new PostgresOutboxRepository(pool);
  const prefix = `test-outbox:${randomUUID()}`;
  const eventIds = [`${prefix}:lease`, `${prefix}:retry`];
  try {
    for (const eventId of eventIds) {
      await pool.query(
        `INSERT INTO integration_outbox(id, event_id, event_type, schema_version, aggregate_type, aggregate_id, correlation_id, payload)
         VALUES ($1, $2, 'order.accepted', '1.0', 'order', $3, $4, $5::jsonb)`,
        [randomUUID(), eventId, `order-${eventId}`, `corr-${eventId}`, JSON.stringify({ eventId })],
      );
    }

    const [firstClaim, concurrentClaim] = await Promise.all([
      repository.claim("worker-a", 1, 30),
      repository.claim("worker-b", 1, 30),
    ]);
    assert.equal(firstClaim.length, 1);
    assert.equal(concurrentClaim.length, 1);
    assert.notEqual(firstClaim[0].id, concurrentClaim[0].id, "SKIP LOCKED claims must not overlap");

    const leaseEvent = [firstClaim[0], concurrentClaim[0]].find((item) => item.eventId === eventIds[0]);
    const retryEvent = [firstClaim[0], concurrentClaim[0]].find((item) => item.eventId === eventIds[1]);
    assert.ok(leaseEvent);
    assert.ok(retryEvent);

    await pool.query("UPDATE integration_outbox SET locked_until = now() - interval '1 second' WHERE id = $1", [leaseEvent.id]);
    const reclaimed = await repository.claim("worker-c", 1, 30);
    assert.equal(reclaimed[0].id, leaseEvent.id);
    assert.equal(await repository.acknowledge(leaseEvent.id, leaseEvent.lockToken), false, "stale lease token must not ack");
    assert.equal(await repository.acknowledge(reclaimed[0].id, reclaimed[0].lockToken), true);

    // Return the other row to the ready queue so the publisher failure path can
    // exercise SQL retry state and the bounded dead-letter transition.
    assert.ok(retryEvent);
    await pool.query("UPDATE integration_outbox SET locked_until = now() - interval '1 second' WHERE id = $1", [retryEvent.id]);
    const failOnce = await publishOutboxBatch(repository, { async publish() { throw new Error("token=must-not-persist"); } }, {
      workerId: "worker-fail-1", batchSize: 1, leaseSeconds: 30, maxAttempts: 3,
      baseRetrySeconds: 1, maxRetrySeconds: 2, random: () => 0,
    });
    assert.equal(failOnce.retried, 1);
    await pool.query("UPDATE integration_outbox SET available_at = now() - interval '1 second' WHERE id = $1", [retryEvent.id]);
    const failTwice = await publishOutboxBatch(repository, { async publish() { throw new Error("token=must-not-persist"); } }, {
      workerId: "worker-fail-2", batchSize: 1, leaseSeconds: 30, maxAttempts: 3,
      baseRetrySeconds: 1, maxRetrySeconds: 2, random: () => 0,
    });
    assert.equal(failTwice.dead, 1);
    const row = await pool.query<{ status: string; last_error_code: string; attempt_count: number }>(
      "SELECT status, last_error_code, attempt_count FROM integration_outbox WHERE event_id = $1", [eventIds[1]],
    );
    assert.deepEqual(row.rows[0], { status: "dead", last_error_code: "outbox_publish_failed", attempt_count: 3 });
  } finally {
    await pool.query("DELETE FROM integration_outbox WHERE event_id = ANY($1::text[])", [eventIds]);
    await pool.end();
  }
});
