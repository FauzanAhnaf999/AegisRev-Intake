/**
 * Provider boundary helpers for the AegisRev reference implementation.
 * No secrets or provider payloads are logged by this module.
 */
import { createHmac, timingSafeEqual } from 'node:crypto';

export function verifyHmacWebhook({ rawBody, timestamp, signature, secret, nowSeconds = Math.floor(Date.now() / 1000), toleranceSeconds = 300 }) {
  if (!Buffer.isBuffer(rawBody)) throw new TypeError('rawBody must be the original Buffer');
  const timestampText = typeof timestamp === 'number' ? String(timestamp) : timestamp;
  if (!secret || typeof signature !== 'string' || !/^sha256=[a-f0-9]{64}$/i.test(signature)
    || typeof timestampText !== 'string' || !/^\d{10}$/.test(timestampText)) return false;
  const stamp = Number(timestampText);
  if (Math.abs(nowSeconds - stamp) > toleranceSeconds) return false;
  const expected = createHmac('sha256', secret).update(`${stamp}.`).update(rawBody).digest();
  const suppliedText = signature.slice('sha256='.length);
  if (!/^[a-f0-9]{64}$/i.test(suppliedText)) return false;
  const supplied = Buffer.from(suppliedText, 'hex');
  return supplied.length === expected.length && timingSafeEqual(supplied, expected);
}

export function computeHmacSignature({ rawBody, timestamp, secret }) {
  if (!Buffer.isBuffer(rawBody)) throw new TypeError('rawBody must be the original Buffer');
  return `sha256=${createHmac('sha256', secret).update(`${timestamp}.`).update(rawBody).digest('hex')}`;
}

export function retryDelayMs({ attempt, baseDelayMs = 250, maxDelayMs = 10_000, random = Math.random, retryAfterMs = 0 }) {
  if (!Number.isInteger(attempt) || attempt < 1) throw new RangeError('attempt must be >= 1');
  const ceiling = Math.min(maxDelayMs, baseDelayMs * (2 ** (attempt - 1)));
  const jittered = Math.floor(random() * ceiling); // full jitter avoids synchronized retries
  return Math.max(jittered, Math.min(maxDelayMs, Math.max(0, retryAfterMs)));
}

export function shouldRetryResponse({ status, attempt, maxAttempts = 5 }) {
  if (attempt >= maxAttempts) return false;
  return status === 408 || status === 425 || status === 429 || status >= 500;
}

/**
 * Call only with a stable provider idempotency key. An exception after sending
 * may mean the provider committed the effect; reconcile before resending.
 */
export async function callWithRetry(operation, {
  idempotencyKey,
  maxAttempts = 5,
  timeoutMs = 5_000,
  baseDelayMs = 250,
  maxDelayMs = 10_000,
  sleep = ms => new Promise(resolve => setTimeout(resolve, ms)),
  random = Math.random,
  reconcileAmbiguous,
}) {
  if (!idempotencyKey) throw new TypeError('stable idempotencyKey is required');
  let lastError;
  for (let attempt = 1; attempt <= maxAttempts; attempt += 1) {
    const controller = new AbortController();
    const timeout = setTimeout(() => controller.abort(new Error('adapter timeout')), timeoutMs);
    let result;
    try {
      result = await operation({ attempt, idempotencyKey, signal: controller.signal });
    } catch (error) {
      lastError = error;
      clearTimeout(timeout);
      if (reconcileAmbiguous) {
        const reconciled = await reconcileAmbiguous({ idempotencyKey, error, attempt });
        if (reconciled?.found) return reconciled.result;
      }
      if (attempt === maxAttempts) throw lastError;
      await sleep(retryDelayMs({ attempt, baseDelayMs, maxDelayMs, random }));
      continue;
    } finally {
      clearTimeout(timeout);
    }
    if (result.status >= 200 && result.status < 300) return result;
    if (!shouldRetryResponse({ status: result.status, attempt, maxAttempts })) return result;
    const retryAfter = Number(result.headers?.get?.('retry-after'));
    const retryAfterMs = Number.isFinite(retryAfter) ? retryAfter * 1000 : 0;
    await sleep(retryDelayMs({ attempt, baseDelayMs, maxDelayMs, random, retryAfterMs }));
  }
  throw lastError ?? new Error('retry budget exhausted');
}
