import test from 'node:test';
import assert from 'node:assert/strict';
import { computeHmacSignature, verifyHmacWebhook, retryDelayMs, shouldRetryResponse, callWithRetry } from './reliability.mjs';

test('HMAC verification uses raw bytes, freshness window and constant-time comparison', () => {
  const rawBody = Buffer.from('{"eventId":"evt_1"}');
  const timestamp = 1_700_000_000;
  const signature = computeHmacSignature({ rawBody, timestamp, secret: 'test-secret' });
  assert.equal(verifyHmacWebhook({ rawBody, timestamp, signature, secret: 'test-secret', nowSeconds: timestamp }), true);
  assert.equal(verifyHmacWebhook({ rawBody: Buffer.from('{ "eventId":"evt_1"}'), timestamp, signature, secret: 'test-secret', nowSeconds: timestamp }), false);
  assert.equal(verifyHmacWebhook({ rawBody, timestamp, signature, secret: 'test-secret', nowSeconds: timestamp + 301 }), false);
  assert.equal(verifyHmacWebhook({ rawBody, timestamp, signature: signature.slice('sha256='.length), secret: 'test-secret', nowSeconds: timestamp }), false);
  assert.equal(verifyHmacWebhook({ rawBody, timestamp: ` ${timestamp}`, signature, secret: 'test-secret', nowSeconds: timestamp }), false);
});

test('retry delay is bounded and honors Retry-After', () => {
  assert.equal(retryDelayMs({ attempt: 2, baseDelayMs: 100, maxDelayMs: 500, random: () => 0.5 }), 100);
  assert.equal(retryDelayMs({ attempt: 5, baseDelayMs: 100, maxDelayMs: 500, random: () => 1, retryAfterMs: 900 }), 500);
  assert.equal(shouldRetryResponse({ status: 429, attempt: 1 }), true);
  assert.equal(shouldRetryResponse({ status: 400, attempt: 1 }), false);
  assert.equal(shouldRetryResponse({ status: 503, attempt: 5, maxAttempts: 5 }), false);
});

test('ambiguous timeout is reconciled before another send', async () => {
  let sends = 0;
  let reconciles = 0;
  const result = await callWithRetry(async () => {
    sends += 1;
    throw new Error('socket closed after request');
  }, {
    idempotencyKey: 'order:1',
    maxAttempts: 3,
    reconcileAmbiguous: async () => { reconciles += 1; return { found: true, result: { status: 200, body: 'already created' } }; },
  });
  assert.equal(sends, 1);
  assert.equal(reconciles, 1);
  assert.equal(result.status, 200);
});

test('429 retry passes stable idempotency key and signal', async () => {
  const waits = [];
  const keys = [];
  let sends = 0;
  const result = await callWithRetry(async ({ idempotencyKey, signal }) => {
    assert.ok(signal instanceof AbortSignal);
    keys.push(idempotencyKey);
    sends += 1;
    return sends === 1 ? { status: 429, headers: new Headers({ 'retry-after': '2' }) } : { status: 200 };
  }, { idempotencyKey: 'invoice:1', sleep: async ms => waits.push(ms), random: () => 0 });
  assert.equal(result.status, 200);
  assert.deepEqual(keys, ['invoice:1', 'invoice:1']);
  assert.deepEqual(waits, [2_000]);
});
