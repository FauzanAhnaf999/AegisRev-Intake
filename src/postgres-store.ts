import { randomUUID } from "node:crypto";
import type { Pool } from "pg";
import type { AcceptanceStore, DealWon, Order } from "./webhook.js";

/**
 * Durable acceptance boundary. The idempotency row, canonical order, operation
 * status row, and outbox event commit or roll back together. The publisher must
 * send outside a transaction and the consumer must deduplicate `eventId`.
 */
export class PostgresAcceptanceStore implements AcceptanceStore {
  constructor(private readonly pool: Pool) {}

  async getStatus(operationId: string): Promise<{
    operationId: string;
    eventId: string;
    orderId: string;
    correlationId: string;
    status: "accepted" | "processing" | "completed" | "needs_attention";
    failureCode?: string;
    updatedAt: string;
  } | undefined> {
    const result = await this.pool.query<{
      operation_id: string;
      event_id: string;
      order_id: string;
      correlation_id: string;
      status: "accepted" | "processing" | "completed" | "needs_attention";
      failure_code: string | null;
      updated_at: Date;
    }>(
      `SELECT s.operation_id, a.event_id, s.order_id, s.correlation_id,
              s.status, s.failure_code, s.updated_at
       FROM operation_status AS s
       JOIN webhook_acceptance AS a USING (operation_id)
       WHERE s.operation_id = $1`,
      [operationId],
    );
    const row = result.rows[0];
    if (!row) return undefined;
    return {
      operationId: row.operation_id,
      eventId: row.event_id,
      orderId: row.order_id,
      correlationId: row.correlation_id,
      status: row.status,
      ...(row.failure_code ? { failureCode: row.failure_code } : {}),
      updatedAt: row.updated_at.toISOString(),
    };
  }

  async accept(
    provider: string,
    event: DealWon,
    fingerprint: string,
    operationId: string,
    order: Order,
  ): Promise<{ kind: "created" | "duplicate" | "conflict"; operationId?: string }> {
    const client = await this.pool.connect();
    try {
      await client.query("BEGIN");
      const inserted = await client.query<{ operation_id: string }>(
        `INSERT INTO webhook_acceptance(provider, event_id, fingerprint, operation_id)
         VALUES ($1, $2, $3, $4)
         ON CONFLICT (provider, event_id) DO NOTHING
         RETURNING operation_id`,
        [provider, event.eventId, fingerprint, operationId],
      );

      if (inserted.rowCount !== 1) {
        // INSERT ... ON CONFLICT waits for an in-flight concurrent insert, so
        // this reads its committed result and makes duplicate handling race-safe.
        const existing = await client.query<{ fingerprint: string; operation_id: string }>(
          `SELECT fingerprint, operation_id FROM webhook_acceptance
           WHERE provider = $1 AND event_id = $2 FOR UPDATE`,
          [provider, event.eventId],
        );
        const row = existing.rows[0];
        if (!row) throw new Error("idempotency_record_disappeared");
        await client.query("COMMIT");
        return row.fingerprint === fingerprint
          ? { kind: "duplicate", operationId: row.operation_id }
          : { kind: "conflict" };
      }

      await client.query(
        `INSERT INTO orders(id, source_provider, source_event_id, account_id,
                            deal_id, amount_minor, currency)
         VALUES ($1, $2, $3, $4, $5, $6, $7)`,
        [order.id, provider, event.eventId, order.accountId, order.dealId, order.amountMinor, order.currency],
      );
      await client.query(
        `INSERT INTO operation_status(operation_id, order_id, correlation_id, status)
         VALUES ($1, $2, $3, 'accepted')`,
        [operationId, order.id, event.correlationId],
      );

      // Provider-scoped identity avoids collisions when two systems reuse IDs.
      // It is the stable event ID downstream consumers use for deduplication.
      const outboxEventId = `${provider}:${event.eventId}`;
      const acceptedEvent = {
        eventId: outboxEventId,
        eventType: "order.accepted",
        schemaVersion: "1.0",
        source: "aegisrev-intake",
        occurredAt: event.occurredAt,
        correlationId: event.correlationId,
        operationId,
        data: order,
      };
      await client.query(
        `INSERT INTO integration_outbox
           (id, event_id, event_type, schema_version, aggregate_type, aggregate_id,
            correlation_id, payload)
         VALUES ($1, $2, 'order.accepted', '1.0', 'order', $3, $4, $5::jsonb)`,
        [randomUUID(), outboxEventId, order.id, event.correlationId, JSON.stringify(acceptedEvent)],
      );

      await client.query("COMMIT");
      return { kind: "created", operationId };
    } catch (error) {
      await client.query("ROLLBACK");
      throw error;
    } finally {
      client.release();
    }
  }
}
