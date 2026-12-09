import test from "node:test";
import assert from "node:assert/strict";
import { WebhookService, validateDealWon, type AcceptanceStore, type DealWon } from "../src/webhook.js";
class MemoryStore implements AcceptanceStore {
  rows=new Map<string,{fingerprint:string;operationId:string}>(); orders=0; outbox=0;
  async accept(provider:string,event:DealWon,fp:string,op:string){const key=`${provider}:${event.eventId}`; const row=this.rows.get(key); if(row)return row.fingerprint===fp?{kind:"duplicate" as const,operationId:row.operationId}:{kind:"conflict" as const}; this.rows.set(key,{fingerprint:fp,operationId:op});this.orders++;this.outbox++;return {kind:"created" as const,operationId:op};}
}
const event:DealWon={eventId:"evt_demo_001",eventType:"deal.won",schemaVersion:"1.0",source:"mock-crm",occurredAt:"2026-01-15T10:00:00Z",correlationId:"corr_demo_001",data:{dealId:"deal_demo_001",accountId:"acct_demo_001",currency:"EUR",amountMinor:125000}};
test("accepts once and replays the original operation for identical event",async()=>{const s=new MemoryStore();const service=new WebhookService(s);const first=await service.ingest("mock-crm",event);const second=await service.ingest("mock-crm",event);assert.equal(first.status,202);assert.equal(second.status,200);assert.equal(first.body.replayed,false);assert.equal(second.body.replayed,true);assert.equal(second.body.operationId,first.body.operationId);assert.equal(s.orders,1);assert.equal(s.outbox,1);});
test("rejects changed payload with reused provider event ID",async()=>{const s=new MemoryStore();const service=new WebhookService(s);await service.ingest("mock-crm",event);const changed={...event,data:{...event.data,amountMinor:125001}};assert.equal((await service.ingest("mock-crm",changed)).status,409);assert.equal(s.orders,1);});
test("rejects invalid currency, missing IDs, and unsupported schema before writes",async()=>{const s=new MemoryStore();const service=new WebhookService(s);for(const bad of [{...event,data:{...event.data,currency:"ZZZ"}},{...event,eventId:""},{...event,schemaVersion:"2.0"}]) assert.equal((await service.ingest("mock-crm",bad)).status,400);assert.equal(s.orders,0);});
test("matches the published schema: rejects unknown keys, zero amounts, and non-RFC3339 timestamps", () => {
  assert.equal(validateDealWon(event), true);
  assert.equal(validateDealWon({ ...event, extra: "uncontracted" }), false);
  assert.equal(validateDealWon({ ...event, data: { ...event.data, extra: "uncontracted" } }), false);
  assert.equal(validateDealWon({ ...event, data: { ...event.data, amountMinor: 0 } }), false);
  assert.equal(validateDealWon({ ...event, occurredAt: "January 15, 2026" }), false);
  assert.equal(validateDealWon({ ...event, occurredAt: "2026-02-30T10:00:00Z" }), false);
});
test("serializes concurrent duplicates to one logical operation",async()=>{const s=new MemoryStore();const service=new WebhookService(s);const results=await Promise.all(Array.from({length:20},()=>service.ingest("mock-crm",event)));const accepted=results.filter((r):r is Extract<typeof r,{status:202|200}>=>r.status===202||r.status===200);assert.equal(accepted.length,20);assert.equal(accepted.filter(r=>r.status===202).length,1);assert.equal(accepted.filter(r=>r.status===200).length,19);const operationIds=new Set(accepted.map(r=>r.body.operationId));assert.equal(operationIds.size,1);assert.equal(accepted.filter(r=>r.body.replayed).length,19);assert.equal(s.orders,1);assert.equal(s.outbox,1);});
