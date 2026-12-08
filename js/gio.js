/* Deliveries on the warehouse device: SAP sales report upload, invoices waiting for a lorry, GIO (one lorry trip)
   with a batch preview (FEFO, changeable per line or per invoice), printing GIO and IR, picking, loading, the
   itinerary result, and credit notes waiting to be received. Quantities are pcs on the server, shown as cartons. */
import { S, hooks, store } from "./state.js";
import { rpc } from "./api.js";
import { el, msg, toast, errText, openModal, closeModal, confirmBox, numPad } from "./ui.js";
import { svg, ICON } from "./count.js";
import { t } from "./i18n.js";
import { backRow } from "./wh.js";
import { thumb } from "./skuphotos.js";
import { xlsxLib } from "./export.js";
import { fmtCtn, ctnOf, qtySheet, loadLsh, startForm } from "./lsh.js";

var PS = {};  /* pack sizes sent with a GIO, for printing where the SKU list isn't loaded (HQ) */
function sku(code) { var s = (S.skuIndex && S.skuIndex[code]) || (S.skus || []).find(function (x) { return x.code === code; }); if (s && s.per) return s; var p = PS[code]; return p ? { code: code, desc: (s && s.desc) || p.desc || "", per: p.per, perBox: p.perBox } : s || { code: code, desc: "" }; }
function go(view) { S.wh.view = view; hooks.render(); window.scrollTo(0, 0); }
function hhmm(ts) { return ts ? new Date(ts).toLocaleTimeString("en-GB", { hour: "2-digit", minute: "2-digit", timeZone: "Asia/Kuala_Lumpur" }) : ""; }
function dmy(d) { if (!d) return ""; var m = /^(\d{4})-(\d{2})-(\d{2})/.exec(d); return m ? m[3] + "/" + m[2] + "/" + m[1] : d; }
function expTxt(b) { var m = /^(\d{4})-(\d{2})/.exec(b || ""); return m ? m[2] + "/" + m[1] : t("noBatch"); }
function lifeTxt(n) { return n == null ? "" : n < 0 ? t("expired") : t("moLeft", { n: n }); }
function ctnSum(lines) { return lines.reduce(function (a, l) { return a + (ctnOf(l.code, l.qty) || 0); }, 0); }
function r1(x) { return (Math.round(x * 10) / 10).toLocaleString("en-MY"); }
/* cartons / boxes / packs of a pcs quantity, as printed */
export function split(code, q) {
  var s = sku(code), per = Number(s.per) || 0, pb = Number(s.perBox) || 0, c = per ? Math.trunc(q / per) : 0, rest = q - c * per, b = pb ? Math.trunc(rest / pb) : 0;
  return [c, b, Math.round(rest - b * pb)];
}
async function call(fn, okMsg) {
  try { var r = await fn(); if (okMsg) toast(okMsg); return r; }
  catch (e) { msg(t("cantSave"), e.code === "OFFLINE" ? t("offline") : errText(e)); throw e; }
}

/* ---------- SAP "Report Document Sales Malaysia" (.xlsx) → one row per billing number ---------- */
export async function readSales(file) {
  await xlsxLib();
  var wb = window.XLSX.read(new Uint8Array(await file.arrayBuffer()), { type: "array" });
  var ws = wb.Sheets[wb.SheetNames[0]], aoa = window.XLSX.utils.sheet_to_json(ws, { header: 1, raw: true, defval: "" });
  var hi = aoa.findIndex(function (r, i) { return i < 15 && r.some(function (c) { return String(c).trim() === "Billing Number"; }); });
  if (hi < 0) throw new Error(t("salesNotReport"));
  var H = aoa[hi].map(function (c) { return String(c).trim(); }), col = function (n) { return H.indexOf(n); };
  var need = ["Billing Number", "Item Code", "Quantity", "UoM Code", "Branch Name"];
  var miss = need.filter(function (n) { return col(n) < 0; });
  if (miss.length) throw new Error(t("salesMissing", { c: miss.join(", ") }));
  var C = {}; ["Item Code", "Description.", "Billing Type", "Cancel Bill. Doc.", "Customer/Vendor Code", "Customer/Vendor Name", "Distribution Channel", "Billing Number",
    "Delivery Number", "Sales Order Number", "Customer Reference", "Ship to", "Posting Date", "Branch Name", "Quantity", "UoM Code", "CTN Qty", "Salesman Name", "Storage Location", "Reason Code"].forEach(function (n) { C[n] = col(n); });
  function v(r, n) { var i = C[n]; return i < 0 ? "" : r[i]; }
  function day(x) {
    if (typeof x === "number" && x > 20000) { var c = window.XLSX.SSF.parse_date_code(x); return c.y + "-" + String(c.m).padStart(2, "0") + "-" + String(c.d).padStart(2, "0"); }
    var s = String(x || "").trim(), m = /^(\d{1,2})[./-](\d{1,2})[./-](\d{4})/.exec(s);
    if (m) return m[3] + "-" + m[2].padStart(2, "0") + "-" + m[1].padStart(2, "0");
    return /^\d{4}-\d{2}-\d{2}/.test(s) ? s.slice(0, 10) : "";
  }
  var by = {}, order = [];
  aoa.slice(hi + 1).forEach(function (r) {
    var doc = String(v(r, "Billing Number")).trim(), code = String(v(r, "Item Code")).trim();
    if (!doc || !code) return;
    var x = by[doc];
    if (!x) {
      x = by[doc] = { doc: doc, billType: String(v(r, "Billing Type")).trim(), cancel: String(v(r, "Cancel Bill. Doc.")).trim(), branch: String(v(r, "Branch Name")).trim(),
        custCode: String(v(r, "Customer/Vendor Code")).trim(), custName: String(v(r, "Customer/Vendor Name")).trim(), shipTo: String(v(r, "Ship to")).trim(),
        channel: String(v(r, "Distribution Channel")).trim(), delivery: String(v(r, "Delivery Number")).trim(), so: String(v(r, "Sales Order Number")).trim(),
        ref: String(v(r, "Customer Reference")).trim(), salesman: String(v(r, "Salesman Name")).trim(), reason: String(v(r, "Reason Code")).trim(), date: day(v(r, "Posting Date")), lines: [] };
      order.push(doc);
    }
    x.lines.push({ code: code, desc: String(v(r, "Description.")).trim(), qty: Number(v(r, "Quantity")) || 0, uom: String(v(r, "UoM Code")).trim(), ctnQty: Number(v(r, "CTN Qty")) || null, sloc: String(v(r, "Storage Location")).trim() });
  });
  var rows = order.map(function (d) { return by[d]; }), per = {};
  rows.forEach(function (r) { var p = per[r.branch] || (per[r.branch] = { sale: 0, ret: 0, cancel: 0 }); if (r.cancel) p.cancel++; else if (r.billType === "ZBE4") p.ret++; else p.sale++; });
  return { rows: rows, per: per, lines: aoa.length - hi - 1 };
}

/* ---------- the delivery card on the stock home ---------- */
export function deliveryCard(app, L, row) {
  var s = L.sales || {}, gios = (L.gios || []).filter(function (g) { return g.status !== "back"; });
  app.append(el("h3", { class: "sect", text: t("delivery") }));
  var list = el("div", { class: "card wh-list", style: "padding:0" });
  list.append(row(t("salesTitle"), s.waiting ? t("nInv", { n: s.waiting }) + " · " + (s.waitingCtn || 0) + " " + t("ctn") : s.lastUpload ? t("upTo", { t: hhmm(s.lastUpload) }) : t("noUpload"),
    function () { go("sales"); }, s.waiting ? "warn" : ""));
  gios.forEach(function (g) {
    list.append(row(g.docNo + " · " + g.vehicle, t("gs_" + gStep(g)) + (g.short ? " · !" : ""), function () { S.wh.gio = g.id; S.wh.gioData = null; go("gio"); }, g.short ? "bad" : "info"));
  });
  if (s.returns) list.append(row(t("returnsTitle"), t("nInv", { n: s.returns }), function () { go("returns"); }, "warn"));
  var done = (L.gios || []).filter(function (g) { return g.status === "back"; });
  if (done.length) list.append(row(t("tripsDone"), String(done.length), function () { go("trips"); }));
  app.append(list);
}
function gStep(g) { return g.status === "draft" ? (g.printed ? "printed" : "draft") : g.status; }

/* ---------- sales report: upload, invoices waiting for a lorry ---------- */
export function renderSales(app) {
  var w = S.wh, D = w.sales, sel = w.salesSel || (w.salesSel = {});
  app.append(backRow(function () { w.salesSel = {}; w.sales = null; go(""); }, t("salesTitle")));
  if (!D) { app.append(el("div", { class: "center muted", text: "…" })); rpc("lsh_sales", { p_token: w.token }).then(function (r) { w.sales = r; hooks.render(); }, function (e) { msg(t("cantLoad"), errText(e)); }); return; }
  var inp = el("input", { type: "file", accept: ".xlsx,.xls", style: "display:none", onchange: function () { if (inp.files[0]) upload(inp.files[0]); inp.value = ""; } });
  app.append(inp, el("button", { class: "btn block", style: "margin-bottom:6px", onclick: function () { inp.click(); } }, svg('<path d="M12 16V4M7 9l5-5 5 5M4 20h16"/>', 18), " " + t("uploadSales")));
  app.append(el("p", { class: "small muted", style: "margin:0 0 10px", text: D.lastUpload ? t("lastUp", { t: new Date(D.lastUpload).toLocaleString("en-GB", { day: "2-digit", month: "short", hour: "2-digit", minute: "2-digit", timeZone: "Asia/Kuala_Lumpur" }) }) : t("salesHow") }));
  var all = D.waiting || [], f = (w.salesQ || "").toLowerCase();
  var q = el("input", { type: "search", placeholder: t("searchInv"), value: w.salesQ || "", oninput: function () { w.salesQ = q.value; hooks.render(); setTimeout(function () { var x = document.querySelector("input[type=search]"); if (x) { x.focus(); x.setSelectionRange(x.value.length, x.value.length); } }, 0); } });
  app.append(el("h3", { class: "sect", text: t("waitRouting") + " · " + all.length }));
  if (all.length > 6) app.append(el("div", { style: "margin-bottom:8px" }, q));
  var list = el("div", { class: "card wh-list", style: "padding:0" });
  if (!all.length) list.append(el("div", { class: "muted", style: "padding:14px", text: t("noWaiting") }));
  all.filter(function (x) { return !f || (x.doc + " " + x.cust + " " + x.custCode).toLowerCase().indexOf(f) >= 0; }).forEach(function (x) {
    list.append(el("label", { class: "wh-line" },
      el("input", { type: "checkbox", class: "wh-chk", checked: !!sel[x.doc], onchange: function (e) { if (e.target.checked) sel[x.doc] = 1; else delete sel[x.doc]; hooks.render(); } }),
      el("div", { class: "wh-tx" }, el("b", { text: x.cust || x.custCode }), el("span", { class: "small muted", text: x.doc + " · " + dmy(x.date) + " · " + x.lines.length + " SKU" + (x.channel ? " · " + x.channel : "") })),
      el("span", { class: "wh-due", text: r1(Number(x.ctn) || 0) + " " + t("ctn") })));
  });
  app.append(list);
  var picked = all.filter(function (x) { return sel[x.doc]; });
  if (picked.length) {
    var ctn = picked.reduce(function (a, x) { return a + (Number(x.ctn) || 0); }, 0), outlets = {};
    picked.forEach(function (x) { outlets[x.custCode || x.doc] = 1; });
    app.append(el("div", { class: "wh-sticky" }, el("button", { class: "btn primary block big1", text: t("makeGio", { n: picked.length, o: Object.keys(outlets).length, c: r1(ctn) }), onclick: function () { lorrySheet(picked.map(function (x) { return x.doc; })); } })));
  }
}
async function upload(file) {
  var R;
  try { R = await readSales(file); } catch (e) { msg(t("salesTitle"), errText(e)); return; }
  var mine = S.wh.lsh && S.wh.lsh.branch, p = R.per[mine] || { sale: 0, ret: 0, cancel: 0 }, others = Object.keys(R.per).filter(function (b) { return b !== mine; }).length;
  var rows = R.rows.filter(function (r) { return r.branch === mine; });
  if (!rows.length) { msg(t("salesTitle"), t("salesNone", { b: mine })); return; }
  confirmBox(t("uploadSales"), t("salesSum", { b: mine, s: p.sale, r: p.ret, c: p.cancel }) + (others ? "\n" + t("salesOthers", { n: others }) : ""), t("upload"), async function () {
    var r = await call(function () { return rpc("lsh_upload_sales", { p_token: S.wh.token, p_rows: rows }); });
    var x = r[mine] || {};
    var extra = [];
    if ((x.offGio || []).length) extra.push(t("salesOffGio", { d: x.offGio.join(", ") }));
    if ((x.cancelledLate || []).length) extra.push(t("salesCancelLate", { d: x.cancelledLate.join(", ") }));
    if ((x.noPack || []).length) extra.push(t("salesNoPack", { d: x.noPack.join("; ") }));
    msg(t("uploaded"), [t("salesDone", { n: x.new || 0, r: x.returns || 0, o: x.old || 0, c: x.cancelled || 0 })].concat(extra).join("\n\n"));
    S.wh.sales = null; await loadLsh(); hooks.render();
  });
}
function lorrySheet(docs) {
  var key = "mw-lorry-" + (S.wh.lsh && S.wh.lsh.branch), last = store(key) || {};
  openModal(function (sh) {
    function inp(k, ph, up) { return el("input", { value: last[k] || "", placeholder: ph || "", autocomplete: "off", style: up ? "text-transform:uppercase" : "" }); }
    var v = inp("vehicle", "WXA 1234", true), ty = inp("lorryType", "3 ton"), dr = inp("driver"), hp = inp("helper"), err = el("div", { class: "wh-pinerr", role: "alert" });
    function f(l, i) { return el("label", { class: "wh-field" }, el("span", { text: l }), i); }
    sh.append(el("h3", { text: t("lorryTitle") }), el("p", { class: "small muted", text: t("lorrySub", { n: docs.length }) }),
      f(t("vehicle"), v), f(t("lorryType"), ty), f(t("driver"), dr), f(t("helperOpt"), hp), err,
      el("div", { class: "row", style: "margin-top:12px" }, el("button", { class: "btn", style: "flex:1", text: t("cancel"), onclick: closeModal }),
        el("button", { class: "btn primary", style: "flex:2", text: t("createGio"), onclick: async function (e) {
          var p = { docs: docs, vehicle: v.value.trim(), lorryType: ty.value.trim(), driver: dr.value.trim(), helper: hp.value.trim() };
          if (!p.vehicle) { err.textContent = t("vehicle"); v.focus(); return; }
          if (!p.driver) { err.textContent = t("driver"); dr.focus(); return; }
          e.currentTarget.disabled = true;
          try {
            var r = await rpc("lsh_gio_create", { p_token: S.wh.token, p: p });
            store(key, { vehicle: p.vehicle, lorryType: p.lorryType, driver: p.driver, helper: p.helper });
            closeModal(); S.wh.salesSel = {}; S.wh.sales = null; S.wh.gio = r.id; S.wh.gioData = null; toast("✓ " + r.docNo); await loadLsh(); go("gio");
          } catch (x) { err.textContent = errText(x); e.currentTarget.disabled = false; }
        } })));
    setTimeout(function () { (last.vehicle ? dr : v).focus(); }, 60);
  });
}

/* ---------- one GIO ---------- */
async function loadGio() { S.wh.gioData = await rpc("lsh_gio", { p_token: S.wh.token, p_gio: S.wh.gio }); PS = S.wh.gioData.skus || {}; hooks.render(); }
export function renderGio(app) {
  var w = S.wh, g = w.gioData;
  app.append(backRow(function () { w.gioData = null; go(""); }, g ? g.docNo : "GIO"));
  if (!g || g.id !== w.gio) { app.append(el("div", { class: "center muted", text: "…" })); loadGio().catch(function (e) { msg(t("cantLoad"), errText(e)); }); return; }
  var step = g.status === "draft" ? (g.printedAt ? "printed" : "draft") : g.status;
  var steps = ["draft", "printed", "picked", "loaded", "back"], at = steps.indexOf(step);
  app.append(el("div", { class: "gio-steps" }, steps.map(function (s, i) { return el("span", { class: i < at ? "done" : i === at ? "on" : "", text: t("gs_" + s) }); })));
  var outlets = {}; g.invoices.forEach(function (i) { outlets[i.custCode || i.doc] = 1; });
  app.append(el("div", { class: "card", style: "padding:10px 14px" },
    kv(t("vehicle"), g.vehicle + (g.lorryType ? " · " + g.lorryType : "")), kv(t("driver"), g.driver + (g.helper ? " · " + g.helper : "")),
    kv(t("invoices"), g.invoices.length + " · " + Object.keys(outlets).length + " " + t("outlets")), kv(t("total"), r1(ctnSum(g.lines)) + " " + t("ctn"))));
  if (g.status === "draft") return gioDraft(app, g);
  if (g.status === "picked") {
    app.append(el("div", { class: "wh-note info", text: t("pickedNote", { t: hhmm(g.pickedAt) }) }));
    pickList(app, g, false);
    app.append(el("div", { class: "wh-sticky" }, el("button", { class: "btn primary block big1", text: t("confirmLoad"), onclick: function () {
      confirmBox(t("confirmLoad"), t("loadSub", { v: g.vehicle, n: g.invoices.length }), t("confirmLoad"), async function () { await call(function () { return rpc("lsh_gio_load", { p_token: w.token, p_gio: g.id }); }, "✓ " + t("loadedOk")); await loadLsh(); await loadGio(); });
    } })), printRow(g));
    return;
  }
  if (g.status === "loaded") return gioBack(app, g);
  // back
  var fail = g.invoices.filter(function (i) { return i.status === "failed"; }).length, part = g.invoices.filter(function (i) { return i.status === "partial"; }).length;
  var km = g.kmEnd != null && g.kmStart != null ? g.kmEnd - g.kmStart : null;
  app.append(el("div", { class: "card", style: "padding:10px 14px" }, kv(t("delivered"), String(g.invoices.length - fail - part)), kv(t("failed"), String(fail)), kv(t("partReturn"), String(part)),
    kv(t("successRate"), Math.round((g.invoices.length - fail) / g.invoices.length * 100) + "%"), km != null ? kv("KM", String(km)) : null));
  if (fail || part) app.append(el("button", { class: "btn block", style: "margin-top:8px", text: t("goStaging"), onclick: function () { go("staging"); } }));
  invList(app, g, false);
  app.append(printRow(g));
}
function kv(a, b) { return el("div", { class: "wh-kv", style: "margin:0;border-top:0;padding:4px 0" }, el("span", { class: "muted", text: a }), el("b", { text: b })); }
function printRow(g) { return el("button", { class: "btn block", style: "margin-top:10px", onclick: function () { printDocs(g); } }, svg('<path d="M6 9V3h12v6M6 18H4v-7h16v7h-2M8 14h8v7H8z"/>', 18), " " + t("reprint")); }

function gioDraft(app, g) {
  var w = S.wh, shorts = g.lines.filter(function (l) { return l.short > 0; }).length;
  if (g.printedAt) app.append(el("div", { class: "wh-note info", text: t("printedNote", { t: hhmm(g.printedAt) }) }));
  else app.append(el("div", { class: "wh-note info", text: t("previewNote") }));
  if (shorts) app.append(el("div", { class: "wh-note", text: t("shortNote", { n: shorts }) }));
  pickList(app, g, true);
  invList(app, g, true);
  var bar = el("div", { class: "wh-sticky" });
  if (!g.printedAt) bar.append(el("button", { class: "btn primary block big1", disabled: !!shorts, onclick: async function (e) {
    e.currentTarget.disabled = true;
    try { await rpc("lsh_gio_printed", { p_token: w.token, p_gio: g.id }); await loadGio(); printDocs(w.gioData); }
    catch (x) { msg(t("cantSave"), errText(x)); hooks.render(); }
  } }, svg('<path d="M6 9V3h12v6M6 18H4v-7h16v7h-2M8 14h8v7H8z"/>', 20), " " + t("printGio")));
  else bar.append(el("button", { class: "btn primary block big1", text: t("pickDone"), onclick: function () {
    confirmBox(t("pickDone"), t("pickSub"), t("pickDone"), async function () { await call(function () { return rpc("lsh_gio_pick", { p_token: w.token, p_gio: g.id }); }, "✓ " + t("pickedOk")); await loadLsh(); await loadGio(); });
  } }));
  app.append(bar);
  if (g.printedAt) app.append(printRow(g));
  app.append(el("p", { class: "center", style: "margin-top:14px" }, el("button", { class: "link", style: "color:var(--bad)", text: t("cancelGio"), onclick: function () {
    confirmBox(t("cancelGio"), t("cancelGioSub", { n: g.invoices.length }), t("cancelGio"), async function () { await call(function () { return rpc("lsh_gio_cancel", { p_token: w.token, p_gio: g.id }); }, t("gioCancelled")); w.gioData = null; await loadLsh(); go(""); });
  } })));
}
/* the pick list grouped by SKU, each batch on its own line */
function pickList(app, g, edit) {
  app.append(el("h3", { class: "sect", text: t("pickList") + " · " + new Set(g.lines.map(function (l) { return l.code; })).size + " SKU" }));
  var list = el("div", { class: "card wh-list", style: "padding:0" }), codes = [];
  g.lines.forEach(function (l) { if (codes.indexOf(l.code) < 0) codes.push(l.code); });
  codes.forEach(function (code) {
    var s = sku(code), ls = g.lines.filter(function (l) { return l.code === code; }), tot = ls.reduce(function (a, l) { return a + Number(l.qty); }, 0);
    var r = el("div", { class: "wh-line", style: "align-items:flex-start" }, thumb(code),
      el("div", { class: "wh-tx" }, el("b", { text: s.desc || code }), el("span", { class: "small muted", text: code + " · " + fmtCtn(code, tot) }),
        el("div", { class: "gio-batches" }, ls.map(function (l) {
          var tone = l.short > 0 ? "bad" : l.monthsLeft != null && l.monthsLeft <= 3 ? "warn" : "";
          return el("div", { class: "gio-b " + tone },
            el("b", { text: "EXP " + expTxt(l.batch) }), el("span", { text: fmtCtn(code, Number(l.qty)) + (l.monthsLeft != null ? " · " + lifeTxt(l.monthsLeft) : "") }),
            l.forDoc ? el("span", { class: "small", text: t("forInv", { d: l.forDoc }) }) : null,
            l.reason ? el("span", { class: "small", text: t("bc_" + l.reason) }) : null,
            l.short > 0 ? el("span", { class: "small", text: t("shortBy", { n: fmtCtn(code, Number(l.short)) }) }) : null);
        }))),
      edit ? el("button", { class: "btn", style: "min-height:36px;padding:4px 10px;flex:none", text: t("change"), onclick: function () { batchSheet(g, code); } }) : null);
    list.append(r);
  });
  app.append(list);
}
function invList(app, g, edit) {
  app.append(el("h3", { class: "sect", text: t("invoices") + " · " + g.invoices.length }));
  var list = el("div", { class: "card wh-list", style: "padding:0" });
  g.invoices.forEach(function (i) {
    var c = ctnSum(i.lines.map(function (l) { return { code: l.code, qty: Number(l.qty) }; }));
    var st = g.status === "back" ? el("span", { class: "wh-due " + (i.status === "delivered" ? "" : "bad"), text: t("res_" + i.status) }) : el("span", { class: "wh-due", text: r1(c) + " " + t("ctn") });
    list.append(el("div", { class: "wh-line" }, el("div", { class: "wh-tx" }, el("b", { text: i.cust || i.custCode }), el("span", { class: "small muted", text: i.doc + " · " + i.lines.length + " SKU" + (i.reason ? " · " + t("r_" + i.reason) : "") })), st,
      edit && g.invoices.length > 1 ? el("button", { class: "iconbtn", "aria-label": t("removeInv"), onclick: function () {
        confirmBox(t("removeInv"), t("removeInvSub", { d: i.doc }), t("removeInv"), async function () { await call(function () { return rpc("lsh_gio_edit", { p_token: S.wh.token, p_gio: g.id, p_add: [], p_remove: [i.doc] }); }); await loadLsh(); await loadGio(); });
      } }, svg(ICON.close, 18)) : null));
  });
  app.append(list);
  if (edit) app.append(el("button", { class: "btn block", style: "margin-top:8px", text: "+ " + t("addInv"), onclick: function () { addInvSheet(g); } }));
}
async function addInvSheet(g) {
  var D; try { D = await rpc("lsh_sales", { p_token: S.wh.token }); } catch (e) { msg(t("cantLoad"), errText(e)); return; }
  var sel = {};
  openModal(function (sh) {
    var list = el("div", { class: "wh-results" });
    (D.waiting || []).forEach(function (x) {
      list.append(el("label", { class: "wh-line" }, el("input", { type: "checkbox", class: "wh-chk", onchange: function (e) { if (e.target.checked) sel[x.doc] = 1; else delete sel[x.doc]; } }),
        el("div", { class: "wh-tx" }, el("b", { text: x.cust || x.custCode }), el("span", { class: "small muted", text: x.doc + " · " + r1(Number(x.ctn) || 0) + " " + t("ctn") }))));
    });
    if (!(D.waiting || []).length) list.append(el("p", { class: "muted", text: t("noWaiting") }));
    sh.append(el("h3", { text: t("addInv") }), list, el("div", { class: "row", style: "margin-top:12px" }, el("button", { class: "btn", style: "flex:1", text: t("cancel"), onclick: closeModal }),
      el("button", { class: "btn primary", style: "flex:2", text: t("add"), onclick: async function () {
        var docs = Object.keys(sel); if (!docs.length) return closeModal();
        closeModal(); await call(function () { return rpc("lsh_gio_edit", { p_token: S.wh.token, p_gio: g.id, p_add: docs, p_remove: [] }); }); await loadLsh(); await loadGio();
      } })));
  });
}
/* change the batch of a SKU: whole line or one invoice; pick a batch in stock; say why */
function batchSheet(g, code) {
  var s = sku(code), invs = g.invoices.filter(function (i) { return i.lines.some(function (l) { return l.code === code; }); });
  var avail = (g.batches && g.batches[code]) || [], v = { doc: "", batch: null, reason: "" };
  openModal(function (sh) {
    var body = el("div");
    function draw() {
      body.innerHTML = "";
      if (invs.length > 1) {
        body.append(el("h4", { class: "sect", style: "margin:10px 0 6px", text: t("forWhich") }));
        var seg = el("div", { class: "wh-results", style: "max-height:none" });
        [{ doc: "", cust: t("wholeLine"), q: invs.reduce(function (a, i) { return a + Number(i.lines.find(function (l) { return l.code === code; }).qty); }, 0) }].concat(invs.map(function (i) { return { doc: i.doc, cust: i.cust || i.custCode, q: Number(i.lines.find(function (l) { return l.code === code; }).qty) }; })).forEach(function (o) {
          seg.append(el("button", { class: "wh-line" + (v.doc === o.doc ? " sel" : ""), "aria-pressed": String(v.doc === o.doc), onclick: function () { v.doc = o.doc; draw(); } },
            el("span", { class: "gio-radio" + (v.doc === o.doc ? " on" : "") }), el("div", { class: "wh-tx" }, el("b", { text: o.cust }), el("span", { class: "small muted", text: (o.doc ? o.doc + " · " : "") + fmtCtn(code, o.q) }))));
        });
        body.append(seg);
      }
      body.append(el("h4", { class: "sect", style: "margin:10px 0 6px", text: t("pickBatch") }));
      var bl = el("div", { class: "wh-results", style: "max-height:none" });
      bl.append(el("button", { class: "wh-line" + (v.batch === "" ? " sel" : ""), onclick: function () { v.batch = ""; draw(); } }, el("span", { class: "gio-radio" + (v.batch === "" ? " on" : "") }),
        el("div", { class: "wh-tx" }, el("b", { text: t("backFefo") }), el("span", { class: "small muted", text: t("backFefoSub") }))));
      avail.forEach(function (b) {
        bl.append(el("button", { class: "wh-line" + (v.batch === b.batch ? " sel" : ""), onclick: function () { v.batch = b.batch; draw(); } }, el("span", { class: "gio-radio" + (v.batch === b.batch ? " on" : "") }),
          el("div", { class: "wh-tx" }, el("b", { text: "EXP " + expTxt(b.batch) }), el("span", { class: "small muted", text: lifeTxt(b.monthsLeft) })), el("span", { class: "wh-due", text: fmtCtn(code, Number(b.qty)) + " " + t("free") })));
      });
      if (!avail.length) bl.append(el("p", { class: "muted small", style: "padding:8px 14px", text: t("noOtherBatch") }));
      body.append(bl);
      if (v.batch) {
        body.append(el("h4", { class: "sect", style: "margin:10px 0 6px", text: t("whyBatch") }));
        var rg = el("div", { class: "wh-reasons" });
        ["store", "reach", "damaged", "other"].forEach(function (r) { rg.append(el("button", { class: "big" + (v.reason === r ? " on" : ""), "aria-pressed": String(v.reason === r), text: t("bc_" + r), onclick: function () { v.reason = r; draw(); } })); });
        body.append(rg);
      }
      ok.disabled = v.batch == null || (v.batch !== "" && !v.reason);
    }
    var ok = el("button", { class: "btn primary", style: "flex:2", text: t("save"), onclick: async function () {
      closeModal();
      await call(function () { return rpc("lsh_gio_batch", { p_token: S.wh.token, p_gio: g.id, p_code: code, p_doc: v.doc, p_batch: v.batch === "" ? null : v.batch, p_reason: v.batch === "" ? null : v.reason }); });
      await loadGio();
    } });
    sh.append(el("div", { class: "wh-skuhead" }, thumb(code, "wh-th big"), el("div", {}, el("b", { text: s.desc || code }), el("div", { class: "small muted", text: code }))), body,
      el("div", { class: "row", style: "margin-top:12px" }, el("button", { class: "btn", style: "flex:1", text: t("cancel"), onclick: closeModal }), ok));
    draw();
  });
}

/* ---------- lorry back: the itinerary result ---------- */
function gioBack(app, g) {
  var w = S.wh, key = "mw-back-" + g.id, R = w.back && w.back.id === g.id ? w.back : (store(key) || { id: g.id, km0: "", km1: "", res: {} });
  w.back = R;
  function save() { store(key, R); }
  app.append(el("div", { class: "wh-note info", text: t("backNote", { t: hhmm(g.loadedAt) }) }));
  app.append(el("h3", { class: "sect", text: "KM" }));
  function kmBtn(k, label) {
    return el("label", { class: "wh-field", style: "flex:1" }, el("span", { text: label }), el("button", { class: "wh-n", style: "width:100%", text: R[k] === "" ? "—" : String(R[k]), onclick: function () { numPad(label, R[k] === "" ? null : Number(R[k]), function (x) { R[k] = x == null ? "" : Math.round(x); save(); hooks.render(); }); } }));
  }
  app.append(el("div", { class: "row", style: "gap:8px" }, kmBtn("km0", t("kmStart")), kmBtn("km1", t("kmEnd"))));
  app.append(el("h3", { class: "sect", text: t("eachInv") }));
  g.invoices.forEach(function (i) {
    var x = R.res[i.doc] || (R.res[i.doc] = { status: "", reason: "", lines: {} });
    var c = el("div", { class: "card", style: "padding:10px 14px;margin-bottom:8px" }, el("b", { text: i.cust || i.custCode }), el("div", { class: "small muted", text: i.doc }));
    var seg = el("div", { class: "wh-seg three", style: "margin-top:8px" });
    [["delivered", t("res_delivered")], ["failed", t("res_failed")], ["partial", t("res_partial")]].forEach(function (o) {
      seg.append(el("button", { class: x.status === o[0] ? "on" : "", "aria-pressed": String(x.status === o[0]), text: o[1], onclick: function () { x.status = o[0]; save(); hooks.render(); } }));
    });
    c.append(seg);
    if (x.status === "failed" || x.status === "partial") {
      var rg = el("div", { class: "wh-reasons", style: "margin-top:8px" });
      ["outlet_closed", "refused", "wrong_item", "no_time", "other"].forEach(function (r) { rg.append(el("button", { class: "big" + (x.reason === r ? " on" : ""), style: "min-height:44px", text: t("r_" + r), onclick: function () { x.reason = r; save(); hooks.render(); } })); });
      c.append(rg);
    }
    if (x.status === "partial") {
      c.append(el("div", { class: "small muted", style: "margin-top:8px", text: t("whatBack") }));
      i.lines.forEach(function (l) {
        var q = x.lines[l.code] || 0;
        c.append(el("div", { class: "wh-line", style: "padding:6px 0" }, thumb(l.code), el("div", { class: "wh-tx" }, el("b", { text: sku(l.code).desc || l.code }), el("span", { class: "small muted", text: t("maxOut", { n: fmtCtn(l.code, Number(l.qty)) }) })),
          el("button", { class: "wh-qty" + (q ? "" : " zero"), text: q ? fmtCtn(l.code, q) : "0", onclick: function () { qtySheet(l.code, q, Number(l.qty), function (n) { x.lines[l.code] = n; save(); hooks.render(); }); } })));
      });
    }
    app.append(c);
  });
  var missing = g.invoices.filter(function (i) { var x = R.res[i.doc]; return !x.status || (x.status !== "delivered" && !x.reason) || (x.status === "partial" && !Object.keys(x.lines).some(function (k) { return x.lines[k] > 0; })); }).length;
  app.append(el("div", { class: "wh-sticky" }, el("button", { class: "btn primary block big1", disabled: !!missing, text: missing ? t("nLeft", { n: missing }) : t("saveBack"), onclick: function () {
    var fails = g.invoices.filter(function (i) { return R.res[i.doc].status !== "delivered"; }).length;
    confirmBox(t("saveBack"), t("saveBackSub", { n: g.invoices.length - fails, f: fails }), t("saveBack"), async function () {
      var p = { kmStart: R.km0 === "" ? null : R.km0, kmEnd: R.km1 === "" ? null : R.km1, results: g.invoices.map(function (i) { var x = R.res[i.doc];
        return { doc: i.doc, status: x.status, reason: x.reason || null, lines: Object.keys(x.lines).filter(function (k) { return x.lines[k] > 0; }).map(function (k) { return { code: k, qty: x.lines[k] }; }) }; }) };
      await call(function () { return rpc("lsh_gio_back", { p_token: w.token, p_gio: g.id, p: p }); }, "✓ " + t("saved"));
      store(key, null); w.back = null; await loadLsh(); await loadGio();
    });
  } })), printRow(g));
}

/* ---------- credit notes waiting to be received ---------- */
export function renderReturns(app) {
  var w = S.wh, D = w.sales;
  app.append(backRow(function () { w.sales = null; go(""); }, t("returnsTitle")));
  if (!D) { app.append(el("div", { class: "center muted", text: "…" })); rpc("lsh_sales", { p_token: w.token }).then(function (r) { w.sales = r; hooks.render(); }, function (e) { msg(t("cantLoad"), errText(e)); }); return; }
  app.append(el("div", { class: "wh-note info", text: t("returnsSub") }));
  var list = el("div", { class: "card wh-list", style: "padding:0" });
  if (!(D.returns || []).length) list.append(el("div", { class: "muted", style: "padding:14px", text: t("noReturns") }));
  (D.returns || []).forEach(function (x) {
    list.append(el("button", { class: "wh-line", onclick: function () { w.sales = null; startForm("return", { doc: x.doc, step: "lines", fromCn: true, lines: x.lines.map(function (l) { return { code: l.code, qty: Number(l.qty), area: "bs", batch: "" }; }) }); } },
      el("div", { class: "wh-tx" }, el("b", { text: x.cust || x.custCode }), el("span", { class: "small muted", text: x.doc + " · " + dmy(x.date) + " · " + x.lines.length + " SKU" + (x.reason ? " · " + x.reason : "") })),
      el("span", { class: "wh-due", text: r1(Number(x.ctn) || 0) + " " + t("ctn") }), svg(ICON.next, 16)));
  });
  app.append(list);
}

/* ---------- trips of the last 7 days ---------- */
export function renderTrips(app) {
  var L = S.wh.lsh, done = (L.gios || []).filter(function (g) { return g.status === "back"; });
  app.append(backRow(function () { go(""); }, t("tripsDone")));
  var list = el("div", { class: "card wh-list", style: "padding:0" });
  done.forEach(function (g) {
    list.append(el("button", { class: "wh-line", onclick: function () { S.wh.gio = g.id; S.wh.gioData = null; go("gio"); } },
      el("div", { class: "wh-tx" }, el("b", { text: g.docNo + " · " + g.vehicle }), el("span", { class: "small muted", text: dmy(g.day) + " · " + g.driver + " · " + t("nInv", { n: g.invoices }) })),
      el("span", { class: "wh-due " + (g.failed ? "bad" : ""), text: g.failed ? t("nFailed", { n: g.failed }) : "100%" }), svg(ICON.next, 16)));
  });
  app.append(list);
}

/* ---------- batch (expiry month) for goods in and returns ---------- */
export function batchPick(code, start, onOk) {
  openModal(function (sh) {
    var now = new Date(), m = el("input", { type: "month", value: start || "", min: (now.getFullYear() - 1) + "-01", style: "font-size:18px" }), err = el("div", { class: "wh-pinerr", role: "alert" });
    var quick = el("div", { class: "row", style: "gap:6px;flex-wrap:wrap;margin-top:8px" });
    for (var i = 3; i <= 12; i += 3) { (function (k) { var d = new Date(now.getFullYear(), now.getMonth() + k, 1), v = d.getFullYear() + "-" + String(d.getMonth() + 1).padStart(2, "0"); quick.append(el("button", { class: "btn", style: "min-height:34px;padding:4px 10px", text: expTxt(v), onclick: function () { m.value = v; } })); })(i); }
    sh.append(el("h3", { text: t("expMonth") }), el("div", { class: "small muted", style: "margin-bottom:8px", text: (sku(code).desc || code) + " · " + t("expHow") }),
      el("label", { class: "wh-field" }, el("span", { text: t("expMonth") }), m), quick, err,
      el("div", { class: "row", style: "margin-top:12px" }, el("button", { class: "btn", style: "flex:1", text: t("cancel"), onclick: closeModal }),
        el("button", { class: "btn primary", style: "flex:2", text: "OK", onclick: function () { if (!/^\d{4}-\d{2}$/.test(m.value)) { err.textContent = t("expMonth"); return; } closeModal(); onOk(m.value); } })));
  });
}
export { expTxt };

/* ---------- printing: GIO (A4 portrait) and IR (A4 landscape), formal style ---------- */
function esc(s) { return String(s == null ? "" : s).replace(/[&<>"]/g, function (c) { return { "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;" }[c]; }); }
export function printDocs(g) {
  PS = g.skus || {};
  var logo = new URL("assets/logo.png", location.href).href, br = String(g.branch || "").replace(/^NDD\s+/i, "").toUpperCase();
  var now = new Date().toLocaleString("en-GB", { day: "2-digit", month: "2-digit", year: "numeric", hour: "2-digit", minute: "2-digit", timeZone: "Asia/Kuala_Lumpur" }).replace(",", "");
  var outlets = {}; g.invoices.forEach(function (i) { outlets[i.custCode || i.doc] = 1; });
  function head(title, extra) {
    return '<div class="lh"><div class="lhl"><img src="' + logo + '" alt="Nabati"><div><div class="co">NABATI FOOD MALAYSIA SDN BHD</div><div class="sub">Logistics · ' + esc(g.branch) + '</div></div></div>' +
      '<div class="lhr"><div class="ttl">' + title + '</div><table class="meta">' + [["DOC NO", g.docNo], ["DATE", dmy(g.day)]].concat(extra).map(function (r) { return "<tr><th>" + r[0] + "</th><td>" + esc(r[1]) + "</td></tr>"; }).join("") + "</table></div></div>";
  }
  function info(pairs, cols) { var o = ""; for (var i = 0; i < pairs.length; i += cols) o += "<tr>" + pairs.slice(i, i + cols).map(function (p) { return "<th>" + p[0] + "</th><td>" + esc(p[1]) + "</td>"; }).join("") + "</tr>"; return '<table class="info">' + o + "</table>"; }
  function sigs(items) { return '<table class="sig"><tr>' + items.map(function (x) { return "<th>" + x[0] + "</th>"; }).join("") + "</tr><tr>" + items.map(function () { return '<td class="box"></td>'; }).join("") + "</tr><tr>" + items.map(function (x) { return "<td>" + x[1] + "<br>Name:<br>Date:</td>"; }).join("") + "</tr></table>"; }
  var rows = "", T = [0, 0, 0], codes = [];
  g.lines.forEach(function (l) { if (codes.indexOf(l.code) < 0) codes.push(l.code); });
  var n = 0;
  codes.forEach(function (code) {
    g.lines.filter(function (l) { return l.code === code; }).forEach(function (l) {
      var u = split(code, Number(l.qty)); T[0] += u[0]; T[1] += u[1]; T[2] += u[2]; n++;
      var inv = l.forDoc ? g.invoices.find(function (i) { return i.doc === l.forDoc; }) : null;
      var rmk = l.reason ? t("bc_" + l.reason) + (inv ? ": " + (inv.cust || "") + " INV " + l.forDoc : "") : l.forDoc ? "INV " + l.forDoc : "";
      rows += "<tr><td class=c>" + n + "</td><td>" + esc(code) + "</td><td>" + esc((sku(code).desc || "").toUpperCase()) + '</td><td class="c b">' + expTxt(l.batch) + "</td><td class=c>" +
        (l.monthsLeft == null ? "" : l.monthsLeft + " mo" + (l.monthsLeft <= 3 ? " *" : "")) + "</td><td class=c>" + (u[0] || "") + "</td><td class=c>" + (u[1] || "") + "</td><td class=c>" + (u[2] || "") + '</td><td class="sm">' + esc(rmk) + "</td><td></td></tr>";
    });
  });
  var gio = '<section class="pg p">' + head("GOODS ISSUE ORDER (GIO)", [["TRIP", g.docNo.split("/").pop()]]) +
    info([["BRANCH", br], ["WAREHOUSE", String(g.branch || "").toUpperCase()], ["VEHICLE NO", g.vehicle + (g.lorryType ? " (" + g.lorryType + ")" : "")], ["DRIVER", g.driver], ["HELPER", g.helper || "-"], ["INVOICES / OUTLETS", g.invoices.length + " / " + Object.keys(outlets).length]], 3) +
    '<table class="ln"><tr><th style="width:20px">NO</th><th style="width:52px">CODE</th><th class=l>ITEM</th><th style="width:56px">BATCH (EXP)</th><th style="width:44px">SHELF LIFE LEFT</th><th style="width:34px">CTN</th><th style="width:34px">BOX</th><th style="width:34px">PCS</th><th style="width:110px">REMARKS</th><th style="width:34px">CHECK</th></tr>' + rows +
    '<tr class="tot"><td colspan=5 class=r>GRAND TOTAL (' + n + " LINES)</td><td class=c>" + T[0] + "</td><td class=c>" + T[1] + "</td><td class=c>" + T[2] + "</td><td colspan=2></td></tr></table>" +
    '<div class="nt">Batch = expiry month, issued FEFO (earliest expiry first) unless stated in Remarks. * Shelf life 3 months or less. Pick the batch printed on each line.</div>' +
    sigs([["PREPARED BY", "Logistic Officer"], ["RECEIVED BY", "Driver / Del. Assistance"], ["RETURN RECEIVED BY", "Logistic Officer"]]) +
    '<div class="ft"><span>Printed from MY Warehouse · ' + now + "</span><span>" + esc(g.docNo) + "</span></div></section>";
  var irr = "", IT = [0, 0, 0], und = 0;
  g.invoices.forEach(function (i, k) {
    var c = [0, 0, 0]; i.lines.forEach(function (l) { var u = split(l.code, Number(l.qty)); c[0] += u[0]; c[1] += u[1]; c[2] += u[2]; });
    IT[0] += c[0]; IT[1] += c[1]; IT[2] += c[2];
    var fl = i.status === "failed"; if (fl) und++;
    irr += "<tr><td class=c>" + (k + 1) + "</td><td>" + esc(i.custCode) + "</td><td>" + esc((i.cust || "").toUpperCase()) + "</td><td class=c>" + (c[0] || "") + "</td><td class=c>" + (c[1] || "") + "</td><td class=c>" + (c[2] || "") +
      "</td><td></td><td></td><td class=c>" + esc(i.doc) + "</td><td class=c>" + (i.status === "partial" ? "✓" : "") + "</td><td></td><td></td><td class=\"c b\">" + (fl ? esc(i.doc) : "") + "</td></tr>";
  });
  var back = g.status === "back", km = back && g.kmEnd != null && g.kmStart != null ? g.kmEnd - g.kmStart : "";
  var score = '<table class="sc"><tr><th>TOTAL INVOICE</th><td>' + g.invoices.length + "</td></tr><tr><th>UNDELIVERED</th><td>" + (back ? und : "") + "</td></tr><tr><th>SUCCESSFUL RATE</th><td><b>" + (back ? Math.round((g.invoices.length - und) / g.invoices.length * 100) + "%" : "") + "</b></td></tr></table>";
  var ir = '<section class="pg l">' + head("ITINERARY REPORT (IR)", [["GIO REF", g.docNo]]) +
    info([["BRANCH", br], ["VEHICLE NO", g.vehicle], ["DRIVER", g.driver], ["HELPER", g.helper || "-"], ["KM START", back && g.kmStart != null ? g.kmStart : ""], ["KM END", back && g.kmEnd != null ? g.kmEnd : ""], ["TOTAL KM", km], ["TRIP", g.docNo.split("/").pop()]], 4) +
    '<table class="ln"><tr><th rowspan=2 style="width:20px">NO</th><th rowspan=2 style="width:64px">CODE</th><th rowspan=2 class=l>CUSTOMER NAME</th><th colspan=3>QTY</th><th colspan=2>DELIVERY</th><th rowspan=2 style="width:74px">INVOICE NO</th><th colspan=3>RETURN</th><th rowspan=2 style="width:76px">UNDELIVERED INVOICE</th></tr>' +
    '<tr><th style="width:30px">CTN</th><th style="width:30px">BOX</th><th style="width:30px">PCS</th><th style="width:50px">TIME IN</th><th style="width:50px">TIME OUT</th><th style="width:30px">CTN</th><th style="width:30px">BOX</th><th style="width:30px">PCS</th></tr>' + irr +
    '<tr class="tot"><td colspan=3 class=r>GRAND TOTAL</td><td class=c>' + IT[0] + "</td><td class=c>" + IT[1] + "</td><td class=c>" + IT[2] + "</td><td colspan=7></td></tr></table>" +
    '<div style="display:flex;gap:16px;align-items:flex-start"><div style="flex:1">' + sigs([["PREPARED BY", "Logistic Officer"], ["ACKNOWLEDGE BY", "Driver / Del. Assistance"]]) + '</div><div style="margin-top:14px">' + score + "</div></div>" +
    '<div class="ft"><span>Printed from MY Warehouse · ' + now + "</span><span>" + esc(g.docNo) + "</span></div></section>";
  var css = "@page p{size:A4 portrait;margin:12mm}@page l{size:A4 landscape;margin:10mm}" +
    "#pd{position:fixed;inset:0;z-index:9999;overflow:auto;background:#ddd;padding:12px;font:9.5px/1.3 Arial,Helvetica,sans-serif;color:#111;text-align:left}#pd *{box-sizing:border-box}" +
    "#pd .pg{display:flex;flex-direction:column;background:#fff;margin:0 auto 16px;padding:32px 36px;box-shadow:0 1px 4px rgba(0,0,0,.2)}#pd .pg.p{width:794px;min-height:1123px}#pd .pg.l{width:1123px;min-height:794px}" +
    "#pd .bar{position:sticky;top:0;display:flex;gap:8px;justify-content:center;margin-bottom:12px;z-index:1}#pd .bar button{font:700 15px Arial;padding:10px 22px;border:0;border-radius:8px;background:#C8102E;color:#fff}#pd .bar button.x{background:#fff;color:#111;border:1px solid #999}" +
    "@media print{html,body{background:#fff!important}body>*:not(#pd){display:none!important}#pd{position:static;overflow:visible;background:#fff;padding:0}#pd .bar{display:none}#pd .pg{box-shadow:none;margin:0;padding:0;width:auto!important;min-height:0!important;page-break-after:always}#pd .pg.p{page:p}#pd .pg.l{page:l}#pd .pg:last-child{page-break-after:auto}}" +
    "#pd .lh{display:flex;justify-content:space-between;align-items:flex-start;padding-bottom:10px;border-bottom:2px solid #C8102E}#pd .lhl{display:flex;align-items:center;gap:14px}#pd .lhl img{height:46px;width:auto}#pd .co{font-size:13px;font-weight:800}#pd .sub{font-size:9.5px;color:#555}" +
    "#pd .lhr{text-align:right}#pd .ttl{font-size:17px;font-weight:800;letter-spacing:.04em;margin-bottom:6px}#pd table{border-collapse:collapse}#pd th,#pd td{border:1px solid #111;color:#111}" +
    "#pd .meta{margin-left:auto;font-size:10px}#pd .meta th{background:#EDEDED;padding:3px 8px;text-align:left;width:80px}#pd .meta td{padding:3px 8px;font-weight:700;text-align:left}" +
    "#pd .info{width:100%;font-size:10px;margin:12px 0}#pd .info th{background:#EDEDED;padding:4px 8px;text-align:left;white-space:nowrap;width:1%}#pd .info td{padding:4px 8px}" +
    "#pd .ln{width:100%;font-size:9.5px}#pd .ln th{background:#EDEDED;font-size:9px;padding:4px;text-align:center}#pd .ln th.l{text-align:left}#pd .ln td{padding:2px 5px}#pd .ln tr{page-break-inside:avoid}" +
    "#pd .c{text-align:center}#pd .r{text-align:right}#pd .b{font-weight:700}#pd .sm{font-size:8.5px}#pd .tot td{font-weight:800;border-top:3px double #111;padding:4px 6px}" +
    "#pd .nt{font-size:8.5px;color:#555;margin-top:5px}#pd .sig{width:100%;font-size:9.5px;margin-top:14px}#pd .sig th{background:#EDEDED;padding:4px 8px;text-align:left}#pd .sig td{padding:3px 8px}#pd .sig td.box{height:46px}" +
    "#pd .sc{font-size:10px;width:230px}#pd .sc th{background:#EDEDED;padding:4px 8px;text-align:left}#pd .sc td{padding:4px 8px;text-align:right}#pd .ft{margin-top:auto;padding-top:8px;display:flex;justify-content:space-between;font-size:8.5px;color:#555}";
  /* shown over the app and printed with the app's own print: works the same in the browser and the installed app */
  var old = document.getElementById("pd"); if (old) old.remove();
  var box = document.createElement("div"); box.id = "pd";
  box.innerHTML = "<style>" + css + '</style><div class="bar"><button type="button" class="go">' + esc(t("print")) + '</button><button type="button" class="x">' + esc(t("close")) + "</button></div>" + gio + ir;
  document.body.appendChild(box);
  box.querySelector(".go").onclick = function () { window.print(); };
  box.querySelector(".x").onclick = function () { box.remove(); };
  var img = box.querySelector("img");
  function auto() { setTimeout(function () { window.print(); }, 250); }
  if (img.complete) auto(); else { img.onload = auto; img.onerror = auto; }
}
