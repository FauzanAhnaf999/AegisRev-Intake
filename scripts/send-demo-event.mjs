import { readFile } from 'node:fs/promises';
import { computeHmacSignature } from '../adapters/reliability.mjs';

const args = new Set(process.argv.slice(2));
const secret = process.env.WEBHOOK_SECRET;
const baseUrl = process.env.AEGISREV_URL ?? 'http://127.0.0.1:3001';
if (!secret) {
  console.error('Set WEBHOOK_SECRET to the same local demo secret used by the service.');
  process.exit(2);
}

const event = JSON.parse(await readFile(new URL('../examples/deal-won-event.valid.json', import.meta.url), 'utf8'));
if (args.has('--conflict')) event.data.amountMinor += 100;
const rawBody = Buffer.from(JSON.stringify(event));
const timestamp = String(Math.floor(Date.now() / 1000));
const response = await fetch(`${baseUrl}/v1/webhooks/crm/deals-won`, {
  method: 'POST',
  headers: {
    'content-type': 'application/json',
    'idempotency-key': `${event.source}:${event.eventId}`,
    'x-webhook-timestamp': timestamp,
    'x-webhook-signature': computeHmacSignature({ rawBody, timestamp, secret }),
  },
  body: rawBody,
});
console.log(`HTTP ${response.status}`);
console.log(await response.text());
if (!response.ok && response.status !== 409) process.exitCode = 1;
