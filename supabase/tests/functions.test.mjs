// node --experimental-strip-types supabase/tests/functions.test.mjs  (needs a local Postgres loaded with seed.sql)
import assert from "node:assert"; import crypto from "node:crypto"; import { execFileSync } from "node:child_process";
const psql = (q) => execFileSync("psql", [process.env.PG ?? "postgres:///t?host=/tmp&port=5499&user=postgres", "-qAt", "-v", "ON_ERROR_STOP=1", "-c", q], { stdio: ["ignore", "pipe", "pipe"] }).toString().trim();
const envs = { SUPABASE_URL: "https://x.supabase.co", SUPABASE_SERVICE_ROLE_KEY: "svc", TWILIO_ACCOUNT_SID: "AC1", TWILIO_AUTH_TOKEN: "tok", APP_URL: "https://app" };
globalThis.Deno = { env: { get: (k) => envs[k] }, serve() {} };
const q = (v) => v == null ? "null" : `$q$${typeof v === "object" ? JSON.stringify(v) : v}$q$`;
const out = [];
globalThis.fetch = async (url, o) => {
  if (url.includes("twilio")) { out.push(Object.fromEntries(o.body)); return Response.json({ sid: "SM" + out.length }); }
  const b = JSON.parse(o.body), fn = url.match(/rpc\/(\w+)/)?.[1];
  try {
    if (!fn) { psql(`update messages set status='${b.status}' where id='${url.split("eq.")[1]}'`); return new Response(null, { status: 204 }); }
    if (fn === "claim_outbox") return Response.json(JSON.parse(psql(`select coalesce(json_agg(x),'[]') from claim_outbox('{${b.p_channels}}') x`)));
    const r = psql(`select ${fn}(${Object.entries(b).map(([k, v]) => `${k} => ${q(v)}`)})`);
    return fn === "agent_call" ? Response.json(JSON.parse(r)) : new Response(null, { status: 204 });
  } catch (e) { return Response.json({ message: e.stderr.toString().match(/ERROR:\s+(.*)/)[1] }, { status: 400 }); }
};
const mcp = (await import("../functions/mcp/index.ts")).handler, msg = (await import("../functions/messaging/index.ts")).handler;
const key = psql(`select set_config('request.jwt.claim.sub','00000000-0000-0000-0000-000000000001',false); select create_agent_key((select id from orgs limit 1),'Grok Bot')`).split("\n").pop();
const rpc = async (method, params, k = key) => mcp(new Request("https://x/mcp", { method: "POST", headers: { Authorization: "Bearer " + k }, body: JSON.stringify({ jsonrpc: "2.0", id: 1, method, params }) }));
const tool = async (name, args) => (await (await rpc("tools/call", { name, arguments: args })).json()).result;
assert.equal((await rpc("tools/list", {}, "nope")).status, 401);
assert.equal((await (await rpc("initialize", { protocolVersion: "2025-06-18" })).json()).result.protocolVersion, "2025-06-18");
assert.equal((await (await rpc("tools/list")).json()).result.tools.length, 7);
const brief = JSON.parse((await tool("briefing", {})).content[0].text);
const text = brief.new_messages[0];
// The real loop: a text comes in, the agent drafts a change order and asks.
const co = JSON.parse((await tool("create_record", { table: "change_orders", data: { job_id: text.job_id, title: "Extra fitting", cost: 100, price: 130, days: 0, status: "approved" } })).content[0].text);
assert.equal(co.status, "draft");
const ask = JSON.parse((await tool("request_approval", { kind: "change_order", title: "Extra fitting", payload: { change_order_id: co.id } })).content[0].text);
assert.ok(ask.approval_id);
await tool("handle_message", { id: text.id, intent: "cost" });
assert.equal(JSON.parse((await tool("briefing", {})).content[0].text).new_messages.length, 0);
assert.equal((await tool("update_record", { table: "change_orders", id: co.id, data: { status: "approved" } })).isError, true);
// Texting out and in
psql(`update orgs set sms_number='+15550009999'; insert into messages(org_id,contact_id,direction,channel,body,address,status) select org_id,id,'out','sms','Hello',phone,'queued' from contacts where name like 'Copper%'`);
assert.equal((await (await msg(new Request("https://x/messaging/send", { method: "POST" }))).json()).sent, 1);
assert.equal(out[0].To, "+15555550111");
assert.equal((await (await msg(new Request("https://x/messaging/send", { method: "POST" }))).json()).sent, 0);
const p = new URLSearchParams({ To: "+15550009999", From: "+15555550111", Body: "On my way", MessageSid: "SMin1" });
const sig = crypto.createHmac("sha1", "tok").update("https://x.supabase.co/functions/v1/messaging/inbound" + [...p.keys()].sort().map((k) => k + p.get(k)).join("")).digest("base64");
const inbound = (s) => msg(new Request("https://x/messaging/inbound", { method: "POST", headers: { "X-Twilio-Signature": s }, body: p.toString() }));
assert.equal((await inbound("bad")).status, 403);
assert.equal((await inbound(sig)).status, 200); await inbound(sig);
assert.equal(psql("select count(*) from messages m join contacts c on c.id=m.contact_id where m.body='On my way' and c.name like 'Copper%'"), "1");
console.log("function tests passed");
