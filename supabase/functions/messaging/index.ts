// /send    sends approved messages through Twilio (texts) and Resend (email). Safe to call any time: it only
//          touches messages already approved, and does nothing for a channel with no provider set up.
// /inbound Twilio webhook for replies. Rejected unless Twilio signed it.
const env = (k: string) => Deno.env.get(k) ?? "";
const db = async (fn: string, args: unknown) => {
  const r = await fetch(`${env("SUPABASE_URL")}/rest/v1/rpc/${fn}`, { method: "POST", headers: hdr(), body: JSON.stringify(args) });
  if (!r.ok) throw new Error(await r.text());
  return r.status === 204 ? null : r.json();
};
const hdr = () => ({ apikey: env("SUPABASE_SERVICE_ROLE_KEY"), Authorization: `Bearer ${env("SUPABASE_SERVICE_ROLE_KEY")}`, "Content-Type": "application/json" });
const mark = async (id: string, patch: unknown) => {
  const r = await fetch(`${env("SUPABASE_URL")}/rest/v1/messages?id=eq.${id}`, { method: "PATCH", headers: hdr(), body: JSON.stringify(patch) });
  if (!r.ok) console.error("could not save status", id, await r.text());
};

async function sendOne(m: any) {
  const portal = m.portal_token && env("APP_URL") ? `${env("APP_URL")}/#/portal/${m.portal_token}` : "";
  const body = m.body.replaceAll("\n\nView it here: {portal}", portal ? `\n\nView it here: ${portal}` : "");
  if (m.channel === "sms") {
    if (!m.from_number) throw new Error("Add your texting number in Settings.");
    const sid = env("TWILIO_ACCOUNT_SID");
    const r = await fetch(`https://api.twilio.com/2010-04-01/Accounts/${sid}/Messages.json`, {
      method: "POST", headers: { Authorization: "Basic " + btoa(`${sid}:${env("TWILIO_AUTH_TOKEN")}`) },
      body: new URLSearchParams({ To: m.address, From: m.from_number, Body: body }),
    });
    const j = await r.json(); if (!r.ok) throw new Error(j.message ?? "Twilio refused the message");
    return j.sid;
  }
  const r = await fetch("https://api.resend.com/emails", {
    method: "POST", headers: { Authorization: `Bearer ${env("RESEND_API_KEY")}`, "Content-Type": "application/json", "Idempotency-Key": m.id },
    body: JSON.stringify({ from: `${String(m.company).replace(/[<>"\r\n]/g, "")} <${env("EMAIL_FROM")}>`, to: [m.address], reply_to: m.reply_email || undefined, subject: m.subject || m.company, text: body }),
  });
  const j = await r.json(); if (!r.ok) throw new Error(j.message ?? "Email was refused");
  return j.id;
}

export async function validTwilio(url: string, params: URLSearchParams, sig: string, token: string) {
  const data = url + [...params.keys()].sort().map((k) => k + params.get(k)).join("");
  const key = await crypto.subtle.importKey("raw", new TextEncoder().encode(token), { name: "HMAC", hash: "SHA-1" }, false, ["verify"]);
  try { return await crypto.subtle.verify("HMAC", key, Uint8Array.from(atob(sig), (c) => c.charCodeAt(0)), new TextEncoder().encode(data)); } catch { return false; }
}

const CORS = { "Access-Control-Allow-Origin": "*", "Access-Control-Allow-Headers": "authorization, apikey, content-type, x-client-info" };
export async function handler(req: Request): Promise<Response> {
  if (req.method === "OPTIONS") return new Response(null, { headers: CORS });
  if (req.method !== "POST") return new Response("Use POST", { status: 405 });
  const path = new URL(req.url).pathname;
  if (path.endsWith("/inbound")) {
    const p = new URLSearchParams(await req.text()), token = env("TWILIO_AUTH_TOKEN");
    const publicUrl = `${env("SUPABASE_URL")}/functions/v1/messaging/inbound`;
    if (!token || !(await validTwilio(publicUrl, p, req.headers.get("X-Twilio-Signature") ?? "", token))) return new Response("Bad signature", { status: 403 });
    await db("receive_sms", { p_to: p.get("To"), p_from: p.get("From"), p_body: p.get("Body") || "(photo or empty text)", p_sid: p.get("MessageSid") });
    return new Response("<Response/>", { headers: { "Content-Type": "text/xml" } });
  }
  const channels = [env("TWILIO_ACCOUNT_SID") && env("TWILIO_AUTH_TOKEN") && "sms", env("RESEND_API_KEY") && env("EMAIL_FROM") && "email"].filter(Boolean);
  let sent = 0;
  if (channels.length) for (const m of (await db("claim_outbox", { p_channels: channels })) ?? []) {
    try { const id = await sendOne(m); await mark(m.id, { status: "sent", external_id: id }); sent++; }
    catch (e) { await mark(m.id, { status: "failed", note: String((e as Error).message).slice(0, 300) }); }
  }
  return new Response(JSON.stringify({ sent }), { headers: { ...CORS, "Content-Type": "application/json" } });
}
if (import.meta.main) Deno.serve(handler);
