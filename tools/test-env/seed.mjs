// Builds dummy data for the TEST environment by running the real app functions in PGlite
// (the same SQL as live), day by day from 2 Nov to this morning, then writes it as SQL for
// the test schema. Run from tests/:  node ../tools/test-env/seed.mjs  → ../tools/test-env/seed.sql
// Dummy only: made-up names, stock and counts. Product master is copied from live when loading.
// Logins come from the environment, never from this file:
//   TEST_PIN=<6 digits> TEST_HQPW=<password> TEST_OWNERPW=<password> SEED_TODAY=2026-12-07 node ../tools/test-env/seed.mjs
// skus_master.json (code, pcs/carton, pcs/box from the live product master) is read locally; costs and quantities are
// made up here. seed.sql (data), practice_sales.json (a practice sales report) stay local (.gitignore).
// After loading seed.sql, the data is also saved in schema test_seed so "Reset test data" can bring it back (reset.sql).
import { setup, rpc, db } from "../../tests/server.mjs";
import fs from "node:fs";

const OUT = new URL("./seed.sql", import.meta.url), XLSX_JSON = new URL("./mb52_today.json", import.meta.url);
const TODAY = process.env.SEED_TODAY || "2026-12-01";
const PIN = process.env.TEST_PIN, HQPW = process.env.TEST_HQPW, OWNERPW = process.env.TEST_OWNERPW;
if (!/^\d{6}$/.test(PIN || "") || !HQPW || !OWNERPW) { console.error("Set TEST_PIN (6 digits), TEST_HQPW and TEST_OWNERPW"); process.exit(1); }
let seed = 20261201; const rnd = () => { seed = (seed * 1664525 + 1013904223) % 4294967296; return seed / 4294967296; };
const pick = (a) => a[Math.floor(rnd() * a.length)];
const q = (s, p) => db.query(s, p).then((r) => r.rows);
const setToday = (d) => q(`insert into public.settings (key, value) values ('test_today', $1::jsonb) on conflict (key) do update set value = excluded.value`, [JSON.stringify(d)]);
const setNow = (d, hm) => q(`insert into public.settings (key, value) values ('test_now', $1::jsonb) on conflict (key) do update set value = excluded.value`, [JSON.stringify(`${d}T${hm}:00+08:00`)]);
const log = (...a) => console.log(...a);

// [code, per, per_box, nBranches, avgQty, cost]: pack sizes from the product master, the rest made up (no real cost)
const SKUS = JSON.parse(fs.readFileSync(new URL("./skus_master.json", import.meta.url))).map(([c, p, b], i) => {
  const r = Math.abs(Math.sin(i * 12.9898 + 4.1) * 43758.5453) % 1, r2 = Math.abs(Math.sin(i * 78.233 + 1.7) * 12345.678) % 1;
  return [c, p, b, 4 + Math.floor(r * 9), Math.round(p * (15 + r2 * 220)), +(0.15 + r * 2.4).toFixed(4)];
});
const NDD = [
  ["NDD Johor", "1501", "Southern", "NOM South"], ["NDD Melaka", "1502", "Southern", "NOM South"], ["NDD Shah Alam", "1503", "Central", "NOM Central"],
  ["NDD Semenyih", "1504", "Central", "NOM Central"], ["NDD Kelantan", "1505", "East Coast", "NOM East Coast"], ["NDD Terengganu", "1506", "East Coast", "NOM East Coast"],
  ["NDD Sabah", "1507", "Sabah", "NOM Sabah"], ["NDD Keningau", "1508", "Sabah", "NOM Sabah"], ["NDD Kuching", "1509", "Sarawak", "NOM Sarawak"],
  ["NDD Miri", "1510", "Sarawak", "NOM Sarawak"], ["NDD Penang", "1511", "Northern", "NOM North"], ["NDD Sibu", "1514", "Sarawak", "NOM Sarawak"]];
const LSH = ["NDD Shah Alam", "NDD Melaka"];
const FIRST = ["Aisyah", "Hafizah", "Kumar", "Siti", "Ravi", "Nurul", "Faizal", "Mei Ling", "Azlan", "Priya", "Zul", "Amir", "Liyana", "Hakim", "Daniel", "Farah", "Imran", "Suresh", "Wani", "Jason"];
const per = {}; SKUS.forEach((s) => per[s[0]] = { per: s[1], box: s[2], cost: s[5] });

// ---------- calendar: Mon–Sat working days from 2 Nov to today
const days = []; for (let t = Date.parse("2026-11-02T00:00:00Z"); t <= Date.parse(TODAY + "T00:00:00Z"); t += 864e5) { const d = new Date(t); if (d.getUTCDay() !== 0) days.push(d.toISOString().slice(0, 10)); }

// ---------- stock model: per NDD a set of SKUs with good-stock pcs (SAP) and bad stock
const stock = {}, bad = {};
for (const [b] of NDD) {
  stock[b] = {}; bad[b] = {};
  const n = 95 + Math.floor(rnd() * 45);
  const pool = SKUS.filter((s) => s[3] >= 4).sort(() => rnd() - 0.5).slice(0, n);
  for (const s of pool) { stock[b][s[0]] = Math.max(s[1], Math.round(s[4] * (0.4 + rnd() * 1.2) / s[1]) * s[1]); if (rnd() < 0.15) bad[b][s[0]] = s[1] * (1 + Math.floor(rnd() * 4)); }
}
function drift(b) {   // non-LSH NDDs: sales and deliveries move stock a little every day
  for (const c of Object.keys(stock[b])) { const p = per[c].per; stock[b][c] = Math.max(0, stock[b][c] + Math.round((rnd() - 0.55) * 0.08 * stock[b][c] / p) * p); }
}
function payload(over) {   // MB52 rows for admin_load_daily / admin_load_mb52: [code, batch, qty, unit cost, sloc]
  const byBr = {}, byBrBad = {}, plants = {}, descs = {};
  for (const [b, plant] of NDD) {
    plants[b] = [plant];
    const g = (over && over[b]) || stock[b];
    byBr[b] = Object.entries(g).filter(([, v]) => v > 0).flatMap(([c, v]) => {
      if (!LSH.includes(b)) return [[c, "", v, per[c].cost, "MW00"]];
      // LSH NDDs: two expiry months per SKU, an older and a newer one
      const h = [...c].reduce((a, ch) => a + ch.charCodeAt(0), 0), p = per[c].per, a = Math.round(v * 0.4 / p) * p;
      const m1 = ym(TODAY, 1 + (h % 5)), m2 = ym(TODAY, 7 + (h % 5));
      return a > 0 && a < v ? [[c, m1, a, per[c].cost, "MW00"], [c, m2, v - a, per[c].cost, "MW00"]] : [[c, m2, v, per[c].cost, "MW00"]];
    });
    byBrBad[b] = Object.entries(bad[b]).filter(([, v]) => v > 0).map(([c, v]) => [c, "", v, per[c].cost, "BS00"]);
  }
  const goodV = Object.values(byBr).flat().reduce((a, r) => a + r[2] * r[3], 0);
  return { meta: { goodV, source: "Dummy MB52 (test)" }, byBr, byBrBad, plants, descs };
}
const split = (code, v) => { const p = per[code].per; return { ctn: Math.floor(v / p), box: null, pcs: v % p || null }; };

await setup();
await q(`insert into private.secrets (key, value, expires_at) values ('bootstrap_code', extensions.crypt('SEED', extensions.gen_salt('bf')), now() + interval '1 day')`);
await setToday(days[0]); await setNow(days[0], "06:30");
const OWNER = (await rpc("owner_bootstrap", { p_code: "SEED", p_password: OWNERPW })).token;
await q(`insert into public.skus (code, descr, per, per_box) select x->>0, '', (x->>1)::numeric, (x->>2)::numeric from jsonb_array_elements($1::jsonb) x on conflict (code) do nothing`, [JSON.stringify(SKUS)]);
await rpc("admin_settings", { p_token: OWNER, p_patch: { title: "MY Warehouse", photo_min: 0, photo_max: 5, tolerance: 2, dcc_enabled: true, dcc_min_skus: 10, dcc_target: { A: 4, B: 2, C: 1 }, dcc_abc: { a: 80, b: 95 } } });

// ---------- NDDs, HQ accounts, people
await rpc("admin_add_branches", { p_token: OWNER, p_branches: NDD.map((x) => x[0]) });
for (const [i, [b, plant, region, nom]] of NDD.entries()) {
  await q(`update public.branches set plants = $2, sort = $3, login_mode = 'people', count_from = '06:00', count_to = '23:00', work_days = '{1,2,3,4,5,6}' where name = $1`, [b, [plant], i + 1]);
  await rpc("admin_branch_meta", { p_token: OWNER, p_branch: b, p_region: region, p_nom: nom });
}
const SUPER = await rpc("hq_user_save", { p_token: OWNER, p_id: null, p_email: "superadmin@test.my", p_name: "Superadmin (test)", p_role: "superadmin" });
const sTok = (await rpc("hq_login", { p_email: "superadmin@test.my", p_password: SUPER.tempPassword })).token;
await rpc("hq_user_save", { p_token: sTok, p_id: null, p_email: "hqadmin@test.my", p_name: "HQ Admin (test)", p_role: "admin" });
await rpc("hq_user_save", { p_token: sTok, p_id: null, p_email: "finance@test.my", p_name: "Finance (test)", p_role: "finance" });
await q(`update public.hq_users set pw_hash = extensions.crypt($1, extensions.gen_salt('bf')), must_change = false`, [HQPW]);
const ROLES = [["om", ["om"]], ["admin", ["admin"]], ["spv", ["sup"]], ["lo", ["lo"]]];
const people = {};
let fi = 0;
for (const [b, plant] of NDD) {
  people[b] = {};
  for (const [u, roles] of ROLES) {
    if (u === "lo" && !LSH.includes(b)) continue;
    const name = FIRST[fi++ % FIRST.length] + " " + plant.slice(2);
    await rpc("wh_person_save", { p_token: OWNER, p_branch: b, p_id: null, p_name: name, p_username: `${u}.${plant}`, p_roles: roles });
    people[b][u] = { user: `${u}.${plant}`, name };
  }
}
await q(`update public.people set pin_hash = extensions.crypt($1, extensions.gen_salt('bf')), must_change = false`, [PIN]);
await rpc("admin_holidays", { p_token: OWNER, p_add: { day: "2026-12-11", name: "Sultan of Selangor's Birthday", branches: ["NDD Shah Alam", "NDD Semenyih"] } });
await rpc("admin_holidays", { p_token: OWNER, p_add: { day: "2026-12-24", name: "Christmas Eve (Sabah)", branches: ["NDD Sabah", "NDD Keningau"] } });
await rpc("admin_holidays", { p_token: OWNER, p_add: { day: "2026-12-25", name: "Christmas Day", branches: [] } });
const login = async (b, u) => (await rpc("user_login", { p_user: people[b][u].user, p_pin: PIN })).token;

// ---------- one NDD counts today's DCC list
async function countDaily(b, d, opts = {}) {
  const tok = await login(b, rnd() < 0.7 ? "admin" : "spv");
  await rpc("counter_branch", { p_token: tok, p_branch: b });
  const [tk] = await q(`select id, skus from public.stock_takes where kind = 'daily' and branch = $1 and count_date = $2`, [b, d]);
  if (!tk || !tk.skus || !tk.skus.length) { log("  no list", b, d); return false; }
  const names = [people[b].admin.name.split(" ")[0], pick(FIRST)];
  const start = opts.start || `0${7 + Math.floor(rnd() * 2)}:${String(Math.floor(rnd() * 50) + 10)}`;
  await setNow(d, start);
  const dev = "seed-" + b.replace(/\W+/g, "-").toLowerCase();
  const s = await rpc("counter_start", { p_token: tok, p_device: dev, p_branch: b, p_role: "ops", p_data: { member: names.join(", "), names, countedBy: names.join(", "), lines: {} } });
  const sys = await q(`select code, batch, qty from public.sys_stock where take_id = $1 and branch = $2`, [tk.id, b]);
  const lines = {};
  const take = opts.partial ? sys.slice(0, Math.ceil(sys.length / 2)) : sys;
  for (const r of take) {
    let v = Number(r.qty); const p = per[r.code] ? per[r.code].per : 1;
    let remark = "";
    if (rnd() < (opts.sloppy ? 0.25 : 0.07)) { const dv = (rnd() < 0.5 ? -1 : 1) * (rnd() < 0.6 ? Math.ceil(rnd() * 6) : p); v = Math.max(0, v + dv); if (dv < 0 && rnd() < 0.5) remark = pick(["Damaged carton", "Short from DO", "Found in staging", "Expired, moved aside"]); }
    lines[`${r.code}|${r.batch}`] = { code: r.code, batch: r.batch, ...split(r.code, v), remark };
  }
  const data = { member: names.join(", "), names, countedBy: names.join(", "), startedAt: `${d}T${start}:00+08:00`, lines };
  await rpc("counter_save", { p_token: tok, p_device: dev, p_id: s.id, p_data: data });
  if (opts.partial) return true;
  const hh = Number(start.slice(0, 2)) + 1; await setNow(d, `${String(hh).padStart(2, "0")}:${String(Math.floor(rnd() * 50) + 5)}`);
  await rpc("counter_submit", { p_token: tok, p_device: dev, p_id: s.id, p_data: { ...data, sign: Object.fromEntries(names.map((n) => [n, { img: "", at: d }])) } });
  return true;
}

// ---------- LSH helpers: goods in with expiry month, SAP sales report → GIO → pick → load → trip result
const lshTok = {};
const STORES = ["Kedai Runcit Maju Jaya", "Pasaraya Sri Murni", "Mini Market Bunga Raya", "Kedai Ah Seng", "Pasar Mini Harmoni", "Kedai Runcit Pak Mat", "Hypermart Seri Indah", "Kedai Kopi Wan", "Mart Setia Alam", "Kedai Runcit Cahaya",
  "Pasaraya Bintang Timur", "Kedai Runcit Seri Mawar", "Mini Mart Anggerik", "Kedai Lim Brothers", "Pasaraya Rakyat Jaya", "Kedai Runcit Haji Salleh", "Mart 24 Jam Sentosa", "Kedai Runcit Nur Iman",
  "Pasar Mini Kampung Baru", "Kedai Ah Huat", "Pasaraya Keluarga", "Mini Market Sri Damai", "Kedai Runcit Pak Long", "Kedai Selvam Store", "Pasaraya Mutiara", "Kedai Runcit Dua Saudara"];
const VOL = { "NDD Shah Alam": { inv: 24, cn: 2, trips: 3 }, "NDD Melaka": { inv: 14, cn: 5, trips: 2 } };   // a normal day, roughly as the SAP report shows
const LORRY = [["WXA 4821", "3 ton", "Rahman", "Faizal"], ["BMK 2093", "1 ton", "Ah Kow", "Siva"], ["VFB 7310", "5 ton", "Kamarul", "Danish"]];
const ym = (d, k) => { const x = new Date(Date.UTC(+d.slice(0, 4), +d.slice(5, 7) - 1 + k, 1)); return x.toISOString().slice(0, 7); };
let invNo = 6711000000;
// pcs of a sales report line (what the app stores)
const pcsOf = (l) => Math.abs(l.uom === "KAR" ? l.qty * per[l.code].per : l.uom === "BOX" ? l.qty * per[l.code].box : l.qty);
function salesRows(b, d, n, used) {
  const codes = Object.keys(stock[b]).filter((c) => stock[b][c] > per[c].per * 6 && !used.has(c)), rows = [];
  for (let k = 0; k < n; k++) {
    const st = pick(STORES), big = rnd() < 0.12;
    const ls = codes.sort(() => rnd() - 0.5).slice(0, 3 + Math.floor(rnd() * (big ? 12 : 7))).map((c) => {
      const u = rnd(), b = per[c].box;
      if (u < 0.58 || (!b && u < 0.95)) return { code: c, qty: (big ? 5 : 1) + Math.floor(rnd() * (big ? 30 : 4)), uom: "KAR", ctnQty: null };
      if (u < 0.95 && b) return { code: c, qty: 1 + Math.floor(rnd() * 8), uom: "BOX", ctnQty: null };
      return { code: c, qty: 1 + Math.floor(rnd() * Math.min(24, per[c].per - 1)), uom: "PC", ctnQty: null };
    });
    ls.forEach((l) => { l.ctnQty = +(l.uom === "KAR" ? l.qty : l.uom === "BOX" ? l.qty * per[l.code].box / per[l.code].per : l.qty / per[l.code].per).toFixed(3); });
    if (!ls.length) continue;
    rows.push({ doc: String(++invNo), billType: "ZBE1", branch: b, custCode: "C" + (6400000 + STORES.indexOf(st) * 37), custName: st, channel: pick(["SPS", "IDS", "WHS"]), date: d, lines: ls });
  }
  return rows;
}
async function lshDay(b, d, isToday) {
  const lo = lshTok[b].lo, om = lshTok[b].om;
  const codes = Object.keys(stock[b]);
  await setNow(d, "08:40");
  const V = VOL[b], rows = salesRows(b, d, Math.round(V.inv * (0.7 + rnd() * 0.6)), new Set());
  // the morning DO from the factory: a few SKUs, plus whatever today's orders would otherwise run short of
  const need = {}; rows.forEach((r) => r.lines.forEach((l) => { need[l.code] = (need[l.code] || 0) + pcsOf(l); }));
  const rec = codes.sort(() => rnd() - 0.5).slice(0, 3 + Math.floor(rnd() * 3));
  for (const c of Object.keys(need)) if (!rec.includes(c) && stock[b][c] < need[c] + per[c].per * 3) rec.push(c);
  const recLines = rec.map((c) => ({ code: c, qty: per[c].per * (10 + Math.floor(rnd() * 40)) + Math.max(0, Math.ceil(((need[c] || 0) + per[c].per * 3 - stock[b][c]) / per[c].per) * per[c].per), batch: ym(d, 6 + Math.floor(rnd() * 6)) }));
  if (rnd() < 0.2 && !need[recLines[0].code]) recLines[0].area = "bs";
  await rpc("lsh_add", { p_token: lo, p: { type: "receive", doc: "DO" + d.slice(5).replace("-", "") + b.slice(4, 6).toUpperCase() + Math.floor(rnd() * 90 + 10), lines: recLines } });
  recLines.forEach((l) => { if (l.area === "bs") bad[b][l.code] = (bad[b][l.code] || 0) + l.qty; else stock[b][l.code] += l.qty; });
  // the LO uploads SAP's sales report: invoices of the day, sometimes a credit note
  await setNow(d, "09:30");
  for (let k = 0; k < Math.round(V.cn * (0.5 + rnd())) + (isToday ? 1 : 0); k++) {
    const ls = [...codes].sort(() => rnd() - 0.5).slice(0, 1 + Math.floor(rnd() * 4)).map((c) => ({ code: c, qty: -(1 + Math.floor(rnd() * 12)), uom: "PC", ctnQty: 0, sloc: "BS00" }));
    rows.push({ doc: String(++invNo), billType: "ZBE4", branch: b, custCode: "C" + (6400000 + Math.floor(rnd() * 900)), custName: pick(STORES), date: d, reason: pick(["KDRTBS : EXPIRED DARI OUTLET", "KDRTBS : ROSAK", "KDRTBS : NEAR EXPIRY"]), lines: ls });
  }
  await rpc("lsh_upload_sales", { p_token: lo, p_rows: rows });
  const sales = rows.filter((r) => r.billType === "ZBE1"), cn = rows.filter((r) => r.billType === "ZBE4");
  // today: one trip printed and waiting for picking, the rest still waiting for a lorry; a credit note still to come
  const nt = VOL[b].trips, size = Math.ceil(sales.length / nt), trips = [];
  for (let k = 0; k < nt; k++) trips.push(sales.slice(k * size, (k + 1) * size));
  if (isToday) trips.splice(b === "NDD Shah Alam" ? 1 : 0);   // today: Shah Alam has one trip printed, the rest waits for a lorry
  for (let k = 0; k < trips.length; k++) {
    const tr = trips[k]; if (!tr.length) continue;
    const L = LORRY[k % LORRY.length];
    await setNow(d, `${10 + k}:05`);
    const g = await rpc("lsh_gio_create", { p_token: lo, p: { docs: tr.map((x) => x.doc), vehicle: L[0], lorryType: L[1], driver: L[2], helper: L[3] } });
    if (rnd() < 0.5) {   // a store asks for a newer batch
      const gd = await rpc("lsh_gio", { p_token: lo, p_gio: g.id }); const inv = gd.invoices[0], l = inv.lines[0], alt = (gd.batches[l.code] || []).slice(-1)[0];
      if (alt) await rpc("lsh_gio_batch", { p_token: lo, p_gio: g.id, p_code: l.code, p_doc: inv.doc, p_batch: alt.batch, p_reason: "store" }).catch(() => { });
    }
    try { await rpc("lsh_gio_printed", { p_token: lo, p_gio: g.id }); } catch (e) { console.log("print refused", b, d, e.message); await rpc("lsh_gio_cancel", { p_token: lo, p_gio: g.id }); continue; }
    if (isToday) continue;
    await setNow(d, `${10 + k}:40`); await rpc("lsh_gio_pick", { p_token: lo, p_gio: g.id });
    tr.forEach((x) => x.lines.forEach((l) => { stock[b][l.code] -= pcsOf(l); }));
    await setNow(d, `${11 + k}:00`); await rpc("lsh_gio_load", { p_token: lo, p_gio: g.id });
    const res = tr.map((x, i) => ({ doc: x.doc, status: "delivered" }));
    if (rnd() < 0.4) { res[0].status = "failed"; res[0].reason = pick(["outlet_closed", "refused", "no_time"]); }
    if (tr.length > 2 && rnd() < 0.3) { res[1].status = "partial"; res[1].reason = "wrong_item"; res[1].lines = [{ code: tr[1].lines[0].code, qty: Math.min(pcsOf(tr[1].lines[0]), per[tr[1].lines[0].code].per) }]; }
    const km0 = 20000 + Math.floor(rnd() * 5000);
    await setNow(d, `${15 + k}:10`); await rpc("lsh_gio_back", { p_token: lo, p_gio: g.id, p: { kmStart: km0, kmEnd: km0 + 30 + Math.floor(rnd() * 90), results: res } });
    for (const r of res.filter((x) => x.status !== "delivered")) {   // Sales Admin reverses in SAP; the goods go back to good stock
      const x = tr.find((y) => y.doc === r.doc), ls = r.status === "failed" ? x.lines.map((l) => ({ code: l.code, qty: pcsOf(l) })) : r.lines;
      await setNow(d, `${15 + k}:40`); await rpc("lsh_add", { p_token: lo, p: { type: "reversal", doc: r.doc, ref: "REV" + Math.floor(rnd() * 9000 + 1000), lines: ls } });
      ls.forEach((l) => { stock[b][l.code] += l.qty; });
    }
  }
  if (!isToday) for (const c of cn) {   // the credit note's goods arrive
    await setNow(d, "16:00"); await rpc("lsh_add", { p_token: lo, p: { type: "return", doc: c.doc, lines: c.lines.map((l) => ({ code: l.code, qty: pcsOf(l), area: "bs", batch: ym(d, -1 - Math.floor(rnd() * 3)) })) } });
    c.lines.forEach((l) => { bad[b][l.code] = (bad[b][l.code] || 0) + pcsOf(l); });
  }
  if (!isToday && rnd() < 0.3) {                            // something got crushed
    await setNow(d, "14:45"); const c = pick(codes.filter((x) => stock[b][x] > per[x].per)); const qn = per[c].per;
    await rpc("lsh_add", { p_token: lo, p: { type: "to_bs", note: "Crushed during loading", lines: [{ code: c, qty: qn }] } }); stock[b][c] -= qn; bad[b][c] = (bad[b][c] || 0) + qn;
  }
  if (rnd() < 0.35 || isToday) {                            // LO asks for a correction
    await setNow(d, "16:05"); const c = rec[0];
    const cr = await rpc("lsh_correct", { p_token: lo, p: { reason: "Typed 1 carton too many on the DO", lines: [{ code: c, qty: -per[c].per, area: "gs" }] } });
    if (!isToday) { await setNow(d, "16:30"); await rpc("lsh_decide", { p_token: om, p_entry: cr.entry, p_ok: true }); stock[b][c] -= per[c].per; }
  }
  if (isToday) return;
  if (rnd() < 0.85) { await setNow(d, "20:" + (30 + Math.floor(rnd() * 25))); await rpc("lsh_close_day", { p_token: om, p_pin: PIN }); }
}

// ---------- day by day
let opened = false;
for (const d of days) {
  const isToday = d === TODAY;
  await setToday(d);
  for (const [b] of NDD) if (!LSH.includes(b)) drift(b);
  // SAP lags a little behind the warehouse in the LSH NDDs on some days
  const sap = {}; for (const b of LSH) { sap[b] = { ...stock[b] }; if (opened && rnd() < 0.5) { const c = pick(Object.keys(sap[b])); sap[b][c] += per[c].per * (rnd() < 0.5 ? -1 : 1); } }
  await setNow(d, "06:45");
  await rpc("admin_load_daily", { p_token: OWNER, p_date: d, p_payload: payload(sap) });
  await setNow(d, "07:00"); await rpc("admin_dcc_today", { p_token: OWNER, p_date: d });   // HQ opens the overview: every NDD gets its list
  if (isToday) fs.writeFileSync(XLSX_JSON, JSON.stringify({ day: d, stock, bad, ndd: NDD }));
  // LSH starts on Mon 23 Nov with the morning MB52 as opening stock
  if (d === "2026-11-23") {
    for (const b of LSH) {
      await rpc("admin_lsh_branch", { p_token: OWNER, p_branch: b, p_login_mode: "people", p_lsh: true, p_cutoff: "21:00" });
      const [sn] = await q(`select id from public.snapshots where snap_date = $1 order by loaded_at desc limit 1`, [d]);
      await rpc("admin_lsh_reset", { p_token: OWNER, p_branch: b, p_source: "snapshot", p_ref: sn.id, p_at: `${d}T00:00:00+08:00` });
    }
    opened = true;
  }
  if (opened) for (const b of LSH) { lshTok[b] = { lo: await login(b, "lo"), om: await login(b, "om") }; }
  // daily counts
  for (const [b] of NDD) {
    if (isToday) { if (["NDD Johor", "NDD Penang", "NDD Kuching", "NDD Sabah"].includes(b)) await countDaily(b, d); else if (b === "NDD Kelantan") await countDaily(b, d, { partial: true }); continue; }
    const r = rnd();
    if (b === "NDD Sibu" && r < 0.35) continue;                       // a weak NDD misses days
    if (r < 0.05) continue;                                           // nobody counted
    if (r < 0.08) { const st = await login(b, "spv"); await setNow(d, "08:10"); try { await rpc("sup_skip", { p_token: st, p_branch: b, p_reason: pick(["Big delivery in, no manpower", "Forklift breakdown", "Stock take prep"]) }); } catch (e) { } continue; }
    await countDaily(b, d, { sloppy: b === "NDD Miri" });
  }
  if (opened) for (const b of LSH) await lshDay(b, d, isToday);
  if (opened && !isToday) {   // evening MB52 for the LSH comparison
    const ev = {}; for (const b of LSH) { ev[b] = { ...stock[b] }; if (rnd() < 0.6) { const c = pick(Object.keys(ev[b])); ev[b][c] += per[c].per * (rnd() < 0.5 ? -1 : 2); } }
    await setNow(d, "21:20"); await rpc("admin_load_daily", { p_token: OWNER, p_date: d, p_payload: payload(ev) });
    for (const b of LSH) {   // the OM explains most differences next morning
      const r = await rpc("admin_lsh_recon", { p_token: OWNER, p_branch: b, p_day: d });
      for (const row of (r.rows || []).filter((x) => x.status === "open")) if (rnd() < 0.7) await rpc("lsh_reason", { p_token: lshTok[b].om, p_branch: b, p_day: d, p_code: row.code, p_area: row.area, p_reason: pick(["sap", "count", "damage"]), p_note: "Checked with SAP team" }).catch(() => { });
    }
  }
  // the November month-end stock take runs on Sunday 29 Nov (no daily count that day)
  if (d === "2026-11-28") {
    const sun = "2026-11-29"; await setToday(sun); await setNow(sun, "07:00");
    await rpc("admin_draft", { p_token: OWNER, p_name: "Month-end stock take Nov 2026", p_scope: "total", p_skus: [] });
    await rpc("admin_set_mode", { p_token: OWNER, p_mode: "double" });
    await rpc("admin_load_mb52", { p_token: OWNER, p_payload: payload() });
    await rpc("admin_set_status", { p_token: OWNER, p_status: "open" });
    const [mt] = await q(`select (value #>> '{}')::uuid id from public.settings where key = 'current_take'`);
    for (const [b] of NDD) {
      if (b === "NDD Sibu") continue;   // Sibu never finished
      const sys = await q(`select code, batch, qty from public.sys_stock where take_id = $1 and branch = $2`, [mt.id, b]);
      for (const [role, u, dev] of [["ops", "spv", "m-ops-"], ["fin", "admin", "m-fin-"]]) {
        const tok = await login(b, u); const nm = [people[b][u].name.split(" ")[0]];
        await setNow(sun, role === "ops" ? "08:00" : "08:05");
        const s = await rpc("counter_start", { p_token: tok, p_device: dev + b, p_branch: b, p_role: role, p_data: { member: nm[0], names: nm, lines: {} } });
        const lines = {};
        for (const r of sys) { let v = Number(r.qty); if (rnd() < 0.06) v = Math.max(0, v + (rnd() < 0.5 ? -1 : 1) * Math.ceil(rnd() * 12)); lines[`${r.code}|${r.batch}`] = { code: r.code, batch: r.batch, ...split(r.code, v), remark: "" }; }
        await setNow(sun, role === "ops" ? "11:30" : "12:10");
        await rpc("counter_submit", { p_token: tok, p_device: dev + b, p_id: s.id, p_data: { member: nm[0], names: nm, lines, sign: { [nm[0]]: { img: "", at: sun } } } });
      }
    }
    await setNow(sun, "17:00"); await rpc("admin_set_status", { p_token: OWNER, p_status: "closed" });
    await rpc("admin_set_kpi_month", { p_token: OWNER, p_take: mt.id, p_month: "2026-11-01" });
    await setToday(d);
  }
  log(d, "done");
}
await setNow(TODAY, "09:40");
await rpc("admin_settings", { p_token: OWNER, p_patch: { photo_min: 3 } });
await q(`delete from public.settings where key in ('test_today', 'test_now')`);

// ---------- write it out for the test schema
const SKIP = new Set(["tokens", "login_attempts", "skus", "barcodes"]);
const tabs = (await q(`select c.relname t from pg_class c join pg_namespace n on n.oid = c.relnamespace where n.nspname = 'public' and c.relkind = 'r'`)).map((r) => r.t);
const deps = await q(`select c1.relname a, c2.relname b from pg_constraint k join pg_class c1 on c1.oid = k.conrelid join pg_class c2 on c2.oid = k.confrelid join pg_namespace n on n.oid = c1.relnamespace where k.contype = 'f' and n.nspname = 'public' and c1.relname <> c2.relname`);
const order = []; const seen = new Set();
const visit = (t) => { if (seen.has(t)) return; seen.add(t); deps.filter((x) => x.a === t).forEach((x) => visit(x.b)); order.push(t); };
tabs.sort().forEach(visit);
const out = ["-- TEST environment dummy data, made by tools/test-env/seed.mjs. Do not load into public.", "begin;",
  `truncate ${tabs.map((t) => "test." + t).join(", ")} cascade;`, "truncate test_private.secrets;",
  "insert into test.skus select * from public.skus;", "insert into test.barcodes select * from public.barcodes;"];
for (const t of order) {
  if (SKIP.has(t)) continue;
  const rows = await q(`select coalesce(jsonb_agg(to_jsonb(x)), '[]'::jsonb) j from public.${t} x`);
  const j = JSON.stringify(rows[0].j); if (j === "[]") continue;
  for (let i = 0; i < 1; i++) out.push(`insert into test.${t} select * from jsonb_populate_recordset(null::test.${t}, $j$${j}$j$::jsonb);`);
}
const sec = await q(`select coalesce(jsonb_agg(to_jsonb(x)), '[]'::jsonb) j from private.secrets x where key in ('owner_hash', 'finance_hash')`);
out.push(`insert into test_private.secrets select * from jsonb_populate_recordset(null::test_private.secrets, $j$${JSON.stringify(sec[0].j)}$j$::jsonb);`);
const seqs = await q(`select table_name t, column_name c from information_schema.columns where table_schema = 'public' and column_default like 'nextval%'`);
for (const s of seqs) out.push(`select setval(pg_get_serial_sequence('test.${s.t}', '${s.c}'), coalesce((select max(${s.c}) from test.${s.t}), 1));`);
// keep a copy in schema test_seed so "Reset test data" can bring this state back on any later day (reset.sql)
out.push(`select test_private.seed_save('${TODAY}'::date, array[${order.filter((t) => !SKIP.has(t)).map((t) => `'${t}'`).join(", ")}]);`);
out.push("commit;");
fs.writeFileSync(OUT, out.join("\n") + "\n");
const n = await q(`select (select count(*) from public.count_sessions)::int s, (select count(*) from public.stock_takes)::int t, (select count(*) from public.lsh_moves)::int m, (select count(*) from public.lsh_recon)::int r`);
log("written", fs.statSync(OUT).size, "bytes", n[0]);
// a practice sales report for the test env (same layout as SAP's): new invoices + credit notes for the LSH NDDs
invNo = 6719000000;
const practice = [];
for (const b of LSH) {
  practice.push(...salesRows(b, TODAY, b === "NDD Shah Alam" ? 12 : 8, new Set()));
  for (let k = 0; k < (b === "NDD Shah Alam" ? 2 : 3); k++) {
    const c = pick(Object.keys(stock[b]));
    practice.push({ doc: String(++invNo), billType: "ZBE4", branch: b, custCode: "C" + (6400000 + Math.floor(rnd() * 900)), custName: pick(STORES), date: TODAY, reason: "KDRTBS : EXPIRED DARI OUTLET", lines: [{ code: c, qty: -(1 + Math.floor(rnd() * 12)), uom: "PC", ctnQty: 0, sloc: "BS00" }] });
  }
}
fs.writeFileSync(new URL("./practice_sales.json", import.meta.url), JSON.stringify(practice));
log("practice report:", practice.length, "documents");
process.exit(0);
