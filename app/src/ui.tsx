import { createContext, useContext, useEffect, useRef, useState, type ReactNode } from "react";
import type { Data, Row } from "./api";
export const usd = (n: any, cents = false) => (Number(n) < 0 ? "-" : "") + "$" + Math.abs(Number(n ?? 0)).toLocaleString("en-US", { minimumFractionDigits: cents ? 2 : 0, maximumFractionDigits: cents ? 2 : 0 });
export const day = (s?: string | null, o: Intl.DateTimeFormatOptions = { month: "short", day: "numeric" }) => s ? new Date(s.length === 10 ? s + "T12:00" : s).toLocaleDateString("en-US", o) : "";
export const Ctx = createContext<{ d: Data; act: (f: () => Promise<any>, ok?: string) => Promise<boolean>; open: (f: FormSpec | null) => void }>(null as any);
export const useApp = () => useContext(Ctx);
export type Field = { k: string; label: string; type?: "text" | "area" | "number" | "date" | "tel" | "email" | "select" | "multi" | "check"; opts?: [string, string][]; req?: boolean; hint?: string };
export type FormSpec = { title: string; fields: Field[]; init?: Row; save: (v: Row) => Promise<any>; saveLabel?: string; ok?: string; del?: () => Promise<any>; note?: ReactNode };

export function FormSheet({ spec, close }: { spec: FormSpec; close: () => void }) {
  const { act } = useApp(), [v, set] = useState<Row>(spec.init ?? {}), [busy, setBusy] = useState(false), [sure, setSure] = useState(false), ref = useRef<HTMLDialogElement>(null);
  useEffect(() => { ref.current?.showModal(); }, []);
  const run = async (f: () => Promise<any>, ok?: string) => { setBusy(true); if (await act(f, ok)) close(); else setBusy(false); };
  const submit = () => { const out: Row = {}; for (const f of spec.fields) { const x = v[f.k]; out[f.k] = f.type === "multi" ? x ?? [] : f.type === "check" ? !!x : x === "" || x === undefined ? null : f.type === "number" ? Number(x) : x; } run(() => spec.save(out), spec.ok ?? "Saved"); };
  return <dialog ref={ref} className="sheet" onClose={close} onClick={(e) => e.target === ref.current && close()}>
    <form onSubmit={(e) => { e.preventDefault(); submit(); }}>
      <h2>{spec.title}</h2>{spec.note && <p className="dim">{spec.note}</p>}
      {spec.fields.map((f) => { const p = { id: "f-" + f.k, required: f.req, value: v[f.k] ?? "", onChange: (e: any) => set({ ...v, [f.k]: e.target.value }) };
        if (f.type === "check") return <label key={f.k} className="check"><input type="checkbox" checked={!!v[f.k]} onChange={(e) => set({ ...v, [f.k]: e.target.checked })} />{f.label}</label>;
        return <div key={f.k} className="field"><label htmlFor={p.id}>{f.label}</label>
          {f.type === "area" ? <textarea rows={4} {...p} /> : f.type === "select" ? <select {...p}>{!f.req && <option value="">None</option>}{f.opts!.map(([a, b]) => <option key={a} value={a}>{b}</option>)}</select>
            : f.type === "multi" ? <div className="multi">{f.opts!.map(([a, b]) => { const on = (v[f.k] ?? []).includes(a); return <label key={a} className="check"><input type="checkbox" checked={on} onChange={() => set({ ...v, [f.k]: on ? v[f.k].filter((x: string) => x !== a) : [...(v[f.k] ?? []), a] })} />{b}</label>; })}</div>
            : <input type={f.type ?? "text"} step={f.type === "number" ? "any" : undefined} inputMode={f.type === "number" ? "decimal" : undefined} {...p} />}
          {f.hint && <small className="dim">{f.hint}</small>}</div>; })}
      <div className="row end">{spec.del && <button type="button" className="btn quiet bad" disabled={busy} style={{ marginRight: "auto" }} onClick={() => sure ? run(spec.del!, "Deleted") : setSure(true)}>{sure ? "Tap again to delete" : "Delete"}</button>}
        <button type="button" className="btn quiet" onClick={close}>Cancel</button><button className="btn main" disabled={busy}>{spec.saveLabel ?? "Save"}</button></div>
    </form></dialog>;
}
export const Tag = ({ s, tone }: { s: string; tone?: string }) => <span className={"tag " + (tone ?? ({ approved: "good", paid: "good", awarded: "good", done: "good", sent: "info", doing: "info", active: "info", received: "info", pending: "warn", blocked: "bad", failed: "bad", rejected: "off", declined: "off" } as Row)[s] ?? "")}>{s.replace("_", " ")}</span>;
export const Empty = ({ children }: { children: ReactNode }) => <p className="empty">{children}</p>;
export const Head = ({ t, children }: { t: string; children?: ReactNode }) => <div className="head"><h2>{t}</h2>{children}</div>;
export const Line = ({ a, b, r, sub, onClick }: { a: ReactNode; b?: ReactNode; r?: ReactNode; sub?: ReactNode; onClick?: () => void }) => { const C: any = onClick ? "button" : "div"; return <C className="line" onClick={onClick}><span className="grow"><b>{a}</b>{b && <span className="dim">{b}</span>}</span>{(r || sub) && <span className="right"><span>{r}</span>{sub && <span className="dim">{sub}</span>}</span>}</C>; };
