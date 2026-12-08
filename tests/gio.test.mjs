// LSH by batch: SAP sales report, GIO (one lorry trip), batch preview, pick/load/back, returns, aging, trips.
// Run: node gio.test.mjs
import { setup, rpc, db } from "./server.mjs";
import assert from "node:assert/strict";

let pass = 0, fail = 0;
async function t(name, f) { try { await f(); pass++; console.log("  ✓ " + name); } catch (e) { fail++; console.log("  ✗ " + name + "\n      " + (e.stack || e).toString().split("\n").slice(0, 4).join("\n      ")); } }
async function rejects(p, re) { try { await p; } catch (e) { if (re && !re.test(e.message)) throw new Error("wrong error: " + e.message); return; } throw new Error("expected an error"); }
const q = (s, p) => db.query(s, p).then((r) => r.rows);
const setToday = (d) => q(`insert into public.settings (key, value) values ('test_today', $1::jsonb) on conflict (key) do update set value = excluded.value`, [JSON.stringify(d)]);
const setNow = (ts) => q(`insert into public.settings (key, value) values ('test_now', $1::jsonb) on conflict (key) do update set value = excluded.value`, [JSON.stringify(ts)]);
const BR = "NDD Shah Alam";

await setup();
await q(`insert into private.secrets (key, value, expires_at) values ('bootstrap_code', extensions.crypt('SETUP-123', extensions.gen_salt('bf')), now() + interval '1 day')`);
const OWNER = (await rpc("owner_bootstrap", { p_code: "SETUP-123", p_password: "OwnerPass1" })).token;
await q(`insert into public.branches (name, plants, active, login_mode) values ('NDD Shah Alam', '{1503}', true, 'people'), ('NDD Melaka', '{1502}', true, 'people') on conflict (name) do update set login_mode = 'people'`);
await q(`insert into public.skus (code, descr, per, per_box) values ('A1', 'Wafer A', 200, 20), ('B2', 'Roll B', 60, 6) on conflict (code) do update set per = excluded.per, per_box = excluded.per_box`);
async function person(name, roles, pin) {
  const s = await rpc("wh_person_save", { p_token: OWNER, p_branch: BR, p_id: null, p_name: name, p_username: "", p_roles: roles });
  const tok = (await rpc("user_login", { p_user: s.username, p_pin: s.tempPin })).token;
  await rpc("person_set_pin", { p_token: tok, p_pin: pin });
  return tok;
}
const LO = await person("Ravi", ["lo"], "482061");
const OM = await person("Aisyah", ["om", "admin"], "739214");
const bal = async () => {
  const r = await q(`select code, batch, area, qty::float8 q from private.lsh_bal_b($1, now() + interval '1 day') order by 1, 2, 3`, [BR]);
  const o = {}; r.forEach((x) => { o[`${x.code}|${x.batch}|${x.area}`] = x.q; }); return o;
};

let G1, G2;
console.log("opening per batch");
await t("opening from MB52 keeps the batches (expiry months)", async () => {
  await rpc("admin_lsh_branch", { p_token: OWNER, p_branch: BR, p_login_mode: "people", p_lsh: true, p_cutoff: "16:00" });
  await setToday("2026-12-02"); await setNow("2026-12-02T17:00:00+08:00");
  await rpc("admin_load_daily", { p_token: OWNER, p_date: "2026-12-02", p_payload: { meta: {}, byBr: { [BR]: [
    ["A1", "2027-03-31", 400, "1.5", "MW00"], ["A1", "2027-06", 1000, "1.5", "MW00"], ["B2", "2027-01", 120, "2", "MW00"], ["B2", "2027-05", 120, "2", "MW00"]] },
    byBrBad: { [BR]: [["B2", "2026-11", 12, "2", "BS00"]] } } });
  const [s] = await q(`select id from public.snapshots where snap_date = '2026-12-02'`);
  await setToday("2026-12-03"); await setNow("2026-12-03T00:00:00+08:00");
  const r = await rpc("admin_lsh_reset", { p_token: OWNER, p_branch: BR, p_source: "snapshot", p_ref: s.id, p_at: "2026-12-03T00:00:00+08:00" });
  assert.equal(r.lines, 5);
  const b = await bal(); assert.equal(b["A1|2027-03|gs"], 400); assert.equal(b["A1|2027-06|gs"], 1000); assert.equal(b["B2|2026-11|bs"], 12);
  const ag = await rpc("lsh_aging", { p_token: LO });
  const a = ag.rows.find((x) => x.code === "A1" && x.batch === "2027-03"); assert.equal(a.monthsLeft, 3); assert.equal(Number(a.value), 600);
  assert.equal(ag.rows.find((x) => x.code === "B2" && x.area === "bs").monthsLeft, -1, "expired last month");
});

console.log("sales report");
const row = (doc, lines, x = {}) => ({ doc, billType: "ZBE1", branch: BR, custCode: "C" + doc, custName: "Store " + doc, channel: "MT", date: "2026-12-03", lines, ...x });
await t("upload: invoices wait for routing, credit notes wait to be received; other NDDs skipped; again = no doubles", async () => {
  await setNow("2026-12-03T08:00:00+08:00");
  const rows = [
    row("INV1", [{ code: "A1", qty: 2, uom: "KAR" }, { code: "B2", qty: 1, uom: "KAR" }]),
    row("INV2", [{ code: "A1", qty: 5, uom: "BOX" }, { code: "Z9", desc: "New SKU", qty: 10, uom: "PC" }]),
    row("INV3", [{ code: "A1", qty: 1, uom: "KAR" }], { branch: "NDD Melaka" }),
    row("CN1", [{ code: "B2", qty: -6, uom: "PC", sloc: "BS00" }], { billType: "ZBE4", reason: "KDRTBS : EXPIRED DARI OUTLET" }),
    row("INV9", [{ code: "A1", qty: 1, uom: "KAR" }], { cancel: "9000001" }),
  ];
  const r = await rpc("lsh_upload_sales", { p_token: LO, p_rows: rows });
  assert.deepEqual(r[BR], { new: 2, old: 0, returns: 1, cancelled: 1 }); assert.equal(r.skipped, 1);
  const r2 = await rpc("lsh_upload_sales", { p_token: LO, p_rows: rows }); assert.equal(r2[BR].old, 3);
  const s = await rpc("lsh_sales", { p_token: LO });
  assert.deepEqual(s.waiting.map((x) => x.doc), ["INV1", "INV2"]); assert.deepEqual(s.returns.map((x) => x.doc), ["CN1"]);
  const inv1 = s.waiting[0]; assert.deepEqual(inv1.lines, [{ code: "A1", qty: 400 }, { code: "B2", qty: 60 }]); assert.equal(Number(inv1.ctn), 3);
  assert.equal(s.waiting[1].lines.find((l) => l.code === "A1").qty, 100, "5 boxes x 20");
  assert.equal(s.returns[0].lines[0].qty, 6);
  assert.equal((await q(`select count(*)::int n from public.skus where code = 'Z9'`))[0].n, 1, "unknown SKU added to the master");
  const h = await rpc("lsh_today", { p_token: LO }); assert.equal(h.sales.waiting, 2); assert.equal(h.sales.returns, 1);
});

console.log("GIO");
await t("create: lorry and driver needed; number 1503/SA/DDMMYYYY/001 (plant first); pick list FEFO; a SKU without stock is short", async () => {
  await rejects(rpc("lsh_gio_create", { p_token: LO, p: { docs: ["INV1"], driver: "Ali" } }), /lorry number/);
  await rejects(rpc("lsh_gio_create", { p_token: LO, p: { docs: ["INV3"], vehicle: "W1", driver: "Ali" } }), /no longer waiting/);
  const g = await rpc("lsh_gio_create", { p_token: LO, p: { docs: ["INV1", "INV2"], vehicle: "wxa 1234", lorryType: "3 ton", driver: "Ali", helper: "Abu" } });
  assert.equal(g.docNo, "1503/SA/03122026/001"); G1 = g.id;
  const d = await rpc("lsh_gio", { p_token: LO, p_gio: G1 });
  assert.equal(d.vehicle, "WXA 1234"); assert.equal(d.invoices.length, 2);
  const L = d.lines.map((l) => [l.code, l.batch, l.forDoc, l.qty, l.short]);
  assert.deepEqual(L, [["A1", "2027-03", "", 400, 0], ["A1", "2027-06", "", 100, 0], ["B2", "2027-01", "", 60, 0], ["Z9", "", "", 10, 10]]);
  assert.deepEqual(d.batches.A1.map((b) => [b.batch, b.qty]), [["2027-03", 400], ["2027-06", 1000]]);
  await rejects(rpc("lsh_gio_printed", { p_token: LO, p_gio: G1 }), /not enough stock/);
  assert.equal((await rpc("lsh_sales", { p_token: LO })).waiting.length, 0);
});
await t("stock arriving later fixes the short line on the next open", async () => {
  await rejects(rpc("lsh_add", { p_token: LO, p: { type: "receive", doc: "DO1", lines: [{ code: "Z9", qty: 10, batch: "" }] } }), /expiry month/);
  await rpc("lsh_add", { p_token: LO, p: { type: "receive", doc: "DO1", lines: [{ code: "Z9", qty: 24, batch: "2027-09" }] } });
  const d = await rpc("lsh_gio", { p_token: LO, p_gio: G1 });
  assert.deepEqual(d.lines.filter((l) => l.code === "Z9").map((l) => [l.batch, l.qty, l.short]), [["2027-09", 10, 0]]);
});
await t("change batch: one invoice (store asks newer) or the whole line; reason needed; back to FEFO", async () => {
  await rejects(rpc("lsh_gio_batch", { p_token: LO, p_gio: G1, p_code: "A1", p_doc: "INV2", p_batch: "2027-06", p_reason: "" }), /why the batch/);
  await rejects(rpc("lsh_gio_batch", { p_token: LO, p_gio: G1, p_code: "B2", p_doc: "INV2", p_batch: "2027-05", p_reason: "store" }), /no B2/);
  await rpc("lsh_gio_batch", { p_token: LO, p_gio: G1, p_code: "A1", p_doc: "INV2", p_batch: "2027-06", p_reason: "store" });
  await rpc("lsh_gio_batch", { p_token: LO, p_gio: G1, p_code: "B2", p_doc: "", p_batch: "2027-05", p_reason: "reach" });
  let d = await rpc("lsh_gio", { p_token: LO, p_gio: G1 });
  assert.deepEqual(d.lines.filter((l) => l.code !== "Z9").map((l) => [l.code, l.batch, l.forDoc, l.qty, l.reason]),
    [["A1", "2027-03", "", 400, ""], ["A1", "2027-06", "INV2", 100, "store"], ["B2", "2027-05", "", 60, "reach"]]);
  await rpc("lsh_gio_batch", { p_token: LO, p_gio: G1, p_code: "B2", p_doc: "", p_batch: null, p_reason: null });
  d = await rpc("lsh_gio", { p_token: LO, p_gio: G1 }); assert.equal(d.lines.find((l) => l.code === "B2").batch, "2027-01");
  await rpc("lsh_gio_batch", { p_token: LO, p_gio: G1, p_code: "B2", p_doc: "", p_batch: "2027-05", p_reason: "reach" });
  await rpc("lsh_gio_batch", { p_token: LO, p_gio: G1, p_code: "A1", p_doc: "INV1", p_batch: "2027-06", p_reason: "store" });
  d = await rpc("lsh_gio", { p_token: LO, p_gio: G1 });
  assert.deepEqual(d.lines.filter((l) => l.code === "A1").map((l) => [l.batch, l.forDoc, l.qty]), [["2027-06", "INV1", 400], ["2027-06", "INV2", 100]]);
  await rpc("lsh_gio_batch", { p_token: LO, p_gio: G1, p_code: "A1", p_doc: "INV1", p_batch: null, p_reason: null });
});
await t("a second GIO plans around what the first one holds; cancel puts its invoices back", async () => {
  await rpc("lsh_upload_sales", { p_token: LO, p_rows: [row("INV5", [{ code: "A1", qty: 2, uom: "KAR" }])] });
  const g = await rpc("lsh_gio_create", { p_token: LO, p: { docs: ["INV5"], vehicle: "W2", driver: "Mat" } });
  assert.equal(g.docNo, "1503/SA/03122026/002"); G2 = g.id;
  const d = await rpc("lsh_gio", { p_token: LO, p_gio: G2 });
  assert.deepEqual(d.lines.map((l) => [l.batch, l.qty]), [["2027-06", 400]], "2027-03 is all on GIO 1");
  assert.equal(d.batches.A1.find((b) => b.batch === "2027-03"), undefined);
  await rpc("lsh_gio_cancel", { p_token: LO, p_gio: G2 });
  assert.deepEqual((await rpc("lsh_sales", { p_token: LO })).waiting.map((x) => x.doc), ["INV5"]);
});
await t("pick needs the print; moves the printed batches to staging per invoice; then no more changes", async () => {
  await rejects(rpc("lsh_gio_pick", { p_token: LO, p_gio: G1 }), /Print the GIO first/);
  await rpc("lsh_gio_printed", { p_token: LO, p_gio: G1 });
  await rpc("lsh_gio_pick", { p_token: LO, p_gio: G1 });
  const b = await bal();
  assert.equal(b["A1|2027-03|gs"], undefined); assert.equal(b["A1|2027-06|gs"], 900); assert.equal(b["A1|2027-03|stg"], 400); assert.equal(b["A1|2027-06|stg"], 100);
  assert.equal(b["B2|2027-05|gs"], 60); assert.equal(b["Z9|2027-09|gs"], 14);
  const st = await q(`select doc_no, code, batch, waiting::float8 w from private.lsh_stg_b($1) where waiting > 0 order by 1, 2, 3`, [BR]);
  assert.deepEqual(st.map((x) => [x.doc_no, x.code, x.batch, x.w]), [["INV1", "A1", "2027-03", 400], ["INV1", "B2", "2027-05", 60], ["INV2", "A1", "2027-06", 100], ["INV2", "Z9", "2027-09", 10]]);
  await rejects(rpc("lsh_gio_pick", { p_token: LO, p_gio: G1 }), /already picked/);
  await rejects(rpc("lsh_gio_batch", { p_token: LO, p_gio: G1, p_code: "A1", p_doc: "", p_batch: "2027-06", p_reason: "store" }), /already picked/);
  await rejects(rpc("lsh_gio_cancel", { p_token: LO, p_gio: G1 }), /already picked/);
  const e = await q(`select distinct entry_id from public.lsh_moves where gio_id = $1`, [G1]);
  await rejects(rpc("lsh_undo", { p_token: LO, p_entry: e[0].entry_id }), /from a GIO/);
});
await t("load takes the whole trip out; the result brings failed and part returns back to staging with their batch", async () => {
  await rejects(rpc("lsh_gio_back", { p_token: LO, p_gio: G1, p: { results: [] } }), /not left yet/);
  await rpc("lsh_gio_load", { p_token: LO, p_gio: G1 });
  assert.equal((await rpc("lsh_today", { p_token: LO })).byCode.A1.stg || 0, 0);
  await rejects(rpc("lsh_gio_back", { p_token: LO, p_gio: G1, p: { kmStart: 100, kmEnd: 90, results: [] } }), /KM end/);
  await rejects(rpc("lsh_gio_back", { p_token: LO, p_gio: G1, p: { kmStart: 100, kmEnd: 160, results: [{ doc: "INV1", status: "delivered" }] } }), /every invoice/);
  await rejects(rpc("lsh_gio_back", { p_token: LO, p_gio: G1, p: { results: [{ doc: "INV1", status: "failed" }] } }), /why invoice INV1/);
  await rejects(rpc("lsh_gio_back", { p_token: LO, p_gio: G1, p: { results: [{ doc: "INV1", status: "partial", reason: "refused", lines: [{ code: "A1", qty: 500 }] }, { doc: "INV2", status: "delivered" }] } }), /More of A1/);
  const r = await rpc("lsh_gio_back", { p_token: LO, p_gio: G1, p: { kmStart: 100, kmEnd: 160, results: [
    { doc: "INV1", status: "partial", reason: "refused", lines: [{ code: "A1", qty: 50 }] }, { doc: "INV2", status: "failed", reason: "outlet_closed" }] } });
  assert.equal(r.failed, 1);
  const st = await q(`select doc_no, code, batch, failed::float8 f from private.lsh_stg_b($1) where failed > 0 order by 1, 2`, [BR]);
  assert.deepEqual(st.map((x) => [x.doc_no, x.code, x.batch, x.f]), [["INV1", "A1", "2027-03", 50], ["INV2", "A1", "2027-06", 100], ["INV2", "Z9", "2027-09", 10]]);
  const [g] = await q(`select status, km_end::float8 k from public.lsh_gios where id = $1`, [G1]); assert.equal(g.status, "back"); assert.equal(g.k, 160);
});
await t("failed goods: reversal back to good stock and redelivery keep their batch", async () => {
  await rpc("lsh_add", { p_token: LO, p: { type: "reversal", doc: "INV1", ref: "REV1", lines: [{ code: "A1", qty: 50 }] } });
  await rpc("lsh_add", { p_token: LO, p: { type: "redeliver", doc: "INV2", lines: [{ code: "A1", qty: 100 }, { code: "Z9", qty: 10 }] } });
  const b = await bal(); assert.equal(b["A1|2027-03|gs"], 50); assert.equal(b["A1|2027-06|stg"], undefined);
});
await t("a manual invoice without a batch is taken FEFO", async () => {
  await rpc("lsh_add", { p_token: LO, p: { type: "invoice", doc: "INV8", lines: [{ code: "A1", qty: 80 }] } });
  const m = await q(`select batch, qty::float8 q from public.lsh_moves where doc_no = 'INV8' order by batch`);
  assert.deepEqual(m.map((x) => [x.batch, x.q]), [["2027-03", 50], ["2027-06", 30]]);
});
await t("credit note: received with its batch into bad stock; the list empties", async () => {
  await rejects(rpc("lsh_add", { p_token: LO, p: { type: "return", doc: "CN1", lines: [{ code: "B2", qty: 6 }] } }), /expiry month/);
  await rpc("lsh_add", { p_token: LO, p: { type: "return", doc: "CN1", lines: [{ code: "B2", qty: 6, batch: "2026-12" }] } });
  assert.equal((await rpc("lsh_sales", { p_token: LO })).returns.length, 0);
  assert.equal((await bal())["B2|2026-12|bs"], 6);
});
await t("SAP cancels an invoice that is on a GIO not picked yet → off the GIO (GIO cancelled when empty)", async () => {
  await rpc("lsh_upload_sales", { p_token: LO, p_rows: [row("INV20", [{ code: "A1", qty: 1, uom: "KAR" }])] });
  const g = await rpc("lsh_gio_create", { p_token: LO, p: { docs: ["INV20"], vehicle: "W3", driver: "Ali" } });
  const r = await rpc("lsh_upload_sales", { p_token: LO, p_rows: [row("INV20", [{ code: "A1", qty: 1, uom: "KAR" }], { cancel: "9000020" })] });
  assert.deepEqual(r[BR].offGio, ["INV20"]);
  const [x] = await q(`select (select status from public.lsh_invoices where doc_no = 'INV20') i, (select status from public.lsh_gios where id = $1) g`, [g.id]);
  assert.equal(x.i, "cancelled"); assert.equal(x.g, "cancelled");
});
await t("a carton line of a SKU without pack size: invoice left out and named; a PC line teaches the pack size", async () => {
  const r = await rpc("lsh_upload_sales", { p_token: LO, p_rows: [row("INV21", [{ code: "N1", desc: "New", qty: 2, uom: "KAR", ctnQty: 2 }]), row("INV22", [{ code: "N2", desc: "New 2", qty: 120, uom: "PC", ctnQty: 2 }]),
    row("INV23", [{ code: "N2", qty: 3, uom: "KAR", ctnQty: 3 }])] });
  assert.deepEqual(r[BR].noPack, ["INV21: N1"]); assert.equal(r[BR].new, 2);
  assert.equal((await q(`select per::int p from public.skus where code = 'N2'`))[0].p, 60);
  assert.equal((await q(`select qty::int q from public.lsh_invoice_lines where doc_no = 'INV23'`))[0].q, 180);
  assert.equal((await rpc("lsh_sales", { p_token: LO })).waiting.some((x) => x.doc === "INV21"), false);
});
await t("monthly trips: outlets, failed and part deliveries, KM", async () => {
  await rejects(rpc("admin_lsh_trips", { p_token: "nope", p_branch: BR, p_month: "2026-12-01" }), /./);
  const r = await rpc("admin_lsh_trips", { p_token: OWNER, p_branch: BR, p_month: "2026-12-15" });
  assert.equal(r.trips.length, 1); const x = r.trips[0];
  assert.equal(x.outlets, 2); assert.equal(x.invoices, 2); assert.equal(x.undelivered, 1); assert.equal(x.partial, 1); assert.equal(x.kmEnd - x.kmStart, 60);
});

console.log("daily count keeps batches honest");
await t("a daily count that finds a different split moves stock between batches, total untouched", async () => {
  await setNow("2026-12-03T10:00:00+08:00");
  // LSH now: A1 2027-03 0, 2027-06 870. The shelf shows 300 of 2027-03 and 570 of 2027-06.
  const [tk] = await q(`insert into public.stock_takes (name, kind, branch, count_date, status, mode, scope, skus, stock_type) values ('Daily', 'daily', $1, '2026-12-03', 'open', 'single', 'partial', '{A1}', 'good') returning id`, [BR]);
  await q(`insert into public.sys_stock (take_id, branch, code, batch, qty) values ($1, $2, 'A1', '2027-06', 870)`, [tk.id, BR]);
  const lines = { "A1|2027-03": { code: "A1", batch: "2027-03", pcs: 300 }, "A1|2027-06": { code: "A1", batch: "2027-06", pcs: 570 } };
  await q(`insert into public.count_sessions (take_id, device_id, branch, role, data, status, submitted_at) values ($1, 'd', $2, 'ops', $3, 'submitted', '2026-12-03T10:00:00+08:00')`, [tk.id, BR, JSON.stringify({ lines })]);
  await q(`select private.log_take($1)`, [tk.id]);
  const b = await bal(); assert.equal(b["A1|2027-03|gs"], 300); assert.equal(b["A1|2027-06|gs"], 570);
  const m = await q(`select count(*)::int n from public.lsh_moves where type = 'batch_fix'`); assert.equal(m[0].n, 2);
});

console.log("comparison with SAP");
await t("an invoice in SAP not picked at close explains the difference (reason invoiced)", async () => {
  await setNow("2026-12-03T15:30:00+08:00");
  await rpc("lsh_close_day", { p_token: OM, p_pin: "739214" });
  // SAP took INV5 (400 A1) out when it was billed; LSH still has it on the shelf
  const [s] = await q(`select (select coalesce(sum(qty), 0) from private.lsh_bal($1, now() + interval '1 day') where code = 'A1' and area = 'gs')::float8 a`, [BR]);
  await setNow("2026-12-03T17:00:00+08:00");
  await rpc("admin_load_daily", { p_token: OWNER, p_date: "2026-12-03", p_payload: { meta: {}, byBr: { [BR]: [["A1", "2027-06", s.a - 400, "1.5", "MW00"]] } } });
  const r = await rpc("admin_lsh_recon", { p_token: OWNER, p_branch: BR, p_day: "2026-12-03" });
  const a1 = r.rows.find((x) => x.code === "A1" && x.area === "gs");
  assert.equal(a1.diff, 400); assert.equal(a1.expected, 400); assert.equal(a1.status, "explained"); assert.equal(a1.reason, "invoiced");
});

await q(`delete from public.settings where key in ('test_today', 'test_now')`);
console.log(`\n${pass} passed, ${fail} failed`); process.exit(fail ? 1 : 0);
