import assert from "node:assert/strict";
import test from "node:test";
import { resolveOutboxPublisherConfig } from "../src/outbox-config.js";

test("disabled outbox does not require cloud-specific settings", () => {
  assert.deepEqual(resolveOutboxPublisherConfig({ OUTBOX_PUBLISHER_ENABLED: "false" }), { enabled: false });
});

test("enabled outbox preserves Google Pub/Sub as the default provider", () => {
  assert.deepEqual(resolveOutboxPublisherConfig({
    OUTBOX_PUBLISHER_ENABLED: "true",
    PUBSUB_TOPIC: "aegisrev-order-accepted",
  }), { enabled: true, provider: "google-pubsub", topic: "aegisrev-order-accepted" });
});

test("AWS SQS provider requires a region and HTTPS queue URL", () => {
  assert.deepEqual(resolveOutboxPublisherConfig({
    OUTBOX_PUBLISHER_ENABLED: "true",
    OUTBOX_PROVIDER: "aws-sqs",
    AWS_REGION: "ap-southeast-1",
    SQS_QUEUE_URL: "https://sqs.ap-southeast-1.amazonaws.com/123456789012/aegisrev-order-accepted",
  }), {
    enabled: true,
    provider: "aws-sqs",
    region: "ap-southeast-1",
    queueUrl: "https://sqs.ap-southeast-1.amazonaws.com/123456789012/aegisrev-order-accepted",
  });
  assert.throws(() => resolveOutboxPublisherConfig({ OUTBOX_PUBLISHER_ENABLED: "true", OUTBOX_PROVIDER: "aws-sqs" }), /AWS_REGION is required/);
  assert.throws(() => resolveOutboxPublisherConfig({ OUTBOX_PUBLISHER_ENABLED: "true", OUTBOX_PROVIDER: "aws-sqs", AWS_REGION: "ap-southeast-1" }), /SQS_QUEUE_URL is required/);
  assert.throws(() => resolveOutboxPublisherConfig({ OUTBOX_PUBLISHER_ENABLED: "true", OUTBOX_PROVIDER: "aws-sqs", AWS_REGION: "ap-southeast-1", SQS_QUEUE_URL: "http://localhost/queue" }), /must use HTTPS/);
});

test("rejects invalid provider and enablement values instead of silently disabling", () => {
  assert.throws(() => resolveOutboxPublisherConfig({ OUTBOX_PUBLISHER_ENABLED: "yes" }), /must be 'true' or 'false'/);
  assert.throws(() => resolveOutboxPublisherConfig({ OUTBOX_PUBLISHER_ENABLED: "true", OUTBOX_PROVIDER: "unknown" }), /OUTBOX_PROVIDER must be/);
  assert.throws(() => resolveOutboxPublisherConfig({ OUTBOX_PUBLISHER_ENABLED: "true", PUBSUB_TOPIC: "" }), /PUBSUB_TOPIC is required/);
});
