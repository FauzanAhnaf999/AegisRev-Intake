import { createHash, randomUUID } from "node:crypto";

export type DealWon = {
  eventId: string; eventType: "deal.won"; schemaVersion: "1.0"; source: string;
  occurredAt: string; correlationId: string;
  data: { dealId: string; accountId: string; currency: string; amountMinor: number };
};
export type Accepted = {
  operationId: string;
  eventId: string;
  status: "ACCEPTED";
  replayed: boolean;
};
export type Result =
  | { status: 202 | 200; body: Accepted }
  | { status: 409; body: { error: "idempotency_conflict" } }
  | { status: 400; body: { error: "invalid_event" } };
export type Order = { id: string; source: string; eventId: string; dealId: string; accountId: string; amountMinor: number; currency: string };
export interface AcceptanceStore {
  accept(provider: string, event: DealWon, fingerprint: string, operationId: string, order: Order): Promise<{ kind: "created" | "duplicate" | "conflict"; operationId?: string }>;
}

const currencies = new Set(["USD", "EUR", "GBP", "IDR"]);
const id = /^[a-zA-Z0-9][a-zA-Z0-9._:-]{0,127}$/;
const eventDateTime = /^(\d{4})-(\d{2})-(\d{2})T(?:[01]\d|2[0-3]):[0-5]\d:[0-5]\d(?:\.\d+)?(?:Z|[+-](?:[01]\d|2[0-3]):[0-5]\d)$/;
const eventKeys = new Set(["eventId", "eventType", "schemaVersion", "source", "occurredAt", "correlationId", "data"]);
const dataKeys = new Set(["dealId", "accountId", "currency", "amountMinor"]);

function hasOnlyKeys(value: Record<string, unknown>, allowed: Set<string>): boolean {
  return Object.keys(value).every((key) => allowed.has(key));
}

function isRfc3339DateTime(value: string): boolean {
  const match = eventDateTime.exec(value);
  if (!match || !Number.isFinite(Date.parse(value))) return false;
  const dateOnly = `${match[1]}-${match[2]}-${match[3]}`;
  return new Date(`${dateOnly}T00:00:00.000Z`).toISOString().slice(0, 10) === dateOnly;
}

export function validateDealWon(value: unknown): value is DealWon {
  if (!value || typeof value !== "object" || Array.isArray(value)) return false;
  const e = value as Record<string, unknown>;
  if (!hasOnlyKeys(e, eventKeys)) return false;
  const d = e.data;
  if (e.eventType !== "deal.won" || e.schemaVersion !== "1.0" || typeof e.source !== "string" || !id.test(e.source)) return false;
  if (typeof e.eventId !== "string" || !id.test(e.eventId) || typeof e.correlationId !== "string" || !id.test(e.correlationId)) return false;
  if (typeof e.occurredAt !== "string" || !isRfc3339DateTime(e.occurredAt)) return false;
  if (!d || typeof d !== "object" || Array.isArray(d)) return false;
  const data = d as Record<string, unknown>;
  if (!hasOnlyKeys(data, dataKeys)) return false;
  return typeof data.dealId === "string" && id.test(data.dealId) && typeof data.accountId === "string" && id.test(data.accountId)
    && typeof data.currency === "string" && currencies.has(data.currency)
    && Number.isSafeInteger(data.amountMinor) && (data.amountMinor as number) > 0;
}
function stable(value: unknown): string {
  if (Array.isArray(value)) return `[${value.map(stable).join(",")}]`;
  if (value && typeof value === "object") return `{${Object.entries(value).sort(([a],[b])=>a.localeCompare(b)).map(([k,v])=>`${JSON.stringify(k)}:${stable(v)}`).join(",")}}`;
  return JSON.stringify(value);
}
export function fingerprint(event: DealWon): string { return createHash("sha256").update(stable(event)).digest("hex"); }
export class WebhookService {
  constructor(private readonly store: AcceptanceStore) {}
  async ingest(provider: string, value: unknown): Promise<Result> {
    if (!validateDealWon(value) || value.source !== provider) return {status:400,body:{error:"invalid_event"}};
    const event=value; const operationId=randomUUID();
    const order: Order={id:randomUUID(),source:provider,eventId:event.eventId,dealId:event.data.dealId,accountId:event.data.accountId,amountMinor:event.data.amountMinor,currency:event.data.currency};
    const outcome=await this.store.accept(provider,event,fingerprint(event),operationId,order);
    if (outcome.kind === "conflict") return { status: 409, body: { error: "idempotency_conflict" } };
    const replayed = outcome.kind === "duplicate";
    return {
      status: replayed ? 200 : 202,
      body: {
        operationId: outcome.operationId ?? operationId,
        eventId: event.eventId,
        status: "ACCEPTED",
        replayed,
      },
    };
  }
}
