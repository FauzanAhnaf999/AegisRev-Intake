export type OutboxPublisherConfig =
  | { enabled: false }
  | { enabled: true; provider: "google-pubsub"; topic: string }
  | { enabled: true; provider: "aws-sqs"; region: string; queueUrl: string };

/** Resolve and validate transport config before opening the HTTP listener. */
export function resolveOutboxPublisherConfig(env: NodeJS.ProcessEnv): OutboxPublisherConfig {
  const enabledValue = env.OUTBOX_PUBLISHER_ENABLED;
  if (enabledValue !== undefined && enabledValue !== "true" && enabledValue !== "false") {
    throw new Error("OUTBOX_PUBLISHER_ENABLED must be 'true' or 'false'");
  }
  if (enabledValue !== "true") return { enabled: false };

  // Preserve the existing Google deployment path while allowing an explicit
  // provider choice. Unknown providers fail fast instead of silently disabling delivery.
  const provider = env.OUTBOX_PROVIDER ?? "google-pubsub";
  if (provider === "google-pubsub") {
    const topic = env.PUBSUB_TOPIC?.trim();
    if (!topic) throw new Error("PUBSUB_TOPIC is required when OUTBOX_PROVIDER=google-pubsub");
    return { enabled: true, provider, topic };
  }
  if (provider === "aws-sqs") {
    const queueUrl = env.SQS_QUEUE_URL?.trim();
    const region = env.AWS_REGION?.trim() || env.AWS_DEFAULT_REGION?.trim();
    if (!region) throw new Error("AWS_REGION is required when OUTBOX_PROVIDER=aws-sqs");
    if (!queueUrl) throw new Error("SQS_QUEUE_URL is required when OUTBOX_PROVIDER=aws-sqs");
    let parsed: URL;
    try { parsed = new URL(queueUrl); }
    catch { throw new Error("SQS_QUEUE_URL must be a valid HTTPS queue URL"); }
    if (parsed.protocol !== "https:") throw new Error("SQS_QUEUE_URL must use HTTPS");
    return { enabled: true, provider, region, queueUrl };
  }
  throw new Error("OUTBOX_PROVIDER must be 'google-pubsub' or 'aws-sqs'");
}
