import { createServer, type IncomingMessage, type ServerResponse } from "node:http";
import { Pool } from "pg";
import { PubSub } from "@google-cloud/pubsub";
import { SQSClient } from "@aws-sdk/client-sqs";
import { hasValidBearerToken } from "./auth.js";
import { verifyHmacWebhook } from "../adapters/reliability.mjs";
import { PostgresAcceptanceStore } from "./postgres-store.js";
import { AwsSqsPublisher, GooglePubSubPublisher, PostgresOutboxRepository, startOutboxPublisher } from "./outbox-worker.js";
import { resolveOutboxPublisherConfig } from "./outbox-config.js";
import { WebhookService } from "./webhook.js";

const maxBodyBytes = 64 * 1024;
const signatureToleranceSeconds = 300;
const webhookPath = "/v1/webhooks/crm/deals-won";
const provider = "mock-crm";
const databaseUrl = process.env.DATABASE_URL;
const cloudSqlHost = process.env.PGHOST;
const cloudSqlUser = process.env.PGUSER;
const cloudSqlDatabase = process.env.PGDATABASE;
const signingSecret = process.env.WEBHOOK_SECRET;
const statusApiToken = process.env.STATUS_API_TOKEN;
const outboxConfig = resolveOutboxPublisherConfig(process.env);

if (!databaseUrl && !(cloudSqlHost && cloudSqlUser && cloudSqlDatabase)) {
  throw new Error("Set DATABASE_URL or PGHOST, PGUSER, and PGDATABASE");
}
if (!signingSecret) throw new Error("WEBHOOK_SECRET is required");
if (Buffer.byteLength(signingSecret, "utf8") < 32) {
  throw new Error("WEBHOOK_SECRET must contain at least 32 bytes; generate a fresh random secret for each environment");
}
if (!statusApiToken) throw new Error("STATUS_API_TOKEN is required");
if (Buffer.byteLength(statusApiToken, "utf8") < 32) {
  throw new Error("STATUS_API_TOKEN must contain at least 32 bytes; generate a separate random token for each environment");
}

// pg reads PGHOST/PGUSER/PGPASSWORD/PGDATABASE from the environment. In Cloud
// Run, PGHOST points at the Cloud SQL Unix socket mounted at /cloudsql.
const pool = databaseUrl
  ? new Pool({ connectionString: databaseUrl })
  : new Pool();
const acceptanceStore = new PostgresAcceptanceStore(pool);
const service = new WebhookService(acceptanceStore);

let sqsClient: SQSClient | undefined;
const outboxPublisher = !outboxConfig.enabled ? undefined
  : outboxConfig.provider === "google-pubsub"
    ? new GooglePubSubPublisher(new PubSub().topic(outboxConfig.topic))
    : (() => {
        // The SDK default credential provider chain uses the attached runtime
        // role in AWS. Never configure access keys in application code.
        sqsClient = new SQSClient({ region: outboxConfig.region });
        return new AwsSqsPublisher(sqsClient, outboxConfig.queueUrl);
      })();
const outboxWorker = outboxPublisher
  ? startOutboxPublisher(
      new PostgresOutboxRepository(pool),
      outboxPublisher,
      {
        batchSize: 10,
        leaseSeconds: 60,
        maxAttempts: 8,
        baseRetrySeconds: 2,
        maxRetrySeconds: 300,
      },
      2_000,
    )
  : undefined;

function problem(res: ServerResponse, status: number, title: string, detail: string, correlationId?: string) {
  const body = {
    type: "about:blank",
    title,
    status,
    detail,
    ...(correlationId ? { correlationId } : {}),
  };
  res.writeHead(status, { "content-type": "application/problem+json" }).end(JSON.stringify(body));
}

async function readRawBody(req: IncomingMessage): Promise<Buffer | undefined> {
  const chunks: Buffer[] = [];
  let size = 0;
  for await (const chunk of req) {
    const bytes = Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk);
    size += bytes.length;
    if (size > maxBodyBytes) return undefined;
    chunks.push(bytes);
  }
  return Buffer.concat(chunks);
}

const server = createServer(async (req, res) => {
  res.setHeader("cache-control", "no-store");
  res.setHeader("x-content-type-options", "nosniff");
  const url = new URL(req.url ?? "/", "http://localhost");
  const operationMatch = url.pathname.match(/^\/v1\/operations\/([0-9a-f-]{36})$/i);
  if (req.method === "GET" && operationMatch) {
    if (!hasValidBearerToken(req.headers.authorization, statusApiToken)) {
      res.setHeader("www-authenticate", "Bearer");
      problem(res, 401, "Unauthorized", "A valid operations bearer token is required.");
      return;
    }
    try {
      const operation = await acceptanceStore.getStatus(operationMatch[1]);
      if (!operation) {
        problem(res, 404, "Not Found", "The requested operation was not found.");
        return;
      }
      res.writeHead(200, { "content-type": "application/json" }).end(JSON.stringify({
        operationId: operation.operationId,
        eventId: operation.eventId,
        status: operation.status.toUpperCase(),
        updatedAt: operation.updatedAt,
        ...(operation.failureCode ? { failureCode: operation.failureCode } : {}),
      }));
    } catch {
      res.setHeader("retry-after", "2");
      problem(res, 503, "Status unavailable", "Operation status could not be read.");
    }
    return;
  }

  if (req.method !== "POST" || url.pathname !== webhookPath) {
    problem(res, 404, "Not Found", "The requested resource was not found.");
    return;
  }

  const contentType = req.headers["content-type"];
  if (typeof contentType !== "string" || !/^application\/json(?:\s*;\s*charset=utf-8)?$/i.test(contentType)) {
    problem(res, 415, "Unsupported Media Type", "Content-Type must be application/json with optional UTF-8 charset.");
    return;
  }

  const rawBody = await readRawBody(req);
  if (!rawBody) {
    problem(res, 413, "Payload Too Large", `Request body must not exceed ${maxBodyBytes} bytes.`);
    return;
  }

  const timestamp = req.headers["x-webhook-timestamp"];
  const signature = req.headers["x-webhook-signature"];
  if (typeof timestamp !== "string" || typeof signature !== "string"
    || !verifyHmacWebhook({
      rawBody,
      timestamp,
      signature,
      secret: signingSecret,
      toleranceSeconds: signatureToleranceSeconds,
    })) {
    problem(res, 401, "Unauthorized", "Webhook signature is missing, invalid, or expired.");
    return;
  }

  let payload: unknown;
  try {
    payload = JSON.parse(rawBody.toString("utf8"));
  } catch {
    problem(res, 400, "Invalid request", "Request body must contain valid JSON.");
    return;
  }

  const body = payload && typeof payload === "object" ? payload as Record<string, unknown> : undefined;
  const eventId = typeof body?.eventId === "string" ? body.eventId : undefined;
  const expectedKey = eventId ? `${provider}:${eventId}` : undefined;
  const suppliedKey = req.headers["idempotency-key"];
  if (!expectedKey || suppliedKey !== expectedKey) {
    problem(res, 400, "Invalid request", "Idempotency-Key must match the authenticated provider and event ID.");
    return;
  }

  const result = await service.ingest(provider, payload).catch(() => undefined);
  if (!result) {
    // Do not expose database errors or request bodies. A retry with the same
    // provider/event identity remains safe because acceptance is idempotent.
    res.setHeader("retry-after", "2");
    problem(res, 503, "Acceptance unavailable", "The event could not be durably accepted. Retry with the same idempotency key.");
    return;
  }

  if (result.status === 409) {
    problem(res, 409, "Idempotency conflict", "This event ID was already accepted with different content.", typeof body?.correlationId === "string" ? body.correlationId : undefined);
    return;
  }
  if (result.status === 400) {
    problem(res, 400, "Invalid event", "The payload does not match the supported deal-won event contract.", typeof body?.correlationId === "string" ? body.correlationId : undefined);
    return;
  }
  if (!("operationId" in result.body)) {
    problem(res, 500, "Unexpected result", "The acceptance service returned an invalid response.");
    return;
  }

  res.writeHead(result.status, { "content-type": "application/json" }).end(JSON.stringify({
    operationId: result.body.operationId,
    eventId,
    status: "ACCEPTED",
    replayed: "replayed" in result.body ? result.body.replayed : result.status === 200,
  }));
});

const port = Number(process.env.PORT ?? 3001);
const host = process.env.HOST ?? (process.env.K_SERVICE ? "0.0.0.0" : "127.0.0.1");
server.requestTimeout = 15_000;
server.headersTimeout = 10_000;
server.keepAliveTimeout = 5_000;
server.listen(port, host, () => {
  // Never log secrets, signature headers, or event payloads.
  console.log(JSON.stringify({ event: "server.listening", port, webhookPath }));
});

async function shutdown() {
  await outboxWorker?.stop();
  await new Promise<void>((resolve, reject) => {
    server.close((error) => error ? reject(error) : resolve());
  });
  await pool.end();
  sqsClient?.destroy();
}
process.once("SIGINT", () => { void shutdown(); });
process.once("SIGTERM", () => { void shutdown(); });
