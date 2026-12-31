import { createClient, type SupabaseClient } from "@supabase/supabase-js";
export type Row = Record<string, any>;
export const TABLES = ["contacts", "tasks", "budget_lines", "bids", "commitments", "change_orders", "costs", "invoices", "daily_logs", "items", "files", "messages", "updates", "approvals", "automations", "agent_log", "line_financials", "job_financials"] as const;
export type Data = { org: Row; role: string; jobs: Row[]; members: Row[]; invites: Row[]; agent_keys: Row[] } & Record<(typeof TABLES)[number], Row[]>;

const url = import.meta.env.VITE_SUPABASE_URL, key = import.meta.env.VITE_SUPABASE_KEY;
export const DEMO = import.meta.env.MODE === "demo" || !url;
export const sb = (DEMO ? null : createClient(url, key)) as SupabaseClient;
let demo: any;
export const today = () => { const d = DEMO && demo ? new Date(demo.asOf + "T12:00") : new Date(); return new Date(d.getTime() - d.getTimezoneOffset() * 60000).toISOString().slice(0, 10); };
const must = (r: { data: any; error: any }) => { if (r.error) throw new Error(r.error.message); return r.data; };
const getDemo = async () => (demo ??= structuredClone((await import("./demo.json")).default));

export async function load(): Promise<Data | null> {
  if (DEMO) { const d = await getDemo(); recalc(d); return { ...d }; }
  let orgs = must(await sb.from("orgs").select("*").order("created_at"));
  if (!orgs.length && must(await sb.rpc("accept_invites")) > 0) orgs = must(await sb.from("orgs").select("*"));
  if (!orgs.length) return null;
  const org = orgs.find((o: Row) => o.id === localStorage.getItem("org")) ?? orgs[0];
  const { data: { user } } = await sb.auth.getUser();
  const members = must(await sb.from("members").select("*").eq("org_id", org.id));
  const role = members.find((m: Row) => m.user_id === user?.id)?.role ?? "field";
  const mgr = role !== "field";
  const get = async (t: string, cols = "*") => {
    let q = sb.from(t).select(cols).eq("org_id", org.id);
    if (!t.endsWith("financials") && t !== "automations") q = q.order(t === "agent_log" ? "id" : "created_at", { ascending: false });
    return must(await q.limit(1000)) as Row[];
  };
  const [jobs, invites, agent_keys, ...rest] = await Promise.all([
    mgr ? get("jobs") : sb.rpc("crew_jobs").then(must).then((r: Row[]) => r.filter((j) => j.org_id === org.id)),
    role === "owner" ? sb.from("invites").select("*").eq("org_id", org.id).then(must) : [],
    role === "owner" ? get("agent_keys", "id,name,hint,last_used,created_at") : [],
    ...TABLES.map((t) => get(t)),
  ]);
  return { org, role, members, jobs, invites, agent_keys, ...Object.fromEntries(TABLES.map((t, i) => [t, rest[i]])) } as Data;
}
export async function insert(t: string, row: Row) {
  if (DEMO) { const l = demo[t]; const same = l.filter((x: Row) => x.job_id === row.job_id); l.unshift({ id: crypto.randomUUID(), created_at: new Date().toISOString(), status: { bids: "requested", costs: "pending", invoices: "draft", change_orders: "draft", tasks: "todo", jobs: "estimating" }[t], number: same.length + 1, retainage: 0, paid: 0, qty: 1, markup_pct: 20, depends_on: [], pct: 0, done: false, sort: 999, ...row }); return l[0]; }
  return must(await sb.from(t).insert(row).select().single());
}
export async function update(t: string, id: string, patch: Row) {
  if (DEMO) { Object.assign(demo[t].find((x: Row) => x.id === id), patch); return; }
  if (!must(await sb.from(t).update(patch).eq("id", id).select("id")).length) throw new Error("You don't have permission to change this.");
}
export async function remove(t: string, id: string) {
  if (DEMO) { demo[t] = demo[t].filter((x: Row) => x.id !== id); return; }
  must(await sb.from(t).delete().eq("id", id));
}
export async function rpc(fn: string, args: Row): Promise<any> {
  if (DEMO) return demoRpc(fn, args);
  return must(await sb.rpc(fn, args));
}
export const flush = () => { if (!DEMO) sb.functions.invoke("messaging/send", { method: "POST" }).catch(() => {}); };
export async function upload(job: Row, f: File) {
  if (DEMO) { await insert("files", { job_id: job.id, name: f.name, mime: f.type, path: URL.createObjectURL(f) }); return; }
  const path = `${job.org_id}/${job.id}/${crypto.randomUUID()}-${f.name.replace(/[^\w.-]+/g, "_").slice(-80)}`;
  must(await sb.storage.from("job-files").upload(path, f, { contentType: f.type }));
  await insert("files", { org_id: job.org_id, job_id: job.id, path, name: f.name, mime: f.type });
}
export const fileUrl = async (f: Row) => DEMO ? f.path : must(await sb.storage.from("job-files").createSignedUrl(f.path, 3600)).signedUrl;

/* ---- sample-data mode only: enough of the server's behaviour to click through ---- */
const sum = (a: Row[], k: string) => a.reduce((n, x) => n + Number(x[k] ?? 0), 0);
function recalc(d: any) {
  for (const l of d.budget_lines) { l.cost = +(l.qty * l.unit_cost).toFixed(2); l.price = +(l.cost * (1 + l.markup_pct / 100)).toFixed(2); }
  for (const t of d.tasks) if (!t.end_date || t._moved) { t.end_date = addDays(t.start_date, t.days - 1); delete t._moved; }
  const live = (c: Row) => ["approved", "paid"].includes(c.status);
  d.line_financials = d.budget_lines.map((l: Row) => { const committed = sum(d.commitments.filter((c: Row) => c.line_id === l.id), "amount"), actual = sum(d.costs.filter((c: Row) => c.line_id === l.id && live(c)), "amount"); return { id: l.id, job_id: l.job_id, budget: l.cost, committed, actual, projected: Math.max(l.cost, committed, actual) }; });
  d.job_financials = d.jobs.map((j: Row) => { const of = (t: string) => d[t].filter((x: Row) => x.job_id === j.id), inv = of("invoices").filter((i: Row) => ["sent", "paid"].includes(i.status)), c = of("costs");
    return { job_id: j.id, budget: sum(of("budget_lines"), "cost"), contract: Number(j.contract_amount ?? sum(of("budget_lines").filter((l: Row) => !l.change_order_id), "price")) + sum(of("change_orders").filter((x: Row) => x.status === "approved"), "price"), committed: sum(of("commitments"), "amount"), actual: sum(c.filter(live), "amount"), pending_bills: sum(c.filter((x: Row) => x.status === "pending"), "amount"), projected_cost: sum(of("line_financials"), "projected") + sum(c.filter((x: Row) => !x.line_id && live(x)), "amount"), invoiced: sum(inv, "amount"), received: sum(inv, "paid"), retainage: sum(inv, "retainage") }; });
}
export function addDays(s: string, n: number) { const d = new Date(s + "T12:00Z"); const wk = () => [0, 6].includes(d.getUTCDay()); while (wk()) d.setUTCDate(d.getUTCDate() + 1); while (n > 0) { d.setUTCDate(d.getUTCDate() + 1); if (!wk()) n--; } return d.toISOString().slice(0, 10); }
function demoCascade(job: string) {
  const ts = demo.tasks.filter((t: Row) => t.job_id === job);
  for (let i = 0, ch = true; ch && i < 100; i++) { ch = false; for (const t of ts) if (t.status === "todo") for (const id of t.depends_on) { const d = ts.find((x: Row) => x.id === id); if (d && d.status !== "done") { const e = addDays(d.end_date, 1); if (e > t.start_date) { t.start_date = e; t.end_date = addDays(e, t.days - 1); ch = true; } } } }
}
async function demoRpc(fn: string, a: Row): Promise<any> {
  const d = await getDemo(), at = new Date().toISOString();
  const by = (t: string, id: string) => d[t].find((x: Row) => x.id === id);
  const queue = (job_id: any, contact_id: string, channel: string, subject: any, body: string) => { const c = by("contacts", contact_id); d.messages.unshift({ id: crypto.randomUUID(), job_id, contact_id, direction: "out", channel, subject, body, address: channel === "sms" ? c.phone : c.email, status: "queued", created_at: at }); };
  if (fn === "decide") {
    const x = by("approvals", a.p_id), p = x.payload; x.status = a.p_approve ? "approved" : "rejected"; x.decided_at = at;
    if (!a.p_approve) return;
    if (x.kind === "send_message") queue(x.job_id, p.contact_id, p.channel, p.subject, a.p_body ?? p.body);
    if (x.kind === "client_update") d.updates.unshift({ id: crypto.randomUUID(), job_id: x.job_id, title: p.title, body: a.p_body ?? p.body, created_at: at });
    if (x.kind === "change_order") by("change_orders", p.change_order_id).status = "sent";
    if (x.kind === "bill") by("costs", p.cost_id).status = "approved";
    if (x.kind === "invoice") by("invoices", p.invoice_id).status = "sent";
    if (x.kind === "award_bid") { const b = by("bids", p.bid_id); d.bids.filter((o: Row) => o.line_id === b.line_id).forEach((o: Row) => (o.status = "declined")); b.status = "awarded"; d.commitments.push({ id: crypto.randomUUID(), job_id: b.job_id, contact_id: b.contact_id, line_id: b.line_id, title: b.scope, amount: b.amount }); }
    if (x.kind === "schedule_shift") { const t = by("tasks", p.task_id), was = new Map(d.tasks.map((o: Row) => [o.id, o.start_date])); t.days += p.days; t.end_date = addDays(t.start_date, t.days - 1); demoCascade(t.job_id);
      for (const o of d.tasks) if (o.contact_id && was.get(o.id) !== o.start_date) queue(o.job_id, o.contact_id, "sms", null, `${by("jobs", o.job_id).name}: ${o.name} moved from ${short(was.get(o.id) as string)} to ${short(o.start_date)}. Reply OK to confirm or tell us if that is a problem.`); }
    return;
  }
  if (fn === "request") { const p = a.p_payload, rec = by("bids", p.bid_id) ?? by("change_orders", p.change_order_id) ?? by("costs", p.cost_id) ?? by("invoices", p.invoice_id); const id = crypto.randomUUID(); d.approvals.unshift({ id, job_id: a.p_job, kind: a.p_kind, title: a.p_title, payload: p, facts: rec ? `${rec.title ?? rec.scope} · $${Number(rec.price ?? rec.amount).toLocaleString()}` : "", severity: "normal", source: "You", status: "pending", created_at: at }); return id; }
  if (fn === "move_task") { const t = by("tasks", a.p_task); t.start_date = addDays(a.p_start, 0); t.days = a.p_days; t.end_date = addDays(t.start_date, t.days - 1); return demoCascade(t.job_id); }
  if (fn === "portal") { const j = d.jobs.find((x: Row) => x.portal_token === a.p_token); if (!j) return null; const of = (t: string) => d[t].filter((x: Row) => x.job_id === j.id);
    return { company: d.org.name, job: j.name, address: j.address, tasks: of("tasks").map((t: Row) => ({ ...t, start: t.start_date, end: t.end_date })).sort((x: Row, y: Row) => x.start < y.start ? -1 : 1), updates: of("updates").map((u: Row) => ({ ...u, at: u.created_at })), change_orders: of("change_orders").filter((c: Row) => c.status !== "draft"), invoices: of("invoices").filter((i: Row) => i.status !== "draft"), selections: of("items").filter((i: Row) => i.kind === "selection") }; }
  if (fn === "portal_decide") { const c = by("change_orders", a.p_co); c.status = a.p_approve ? "approved" : "declined"; c.decided_by = a.p_name; if (a.p_approve) d.budget_lines.push({ id: crypto.randomUUID(), job_id: c.job_id, change_order_id: c.id, code: "CO-" + c.number, name: c.title, qty: 1, unit: "ls", unit_cost: c.cost, markup_pct: 0, sort: 9000 }); return; }
  if (fn === "portal_select") { const i = by("items", a.p_item); i.answer = a.p_answer; i.done = true; return; }
  if (fn === "site_info") { const j = d.jobs.find((x: Row) => x.site_token === a.p_token); return j && { company: d.org.name, job: j.name, address: j.address, tasks: d.tasks.filter((t: Row) => t.job_id === j.id && t.status === "doing").map((t: Row) => ({ ...t, start: t.start_date, end: t.end_date })) }; }
  if (fn === "post_note") { const j = d.jobs.find((x: Row) => [x.site_token, x.portal_token].includes(a.p_token)); d.messages.unshift({ id: crypto.randomUUID(), job_id: j.id, direction: "in", channel: j.site_token === a.p_token ? "site" : "portal", body: a.p_body, sender: a.p_name, status: "new", created_at: at }); return; }
  if (fn === "run_now") return 0;
  throw new Error("This needs the live version. You're looking at sample data.");
}
const short = (s: string) => new Date(s + "T12:00").toLocaleDateString("en-US", { month: "short", day: "numeric" });
