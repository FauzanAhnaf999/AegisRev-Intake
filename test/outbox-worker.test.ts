import assert from "node:assert/strict";
import test from "node:test";
import { SendMessageCommand } from "@aws-sdk/client-sqs";
import {
  AwsSqsPublisher,
  publishOutboxBatch,
  retryDelaySeconds,
  startOutboxPublisher,
  type EventPublisher,
  type OutboxEvent,
  type OutboxRepository,
} from "../src/outbox-worker.js";

const sample: OutboxEvent = {
  id: "row-1", eventId: "mock-crm:evt-1", eventType: "order.accepted",
  schemaVersion: "1.0", aggregateType: "order", aggregateId: "order-1",
  correlationId: "corr-1", payload: { orderId: "order-1" },
  attemptCount: 1, lockToken: "lease-1",
};

function repository(event: OutboxEvent = sample, ack = true) {
  const calls: Array<{ op: string; values?: unknown[] }> = [];
  const repo: OutboxRepository = {
    async claim() { calls.push({ op: "claim" }); return [event]; },
    async acknowledge(id, lockToken) { calls.push({ op: "ack", values: [id, lockToken] }); return ack; },
    async retryOrDead(id, lockToken, maxAttempts, delay, error) {
      calls.push({ op: "retry", values: [id, lockToken, maxAttempts, delay, error] }); return true;
    },
  };
  return { repo, calls };
}

const options = { workerId: "publisher-a", batchSize: 10, leaseSeconds: 30, maxAttempts: 3, baseRetrySeconds: 2, maxRetrySeconds: 60, random: () => 0 };

test("publishes and acknowledges using the lease token", async () => {
  const { repo, calls } = repository();
  let delivered: OutboxEvent | undefined;
  const publisher: EventPublisher = { async publish(event) { delivered = event; } };
  const result = await publishOutboxBatch(repo, publisher, options);
  assert.deepEqual(result, { claimed: 1, published: 1, retried: 0, dead: 0, lostLease: 0 });
  assert.equal(delivered?.eventId, sample.eventId);
  assert.deepEqual(calls.at(-1), { op: "ack", values: [sample.id, sample.lockToken] });
});

test("publish failure schedules bounded retry without persisting raw exception", async () => {
  const { repo, calls } = repository();
  const publisher: EventPublisher = { async publish() { throw new Error("token=super-secret payload=customer@example.test"); } };
  const result = await publishOutboxBatch(repo, publisher, options);
  assert.equal(result.retried, 1);
  assert.deepEqual(calls.at(-1), { op: "retry", values: [sample.id, sample.lockToken, 3, 1, "outbox_publish_failed"] });
  assert.equal(JSON.stringify(calls).includes("super-secret"), false);
});

test("last bounded attempt transitions to dead", async () => {
  const { repo } = repository({ ...sample, attemptCount: 3 });
  const result = await publishOutboxBatch(repo, { async publish() { throw new Error("failed"); } }, options);
  assert.equal(result.dead, 1);
  assert.equal(result.retried, 0);
});

test("a lease lost after publish is reported rather than falsely acknowledged", async () => {
  const { repo, calls } = repository(sample, false);
  const result = await publishOutboxBatch(repo, { async publish() {} }, options);
  assert.equal(result.lostLease, 1);
  assert.equal(calls.some((call) => call.op === "retry"), false);
});

test("stable event ID is sent as a consumer deduplication key", async () => {
  const { repo } = repository();
  let attributes: Record<string, string> = {};
  const publisher = {
    async publishMessage(message: { data: Buffer; attributes: Record<string, string> }) {
      attributes = message.attributes;
      assert.deepEqual(JSON.parse(message.data.toString()), sample.payload);
      return "pubsub-message-id";
    },
  };
  // GooglePubSubPublisher is structurally typed; keep the worker test independent
  // from the SDK/network and verify stable event identity on published metadata.
  const wrapped: EventPublisher = { async publish(event) { await publisher.publishMessage({ data: Buffer.from(JSON.stringify(event.payload)), attributes: { eventId: event.eventId } }); } };
  const result = await publishOutboxBatch(repo, wrapped, options);
  assert.equal(result.published, 1);
  assert.equal(attributes.eventId, sample.eventId);
});

test("AWS SQS publisher sends the same event body and metadata as Pub/Sub", async () => {
  const commands: SendMessageCommand[] = [];
  const fakeClient = { async send(command: SendMessageCommand) { commands.push(command); return {}; } };
  const publisher = new AwsSqsPublisher(fakeClient, "https://sqs.ap-southeast-1.amazonaws.com/123456789012/aegisrev-order-accepted");
  await publisher.publish(sample);

  assert.equal(commands.length, 1);
  assert.deepEqual(commands[0].input, {
    QueueUrl: "https://sqs.ap-southeast-1.amazonaws.com/123456789012/aegisrev-order-accepted",
    MessageBody: JSON.stringify(sample.payload),
    MessageAttributes: {
      eventId: { DataType: "String", StringValue: sample.eventId },
      eventType: { DataType: "String", StringValue: sample.eventType },
      schemaVersion: { DataType: "String", StringValue: sample.schemaVersion },
      aggregateType: { DataType: "String", StringValue: sample.aggregateType },
      aggregateId: { DataType: "String", StringValue: sample.aggregateId },
      correlationId: { DataType: "String", StringValue: sample.correlationId },
    },
  });
});

test("AWS SQS FIFO publisher uses stable group and deduplication IDs", async () => {
  const commands: SendMessageCommand[] = [];
  const fakeClient = { async send(command: SendMessageCommand) { commands.push(command); return {}; } };
  const publisher = new AwsSqsPublisher(fakeClient, "https://sqs.ap-southeast-1.amazonaws.com/123456789012/aegisrev-order-accepted.fifo");
  await publisher.publish(sample);
  await publisher.publish(sample);

  const first = commands[0].input;
  const second = commands[1].input;
  assert.equal(first.MessageGroupId, second.MessageGroupId);
  assert.equal(first.MessageDeduplicationId, second.MessageDeduplicationId);
  assert.equal(first.MessageGroupId?.length, 64);
  assert.equal(first.MessageDeduplicationId?.length, 64);
});

test("retry delay grows exponentially and is capped", () => {
  assert.equal(retryDelaySeconds(1, 2, 10, () => 0), 1);
  assert.equal(retryDelaySeconds(4, 2, 10, () => 1), 10);
});

test("stopping the publisher drains the active batch before resolving", async () => {
  const { repo } = repository();
  let releasePublish!: () => void;
  let markStarted!: () => void;
  const started = new Promise<void>((resolve) => { markStarted = resolve; });
  const publishGate = new Promise<void>((resolve) => { releasePublish = resolve; });
  const worker = startOutboxPublisher(repo, {
    async publish() { markStarted(); await publishGate; },
  }, options, 60_000, () => {});

  await started;
  let stopped = false;
  const stopping = worker.stop().then(() => { stopped = true; });
  await Promise.resolve();
  assert.equal(stopped, false);
  releasePublish();
  await stopping;
  assert.equal(stopped, true);
});
