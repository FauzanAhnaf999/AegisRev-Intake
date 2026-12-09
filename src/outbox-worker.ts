import { createHash, randomUUID } from "node:crypto";
import { SendMessageCommand } from "@aws-sdk/client-sqs";

export type OutboxEvent = {
  id: string;
  eventId: string;
  eventType: string;
  schemaVersion: string;
  aggregateType: string;
  aggregateId: string;
  correlationId: string;
  payload: unknown;
  attemptCount: number;
  lockToken: string;
};

export interface OutboxRepository {
  claim(workerId: string, limit: number, leaseSeconds: number): Promise<OutboxEvent[]>;
  acknowledge(id: string, lockToken: string): Promise<boolean>;
  retryOrDead(id: string, lockToken: string, maxAttempts: number, delaySeconds: number, errorCode: string): Promise<boolean>;
}

export interface EventPublisher {
  publish(event: OutboxEvent): Promise<void>;
}

export type WorkerOptions = {
  workerId?: string;
  batchSize: number;
  leaseSeconds: number;
  maxAttempts: number;
  baseRetrySeconds: number;
  maxRetrySeconds: number;
  random?: () => number;
};

export function retryDelaySeconds(attempt: number, baseSeconds: number, maxSeconds: number, random = Math.random): number {
  const ceiling = Math.min(maxSeconds, baseSeconds * (2 ** Math.max(0, attempt - 1)));
  return Math.max(1, Math.floor(ceiling * (0.5 + random() * 0.5)));
}

/** Publishes a claimed batch once. Delivery is at least once: if publish succeeds
 * but lease acknowledgement fails, the event can be published again. Consumers
 * must deduplicate on the stable eventId attribute. */
export async function publishOutboxBatch(
  repository: OutboxRepository,
  publisher: EventPublisher,
  options: WorkerOptions,
): Promise<{ claimed: number; published: number; retried: number; dead: number; lostLease: number }> {
  const workerId = options.workerId ?? randomUUID();
  const random = options.random ?? Math.random;
  const events = await repository.claim(workerId, options.batchSize, options.leaseSeconds);
  const summary = { claimed: events.length, published: 0, retried: 0, dead: 0, lostLease: 0 };

  for (const event of events) {
    try {
      await publisher.publish(event);
      if (await repository.acknowledge(event.id, event.lockToken)) summary.published += 1;
      else summary.lostLease += 1;
    } catch {
      // Error details may include request bodies or credentials. Persist only a
      // stable category; do not log or store raw provider exceptions.
      const delay = retryDelaySeconds(event.attemptCount, options.baseRetrySeconds, options.maxRetrySeconds, random);
      const changed = await repository.retryOrDead(event.id, event.lockToken, options.maxAttempts, delay, "outbox_publish_failed");
      if (changed && event.attemptCount >= options.maxAttempts) summary.dead += 1;
      else if (changed) summary.retried += 1;
      else summary.lostLease += 1;
    }
  }
  return summary;
}

export class PostgresOutboxRepository implements OutboxRepository {
  constructor(private readonly db: {
    query<T = Record<string, unknown>>(sql: string, values?: unknown[]): Promise<{ rows: T[]; rowCount: number | null }>;
    connect(): Promise<{
      query<T = Record<string, unknown>>(sql: string, values?: unknown[]): Promise<{ rows: T[]; rowCount: number | null }>;
      release(): void;
    }>;
  }) {}

  async claim(workerId: string, limit: number, leaseSeconds: number): Promise<OutboxEvent[]> {
    if (!Number.isInteger(limit) || limit < 1 || limit > 100) throw new Error("invalid_outbox_batch_size");
    if (!Number.isInteger(leaseSeconds) || leaseSeconds < 5 || leaseSeconds > 600) throw new Error("invalid_outbox_lease");
    const client = await this.db.connect();
    try {
      await client.query("BEGIN");
      const result = await client.query<{
        id: string; event_id: string; event_type: string; schema_version: string;
        aggregate_type: string; aggregate_id: string; correlation_id: string;
        payload: unknown; attempt_count: number; lock_token: string;
      }>(
        `WITH candidates AS (
           SELECT id
           FROM integration_outbox
           WHERE (status = 'pending' AND available_at <= now())
              OR (status = 'processing' AND locked_until <= now())
           ORDER BY available_at, created_at
           FOR UPDATE SKIP LOCKED
           LIMIT $1
         )
         UPDATE integration_outbox AS o
         SET status = 'processing',
             attempt_count = o.attempt_count + 1,
             locked_by = $2,
             lock_token = gen_random_uuid(),
             locked_until = now() + make_interval(secs => $3),
             last_error_code = NULL
         FROM candidates AS c
         WHERE o.id = c.id
         RETURNING o.id, o.event_id, o.event_type, o.schema_version,
                   o.aggregate_type, o.aggregate_id, o.correlation_id,
                   o.payload, o.attempt_count, o.lock_token`,
        [limit, workerId, leaseSeconds],
      );
      await client.query("COMMIT");
      return result.rows.map((row) => ({
        id: row.id,
        eventId: row.event_id,
        eventType: row.event_type,
        schemaVersion: row.schema_version,
        aggregateType: row.aggregate_type,
        aggregateId: row.aggregate_id,
        correlationId: row.correlation_id,
        payload: row.payload,
        attemptCount: row.attempt_count,
        lockToken: row.lock_token,
      }));
    } catch (error) {
      await client.query("ROLLBACK");
      throw error;
    } finally {
      client.release();
    }
  }

  async acknowledge(id: string, lockToken: string): Promise<boolean> {
    const result = await this.db.query(
      `UPDATE integration_outbox
       SET status = 'published', published_at = now(), locked_by = NULL,
           lock_token = NULL, locked_until = NULL
       WHERE id = $1 AND status = 'processing' AND lock_token = $2`,
      [id, lockToken],
    );
    return result.rowCount === 1;
  }

  async retryOrDead(id: string, lockToken: string, maxAttempts: number, delaySeconds: number, errorCode: string): Promise<boolean> {
    const result = await this.db.query(
      `UPDATE integration_outbox
       SET status = CASE WHEN attempt_count >= $3 THEN 'dead' ELSE 'pending' END,
           available_at = CASE WHEN attempt_count >= $3 THEN available_at
                               ELSE now() + make_interval(secs => $4) END,
           locked_by = NULL, lock_token = NULL, locked_until = NULL,
           last_error_code = $5
       WHERE id = $1 AND status = 'processing' AND lock_token = $2`,
      [id, lockToken, maxAttempts, delaySeconds, errorCode],
    );
    return result.rowCount === 1;
  }
}

export class GooglePubSubPublisher implements EventPublisher {
  constructor(private readonly topic: { publishMessage(message: { data: Buffer; attributes: Record<string, string> }): Promise<string> }) {}

  async publish(event: OutboxEvent): Promise<void> {
    await this.topic.publishMessage({
      data: Buffer.from(JSON.stringify(event.payload)),
      attributes: {
        eventId: event.eventId,
        eventType: event.eventType,
        schemaVersion: event.schemaVersion,
        aggregateType: event.aggregateType,
        aggregateId: event.aggregateId,
        correlationId: event.correlationId,
      },
    });
  }
}

export class AwsSqsPublisher implements EventPublisher {
  constructor(
    private readonly client: { send(command: SendMessageCommand): Promise<unknown> },
    private readonly queueUrl: string,
  ) {}

  async publish(event: OutboxEvent): Promise<void> {
    const attributes = {
      eventId: event.eventId,
      eventType: event.eventType,
      schemaVersion: event.schemaVersion,
      aggregateType: event.aggregateType,
      aggregateId: event.aggregateId,
      correlationId: event.correlationId,
    };
    const input = {
      QueueUrl: this.queueUrl,
      // Keep the body identical to Pub/Sub: the canonical order.accepted v1.0
      // envelope. Transport metadata is carried in message attributes on both.
      MessageBody: JSON.stringify(event.payload),
      MessageAttributes: Object.fromEntries(
        Object.entries(attributes).map(([Name, StringValue]) => [Name, { DataType: "String", StringValue }]),
      ),
      ...(this.queueUrl.endsWith(".fifo") ? {
        MessageGroupId: createHash("sha256").update(`${event.aggregateType}:${event.aggregateId}`).digest("hex"),
        MessageDeduplicationId: createHash("sha256").update(event.eventId).digest("hex"),
      } : {}),
    };
    await this.client.send(new SendMessageCommand(input));
  }
}

export function startOutboxPublisher(
  repository: OutboxRepository,
  publisher: EventPublisher,
  options: WorkerOptions,
  intervalMs: number,
  log: (entry: Record<string, unknown>) => void = (entry) => console.log(JSON.stringify(entry)),
): { stop(): Promise<void> } {
  let stopped = false;
  let timer: NodeJS.Timeout | undefined;
  let inFlight: Promise<void> | undefined;
  const tick = () => {
    if (stopped) return Promise.resolve();
    inFlight = (async () => {
      try {
        const result = await publishOutboxBatch(repository, publisher, options);
        if (result.claimed > 0) log({ event: "outbox.batch", ...result });
      } catch {
        log({ event: "outbox.batch_failed", errorCode: "outbox_repository_unavailable" });
      } finally {
        if (!stopped) timer = setTimeout(() => { void tick(); }, intervalMs);
      }
    })();
    return inFlight;
  };
  void tick();
  return {
    stop() {
      stopped = true;
      if (timer) clearTimeout(timer);
      return inFlight ?? Promise.resolve();
    },
  };
}
