/* My Warehouse for the people of an NDD: one login page for everyone (username + 6-digit PIN; HQ uses email +
   password on the same page). Today shows only the tasks of their roles; Stock is LSH; Count is the daily count.
   Done (or 5 minutes without use) logs out; the phone remembers the last username so only the PIN is needed. */
import { S, hooks, saveTokens, flush, store, backup, cur } from "./state.js";
import { rpc } from "./api.js";
import { el, msg, toast, errText, closeModal } from "./ui.js";
import { loadMaster, loadBranch, renderCount, svg, ICON } from "./count.js";
import { renderSup } from "./sup.js";
import { t } from "./i18n.js";
import { APP_VERSION } from "./config.js";
import { renderStock, loadLsh } from "./lsh.js";

var IDLE_MS = 5 * 60 * 1000, PIN_N = 6;
export var WH_ICON = {
  box: '<path d="M21 8l-9-5-9 5v8l9 5 9-5zM3 8l9 5 9-5M12 13v8"/>',
  count: '<path d="M9 11l3 3 8-8M20 12v7a2 2 0 0 1-2 2H6a2 2 0 0 1-2-2V5a2 2 0 0 1 2-2h9"/>',
  home: '<path d="M3 11l9-7 9 7v9a1 1 0 0 1-1 1h-5v-6h-6v6H4a1 1 0 0 1-1-1z"/>',
  truck: '<path d="M1 3h15v13H1zM16 8h4l3 3v5h-7"/><circle cx="5.5" cy="18.5" r="2.5"/><circle cx="18.5" cy="18.5" r="2.5"/>',
  alert: '<path d="M12 8v5M12 16.5h.01"/><circle cx="12" cy="12" r="9"/>',
  lock: '<rect x="5" y="11" width="14" height="10" rx="2"/><path d="M8 11V7a4 4 0 0 1 8 0v4"/>',
  check: '<path d="M5 12.5l4.5 4.5L19 7.5"/>',
  undo: '<path d="M9 14L4 9l5-5"/><path d="M4 9h10.5a5.5 5.5 0 0 1 0 11H11"/>',
  user: '<circle cx="12" cy="8" r="4"/><path d="M4 21a8 8 0 0 1 16 0"/>'
};

/* signed in (or choosing a first PIN, or counting a stock take opened by a staff member) */
export function whIn() { return !!(S.wh && (S.wh.person || S.wh.joined)); }
export function whMode() { return !!(S.wh && (whIn() || S.wh.pin)) && !(S.admin && S.admin.token); }
export function has(r) { var p = S.wh && S.wh.person; return !!p && (p.roles || []).some(function (x) { return r.indexOf(x) >= 0; }); }

export function initWH() {
  S.wh = { tab: "today", view: "", lang: store("mw-lang") || "en", user: store("mw-user") || null, login: {} };
  store("mw-device", null);   /* the device set-up of 2.18.0 is retired */
  var s = store("mw-sess");
  if (s && s.token && s.branch && s.person && Date.now() - (s.at || 0) < IDLE_MS) {
    S.wh.person = s.person; S.wh.token = s.token; S.wh.branch = s.branch; S.wh.lang = s.person.lang || S.wh.lang; S.wh.lastAct = s.at; S.wh.tab = s.tab || "today";
    S.tokens[s.branch] = s.token; if (has(["sup", "om"])) S.sup = { token: s.token, branch: s.branch, wh: true };
  } else if (s) { store("mw-sess", null); if (s.branch && S.tokens[s.branch] === s.token) { delete S.tokens[s.branch]; saveTokens(); } }
  ["pointerdown", "keydown"].forEach(function (ev) { document.addEventListener(ev, touchAct, true); });
  setInterval(function () { if (S.wh && S.wh.person && Date.now() - (S.wh.lastAct || 0) > IDLE_MS) signOut("idle"); }, 15000);
}
function touchAct() { if (!S.wh || !S.wh.person) return; S.wh.lastAct = Date.now(); saveSess(); }
function saveSess() { if (S.wh.person) store("mw-sess", { token: S.wh.token, person: S.wh.person, branch: S.wh.branch, at: S.wh.lastAct || Date.now(), tab: S.wh.tab }); else store("mw-sess", null); }

/* end the person's session without drawing (used by sign-out and by opening a stock take for helpers) */
async function endPerson() {
  var w = S.wh, tok = w.token;
  try { await flush(); } catch (e) { }
  if (S.tokens[w.branch] === tok) { delete S.tokens[w.branch]; saveTokens(); }
  if (S.sup && S.sup.wh) S.sup = null;
  S.mine.active = null; S.start = null; S.step = ""; backup();
  w.person = null; w.token = null; w.lsh = null; w.me = null; w.tab = "today"; w.view = ""; w.pin = null; saveSess();
  if (tok) rpc("logout", { p_token: tok }).catch(function () { });
}
export async function signOut(why) {
  var w = S.wh; if (!w) return;
  if (w.joined) {
    var jt = w.joinTok; w.joined = false; w.joinTok = null;
    try { await flush(); } catch (e) { }
    if (S.tokens[w.branch] === jt) { delete S.tokens[w.branch]; saveTokens(); }
    S.mine.active = null; S.start = { step: "code" }; S.step = ""; backup();
    if (jt) rpc("logout", { p_token: jt }).catch(function () { });
    hooks.render(); return;
  }
  if (!w.person && !w.pin) return;
  if (w.pin && w.pin.token) rpc("logout", { p_token: w.pin.token }).catch(function () { });
  await endPerson();
  S.start = { step: "code" }; S.plantPad = false; w.login = {};
  closeModal(); document.body.classList.remove("noscroll");
  var x = document.getElementById("skuv"); if (x) x.remove();
  hooks.render(); window.scrollTo(0, 0);
  if (why === "idle") toast(t("signedOutIdle"));
}

function hhmm(ts) { return ts ? new Date(ts).toLocaleTimeString("en-GB", { hour: "2-digit", minute: "2-digit", timeZone: "Asia/Kuala_Lumpur" }) : ""; }
function initials(n) { return String(n || "?").split(/\s+/).map(function (x) { return x[0]; }).join("").slice(0, 2).toUpperCase(); }

/* ---------- header tabs (app.js draws them) ---------- */
export function whTabs() {
  if (!S.wh || !S.wh.person) return [];
  var out = [["today", t("today"), WH_ICON.home]];
  if (has(["lo", "om"])) out.push(["stock", t("stock"), WH_ICON.box]);
  if (has(["admin", "sup", "om"])) out.push(["count", t("count"), WH_ICON.count]);
  return out;
}
export function whSub() {
  var w = S.wh; if (!w) return "";
  if (w.person) return w.branch + " · " + w.person.name;
  if (w.joined) return w.branch + " · " + t("joinTake");
  return w.branch || "";
}
export function whGo(tab) { S.wh.tab = tab; S.wh.view = ""; S.wh.lsh = null; saveSess(); if (tab === "count") prepCount(); hooks.render(); window.scrollTo(0, 0); }
hooks.whHome = function () { whGo("today"); };
hooks.whSignOut = function () { signOut(); };

/* ---------- render ---------- */
export function renderWH(app) {
  var w = S.wh;
  if (w.joined) { renderCount(app); return; }
  if (!w.person) { if (w.pin) renderPin(app); return; }
  if (w.denied) { renderDenied(app); return; }
  if (w.tab === "stock" && has(["lo", "om"])) { renderStock(app); return; }
  if (w.tab === "count" && has(["admin", "sup", "om"])) {
    if (w.view === "sup" && S.sup) { app.append(backRow(function () { w.view = ""; hooks.render(); })); renderSup(app); return; }
    renderCount(app);
    if (S.sup && !cur()) app.append(el("p", { class: "center", style: "margin-top:16px" }, el("button", { class: "link strong", text: "Supervisor: today's list, add a SKU or skip the day", onclick: function () { w.view = "sup"; S.supDay = null; hooks.render(); } })));
    return;
  }
  renderToday(app);
}
export function backRow(fn, label) { return el("div", { class: "rhead" }, el("button", { class: "iconbtn", "aria-label": t("back"), onclick: fn }, svg(ICON.back, 22)), el("div", { class: "rt", text: label || "" })); }

/* ---------- the first page: log in ---------- */
function langBtn() {
  var w = S.wh;
  return el("button", { class: "btn", style: "min-height:36px;padding:4px 12px", text: t("language"), onclick: function () { w.lang = w.lang === "ms" ? "en" : "ms"; w.langPicked = true; store("mw-lang", w.lang); hooks.render(); } });
}
/* ---------- the first page: what are you working on? then log in for that job ---------- */
export var JOBS = {
  dcc: { roles: ["admin", "sup", "om"], name: "jDcc", who: "jDccWho", ic: "count", tone: "ok", eg: "admin" },
  lsh: { roles: ["lo", "om"], name: "jLsh", who: "jLshWho", ic: "box", tone: "info", eg: "lo" },
  take: { roles: ["admin", "sup", "om"], name: "jTake", who: "jTakeWho", ic: "clip", tone: "mon", eg: "spv" },
  om: { roles: ["om"], name: "jOm", who: "jOmWho", ic: "shield", tone: "ink", eg: "om" }
};
var JOB_IC = { clip: '<rect x="5" y="4" width="14" height="17" rx="2"/><path d="M9 4h6v3H9zM8.5 12h7M8.5 16h5"/>', shield: '<path d="M12 3l7 3v5c0 5-3.5 8.5-7 10-3.5-1.5-7-5-7-10V6z"/><path d="M9 12l2 2 4-4"/>' };
function jobIc(k) { return JOB_IC[JOBS[k].ic] || WH_ICON[JOBS[k].ic]; }
function klNow() { return new Date(Date.now() + 8 * 3600000); }
function loadJobs() {
  var w = S.wh, br = store("mw-branch");
  if (!br || (w.jobs && w.jobs.br === br && Date.now() - w.jobs.at < 60000) || w.jobsLoading) return;
  w.jobsLoading = true;
  rpc("public_jobs", { p_branch: br }).then(function (r) { w.jobs = { br: br, at: Date.now(), d: r }; }, function () { w.jobs = { br: br, at: Date.now(), d: null }; })
    .finally(function () { w.jobsLoading = false; hooks.render(); });
}
/* status line of each job for the warehouse this device last logged in to */
function jobState(k) {
  var j = S.wh.jobs && S.wh.jobs.d; if (!j) return null;
  if (k === "dcc") {
    var d = j.daily || {};
    if (d.status === "open" && d.submitted) return { txt: t("jDone"), tone: "ok" };
    if (d.status === "open") return { due: true, txt: t("byTime", { t: d.countTo }), n: d.counted || 0, m: d.skus || 0, to: d.countTo };
    if (d.status === "none" && !d.wait) return { due: true, txt: t("jReady") };
    if (d.status === "closed") return { txt: t("jClosed"), tone: "" };
    if (d.wait === "stopped") return { txt: t("jStopped"), tone: "" };
    return { txt: t("jWaitMb52"), tone: "" };
  }
  if (k === "take") { var m = j.monthly || {}; return m.status === "open" ? { due: true, txt: t("jOpenNow"), tone: "mon" } : { txt: t("jNotOpen"), tone: "" }; }
  if (k === "lsh") { var l = j.lsh || {}; return !l.enabled ? { txt: t("jLshOff"), tone: "" } : l.closed ? { txt: t("jDayClosed"), tone: "ok" } : { txt: t("closeBy", { t: l.cutoff }), tone: "warn" }; }
  return null;
}
function leftMins(to) { if (!to) return null; var n = klNow(), p = to.split(":"); return Number(p[0]) * 60 + Number(p[1]) - (n.getUTCHours() * 60 + n.getUTCMinutes()); }

export function renderLogin(app) {
  var w = S.wh, L = w.login || (w.login = {}), u = w.user;
  /* on the login page the HQ way in is its own link, and no stock take name shows before anyone is logged in */
  var lb = document.getElementById("lockBtn"), sb = document.getElementById("sub");
  if (lb && !(S.admin && S.admin.token)) lb.style.display = "none"; if (sb) sb.textContent = "";
  var wrap = el("div", { class: "cstart wh-login" });
  var form = !!(L.job || L.mode === "hq");
  function back() { L.job = ""; L.mode = ""; L.err = ""; L.pw = ""; L.pin = ""; hooks.render(); window.scrollTo(0, 0); }
  var langs = el("div", { class: "wl-lang", role: "group", "aria-label": "Language" }, ["en", "ms"].map(function (lg) {
    return el("button", { type: "button", class: (w.lang || "en") === lg ? "on" : "", "aria-pressed": String((w.lang || "en") === lg), text: lg === "en" ? "EN" : "BM",
      onclick: function () { w.lang = lg; w.langPicked = true; store("mw-lang", lg); hooks.render(); } });
  }));
  var err = el("div", { class: "wh-pinerr", role: "alert", text: L.err || "" });

  if (!form) {
    /* step 1: what are you working on? */
    loadJobs();
    var h = klNow().getUTCHours(), day = klNow().toLocaleDateString(w.lang === "ms" ? "ms-MY" : "en-GB", { weekday: "short", day: "numeric", month: "short", timeZone: "UTC" });
    var jb = S.wh.jobs && S.wh.jobs.d;
    wrap.append(el("div", { class: "wl-head" }, el("span", { class: "wj-greet", text: t(h < 12 ? "gMorning" : h < 18 ? "gAfternoon" : "gEvening") + " · " + day + (jb ? " · " + jb.branch : "") }), langs),
      el("h1", { class: "wj-title", text: t("workingOn") }));
    function pick(k) { return function () { L.job = k; L.err = ""; L.pin = ""; L.pw = ""; hooks.render(); window.scrollTo(0, 0); }; }
    var order = ["dcc", "lsh", "take"], hero = null;
    var sd = jobState("dcc"), st = jobState("take");
    if (sd && sd.due) hero = "dcc"; else if (st && st.due) hero = "take";
    if (hero) {
      var J = JOBS[hero], s0 = jobState(hero) || {}, mins = leftMins(s0.to);
      var hb = el("button", { type: "button", class: "wj-hero " + (hero === "take" ? "mon" : "ok"), onclick: pick(hero) },
        el("span", { class: "wj-hrow" },
          el("span", { class: "wj-hic" }, svg(jobIc(hero), 26)),
          el("span", { class: "wj-htx" }, el("small", { text: t("dueToday") }), el("b", { text: t(J.name) })),
          s0.to ? el("span", { class: "wj-hpill", text: t("byTime", { t: s0.to }) }) : null));
      if (s0.m) hb.append(el("span", { class: "wj-prog" },
        el("span", { class: "wj-prow" }, el("span", { text: t("skusCounted", { n: s0.n, m: s0.m }) }), mins != null ? el("span", { class: "dim", text: mins < 0 ? t("late") : t("timeLeft", { h: Math.floor(mins / 60), m: mins % 60 }) }) : null),
        el("span", { class: "wj-bar" }, el("i", { style: "width:" + Math.max(3, Math.round(100 * s0.n / s0.m)) + "%" }))));
      else hb.append(el("span", { class: "wj-prow", text: s0.txt }));
      hb.append(el("span", { class: "wj-hfoot" }, el("span", { text: t(J.who) }), el("b", { text: t("startArrow") })));
      wrap.append(hb);
    }
    function tile(k, wide) {
      var J = JOBS[k], s1 = jobState(k);
      return el("button", { type: "button", class: "wj-tile" + (wide ? " wide" : ""), onclick: pick(k) },
        el("span", { class: "wj-ic " + J.tone }, svg(jobIc(k), 23)),
        el("span", { class: "wj-tx" }, el("b", { text: t(J.name) }), el("small", { text: t(J.who) })),
        s1 ? el("span", { class: "wj-pill " + (s1.tone || ""), text: s1.txt }) : null,
        wide ? el("span", { class: "wj-go", "aria-hidden": "true", text: "›" }) : null);
    }
    var rest = order.filter(function (k) { return k !== hero; });
    var grid = el("div", { class: "wj-grid" }); rest.forEach(function (k) { grid.append(tile(k)); });
    if (!hero) grid.append(tile("om")); wrap.append(grid);
    if (hero) wrap.append(tile("om", true));
    installCard(wrap);
    wrap.append(el("p", { class: "wj-hq" }, el("span", { text: t("hqTeam") + " " }), el("button", { class: "link strong", text: t("hqLink"), onclick: function () { L.mode = "hq"; L.job = ""; L.err = ""; L.u = ""; hooks.render(); } })));
    /* only while a warehouse still logs in with the plant code */
    if (!(S.cfg && S.cfg.plantLogin === false && (S.cfg.branches || []).length)) wrap.append(el("p", { class: "center small", style: "margin:4px 0 0" }, el("button", { class: "link", text: t("usePlant"), onclick: function () { S.plantPad = true; store("mw-plant", 1); hooks.render(); window.scrollTo(0, 0); } })));
  } else {
    wrap.append(el("div", { class: "wl-head" }, el("div", { style: "flex:1" }, el("button", { class: "link wl-back", text: "‹ " + t("back"), onclick: back })), langs));
    var hq = L.mode === "hq", J2 = JOBS[L.job];
    var chip = hq ? null : el("span", { class: "wj-chip " + J2.tone }, svg(jobIc(L.job), 15), t(J2.name));
    if (!hq && u && !L.other) {
      /* this phone remembers the last person: only the PIN */
      var card = el("div", { class: "card" });
      card.append(el("div", { class: "wh-pinbox", style: "padding:4px 0" }, chip,
        el("span", { class: "wh-av big", style: "margin-top:10px", text: initials(u.name) }), el("h2", { style: "margin:6px 0 2px", text: t("hi", { name: u.name }) }),
        el("div", { class: "small muted", text: u.username + " · " + t("enterPin") })));
      var v = L.pin || "", dots = el("div", { class: "wh-dots", "aria-label": v.length + " of " + PIN_N });
      for (var i = 0; i < PIN_N; i++) dots.append(el("span", { class: i < v.length ? "on" : "" }));
      var pad = el("div", { class: "pad wh-pad" });
      ["1", "2", "3", "4", "5", "6", "7", "8", "9", "", "0", "⌫"].forEach(function (k) {
        if (!k) { pad.append(el("span")); return; }
        pad.append(el("button", { text: k, "aria-label": k === "⌫" ? "Delete" : k, disabled: L.busy, onclick: function () {
          /* one login per PIN: ignore taps while sending, and taps that add no digit */
          if (L.busy) return;
          var x = L.pin || "", added = false; if (k === "⌫") x = x.slice(0, -1); else if (x.length < PIN_N) { x += k; added = true; }
          L.pin = x; L.err = ""; hooks.render();
          if (added && x.length === PIN_N) doLogin(u.username, x);
        } }));
      });
      card.append(dots, err, pad, el("p", { class: "center", style: "margin:14px 0 0" },
        el("button", { class: "link strong", text: t("otherUser", { name: u.name.split(" ")[0] }), onclick: function () { L.other = true; L.pin = ""; L.err = ""; L.u = ""; hooks.render(); } })),
        el("p", { class: "small muted center", style: "margin:8px 0 0", text: t("forgotPin") }));
      wrap.append(card);
    } else {
      var f = el("div", { class: "card" });
      var ui = el("input", { value: L.u || "", placeholder: hq ? t("email") : t("usernameEg").replace("admin.", J2.eg + "."), type: hq ? "email" : "text", autocomplete: hq ? "email" : "username", autocapitalize: "none", autocorrect: "off", spellcheck: "false", "aria-label": hq ? t("email") : t("usernameOnly") });
      var pw = el("input", { type: "password", value: L.pw || "", placeholder: hq ? t("password") : t("pinOrPw"), autocomplete: "current-password", inputmode: hq ? "text" : "numeric", maxlength: hq ? null : String(PIN_N), "aria-label": hq ? t("password") : t("pinOrPw") });
      ui.addEventListener("input", function () { L.u = ui.value; });
      pw.addEventListener("input", function () { L.pw = pw.value; });
      function go() {
        L.u = ui.value.trim(); L.pw = pw.value;
        if (hq) { if (!L.pw) { L.err = t("wrongHq"); hooks.render(); return; } doLogin(L.u, L.pw, true); return; }
        if (!L.u || !L.pw) { L.err = t("wrongLogin"); hooks.render(); return; }
        if (L.u.indexOf("@") >= 0) { L.err = t("emailIsHq"); hooks.render(); return; }
        doLogin(L.u, L.pw);
      }
      [ui, pw].forEach(function (x) { x.addEventListener("keydown", function (e) { if (e.key === "Enter") { if (x === ui) pw.focus(); else go(); } }); });
      f.append(chip, el("h2", { style: "margin:" + (chip ? "10px" : "0") + " 0 2px", text: hq ? "HQ" : t("loginFor") }),
        el("p", { class: "small muted", style: "margin:0 0 12px", text: hq ? t("hqFormSub") : t("forWho", { who: t(J2.who) }) + " " + t("teamFormSub").replace("admin.", J2.eg + ".") }),
        el("label", { class: "wl-lab", text: hq ? t("email") : t("usernameOnly") }), ui, el("div", { style: "height:10px" }),
        el("label", { class: "wl-lab", text: hq ? t("password") : t("pinOrPw") }), pw, err,
        el("button", { class: "btn primary block big1", style: "margin-top:12px", text: L.busy ? "…" : t("login"), disabled: L.busy, onclick: go }),
        el("p", { class: "small muted center", style: "margin:10px 0 0", text: hq ? t("forgotPw") : t("noUser") + " " + t("forgotPin") }));
      if (!hq && u) f.append(el("p", { class: "center", style: "margin:8px 0 0" }, el("button", { class: "link", text: t("back") + ": " + u.name, onclick: function () { L.other = false; L.err = ""; hooks.render(); } })));
      wrap.append(f);
      if (hq && !L.u) { try { var em = localStorage.getItem("mw-hq-email"); if (em) { L.u = em; ui.value = em; } } catch (e) { } }
      setTimeout(function () { if (document.activeElement === document.body || !document.activeElement) (L.u ? pw : ui).focus(); }, 60);
    }
  }
  wrap.append(el("p", { class: "center small muted", style: "margin-top:20px", text: "Version " + APP_VERSION }));
  app.append(wrap);
}
hooks.renderLogin = renderLogin;

async function doLogin(user, pass, hq) {
  var w = S.wh, L = w.login;
  if (L.busy) return;
  L.busy = true; L.err = ""; hooks.render();
  try {
    if (hq || user.indexOf("@") >= 0) {
      var h = await hooks.hqSignIn(user, pass);
      L.busy = false; L.pin = "";
      if (!h.ok) { L.err = h.err; L.pw = ""; hooks.render(); return; }
      w.login = {}; return;
    }
    var r = await rpc("user_login", { p_user: user, p_pin: pass });
    L.busy = false; L.pin = ""; L.pw = "";
    if (!r.ok) {
      L.err = r.plant ? t("plantStill", { b: r.branch }) : r.lockedUntil ? t("locked", { t: hhmm(r.lockedUntil) }) : r.left != null ? t("wrongPin", { n: r.left }) : t("wrongLogin");
      hooks.render(); return;
    }
    w.branch = r.branch;
    var job = L.job || "";
    if (r.mustChange) { w.pin = { step: "new", person: r.person, token: r.token, res: r, v: "", job: job }; w.login = {}; hooks.render(); window.scrollTo(0, 0); return; }
    w.login = {}; startSession(r, job);
  } catch (e) { L.busy = false; L.pin = ""; L.err = e.code === "OFFLINE" ? t("offline") : errText(e); hooks.render(); }
}

/* ---------- first sign-in: choose your own PIN ---------- */
function renderPin(app) {
  var w = S.wh, st = w.pin, p = st.person;
  app.append(backRow(function () { signOut(); }, ""));
  var box = el("div", { class: "wh-pinbox" },
    el("span", { class: "wh-av big", text: initials(p.name) }), el("h2", { style: "margin:6px 0 2px", text: st.step === "again" ? t("repeatPin") : t("setPin") }),
    el("div", { class: "small muted", text: p.name + " · " + t("setPinSub", { n: PIN_N }) }));
  var dots = el("div", { class: "wh-dots", "aria-label": st.v.length + " of " + PIN_N });
  for (var i = 0; i < PIN_N; i++) dots.append(el("span", { class: i < st.v.length ? "on" : "" }));
  box.append(dots, el("div", { class: "wh-pinerr", role: "alert", text: st.err || "" }));
  var pad = el("div", { class: "pad wh-pad" });
  ["1", "2", "3", "4", "5", "6", "7", "8", "9", "", "0", "⌫"].forEach(function (k) {
    if (!k) { pad.append(el("span")); return; }
    pad.append(el("button", { text: k, "aria-label": k === "⌫" ? "Delete" : k, disabled: st.busy, onclick: function () {
      if (st.busy) return;
      var added = false;
      if (k === "⌫") st.v = st.v.slice(0, -1); else if (st.v.length < PIN_N) { st.v += k; added = true; }
      st.err = ""; hooks.render();
      if (added && st.v.length === PIN_N) submitPin();
    } }));
  });
  box.append(pad);
  app.append(box);
}
async function submitPin() {
  var st = S.wh.pin;
  if (!st || st.busy) return;
  if (st.step === "new") { st.first = st.v; st.v = ""; st.step = "again"; hooks.render(); return; }
  if (st.v !== st.first) { st.v = ""; st.first = ""; st.step = "new"; st.err = t("pinsDiffer"); hooks.render(); return; }
  try { st.busy = true; hooks.render(); await rpc("person_set_pin", { p_token: st.token, p_pin: st.v }); st.busy = false; startSession(st.res, st.job); }
  catch (e) { st.busy = false; st.v = ""; st.first = ""; st.step = "new"; st.err = e.code === "OFFLINE" ? t("offline") : errText(e); hooks.render(); }
}
async function startSession(r, job) {
  var w = S.wh;
  if (w.langPicked && w.lang !== r.person.lang) { r.person.lang = w.lang; rpc("person_set_lang", { p_token: r.token, p_lang: w.lang }).catch(function () { }); }
  w.langPicked = false;
  w.pin = null; w.person = r.person; w.token = r.token; w.branch = r.branch; w.lang = r.person.lang || w.lang; w.lastAct = Date.now(); w.tab = "today"; w.view = ""; w.lsh = null; w.me = null;
  w.user = { username: r.person.username, name: r.person.name }; store("mw-user", w.user); store("mw-lang", w.lang);
  S.tokens[w.branch] = r.token; saveTokens();
  if (has(["sup", "om"])) S.sup = { token: r.token, branch: w.branch, wh: true };
  S.start = null; S.plantPad = false; store("mw-plant", null);
  saveSess(); hooks.render(); window.scrollTo(0, 0);
  loadMaster().catch(function () { });
  loadBranch(w.branch).then(hooks.render, function () { });
  if (has(["lo", "om"])) loadLsh().then(hooks.render, function () { });
  if (S.mine && Object.keys(S.mine.sessions).some(function (k) { return S.mine.sessions[k].dirty; })) flush();
  store("mw-branch", r.branch); w.jobs = null;
  goJob(job);
}
/* straight to the job picked on the first page; a person without that role is told, with the jobs they do have */
function goJob(job) {
  var w = S.wh; w.denied = null;
  if (!job || !JOBS[job]) return;
  if (!has(JOBS[job].roles)) { w.denied = job; hooks.render(); return; }
  if (job === "dcc") whGo("count");
  else if (job === "lsh") whGo("stock");
  else if (job === "take") joinTake();
  else whGo("today");
}
function renderDenied(app) {
  var w = S.wh, p = w.person, J = JOBS[w.denied];
  var mine = Object.keys(JOBS).filter(function (k) { return has(JOBS[k].roles); });
  var box = el("div", { class: "card center", style: "padding:26px 18px" },
    el("div", { class: "gateic", style: "margin:0 auto 10px;background:var(--warnbg);color:var(--warn)" }, "!"),
    el("h2", { style: "margin:0 0 6px", text: t("cantDo", { name: p.name.split(" ")[0], job: t(J.name).toLowerCase() }) }),
    el("p", { class: "muted", style: "margin:0 0 16px", text: t("cantDoSub", { u: p.username, who: t(J.who) }) }));
  mine.forEach(function (k, i) { box.append(el("button", { class: "btn block" + (i === 0 ? " primary" : ""), style: "margin-top:8px", text: t("goToJob", { job: t(JOBS[k].name) }), onclick: function () { goJob(k); } })); });
  box.append(el("button", { class: "btn block", style: "margin-top:8px", text: t("notMe"), onclick: function () { w.denied = null; signOut(); } }));
  app.append(box);
}

/* ---------- "Install on this phone": Android gets the browser's install offer, iPhone the Share → Add to Home Screen hint ---------- */
var instHooked = false;
function installCard(wrap) {
  if (!instHooked) { instHooked = true; window.addEventListener("mw-installable", function () { hooks.render(); }); }
  var standalone = (window.matchMedia && window.matchMedia("(display-mode: standalone)").matches) || window.navigator.standalone === true;
  if (standalone || window.__mwInstalled) return;
  var later = Number(store("mw-inst-later") || 0); if (later && Date.now() - later < 7 * 864e5) return;
  var ua = navigator.userAgent || "", ios = /iPhone|iPad|iPod/.test(ua) || (/Macintosh/.test(ua) && navigator.maxTouchPoints > 1);
  if (!window.__mwInstall && !ios) return;
  var share = el("span", { class: "wi-share", "aria-label": "Share" }, svg('<path d="M12 3v12M8 7l4-4 4 4M5 12v7a2 2 0 002 2h10a2 2 0 002-2v-7"/>', 15));
  var sub = ios ? el("small", {}, t("instIos", { s: "§" }).split("§")[0], share, t("instIos", { s: "§" }).split("§")[1]) : el("small", { text: t("instSub") });
  wrap.append(el("div", { class: "wj-inst" },
    el("img", { src: "assets/icon-app-192.png", alt: "", class: "wi-ic" }),
    el("span", { class: "wi-tx" }, el("b", { text: t("instTitle") }), sub),
    el("span", { class: "wi-act" },
      ios ? null : el("button", { class: "btn primary", text: t("instBtn"), onclick: async function () {
        var p = window.__mwInstall; if (!p) return; p.prompt(); try { await p.userChoice; } catch (e) { } window.__mwInstall = null; hooks.render(); } }),
      el("button", { class: "link", text: t("instLater"), onclick: function () { store("mw-inst-later", String(Date.now())); hooks.render(); } }))));
}

/* ---------- monthly stock take: a staff member opens counting on this phone for the helpers ---------- */
async function loadMe() {
  var w = S.wh;
  try { w.me = await rpc("wh_me", { p_token: w.token }); }
  catch (e) { w.me = { error: true }; if (e.code === "AUTH") { signOut(); return; } }
  hooks.render();
}
async function joinTake() {
  var w = S.wh;
  try {
    var r = await rpc("person_join_take", { p_token: w.token });
    await endPerson();
    w.joined = true; w.joinTok = r.token; w.branch = r.branch; S.tokens[r.branch] = r.token; saveTokens();
    S.take = r.take; S.start = { step: "confirm", branch: r.branch }; S.mine.active = null;
    await loadMaster().catch(function () { }); await loadBranch(r.branch).catch(function () { });
    hooks.render(); window.scrollTo(0, 0);
  } catch (e) { msg(t("joinTake"), errText(e)); w.me = null; hooks.render(); }
}

/* ---------- count: the signed-in person counts; no plant code, no name picking ---------- */
export function prepCount() {
  var w = S.wh, m = cur(), bt = (S.br[w.branch] || {}).take;
  if (bt) S.take = bt;
  if (m && m.branch === w.branch) return;
  S.mine.active = null; S.step = "";
  S.start = { step: "confirm", branch: w.branch, role: "ops", names: [w.person.name] };
}

/* ---------- Today ---------- */
function minsLeft(L) {
  var n = new Date(L.now || Date.now()), kl = new Date(n.getTime() + 8 * 3600000), p = String(L.cutoff || "16:00").split(":");
  return Number(p[0]) * 60 + Number(p[1]) - (kl.getUTCHours() * 60 + kl.getUTCMinutes());
}
function leftTxt(L) { var m = minsLeft(L); if (m < 0) return t("late"); return t("timeLeft", { h: Math.floor(m / 60), m: m % 60 }); }
function task(icBg, icFg, ic, title, right, sub, onclick, rightCls) {
  return el("button", { class: "wh-task", onclick: onclick },
    el("span", { class: "wh-ic", style: "background:" + icBg + ";color:" + icFg }, svg(ic, 22)),
    el("span", { class: "wh-tx" }, el("span", { class: "wh-tl" }, el("b", { text: title }), right ? el("span", { class: "wh-due " + (rightCls || ""), text: right }) : null),
      sub ? el("span", { class: "small muted", text: sub }) : null),
    svg(ICON.next, 18));
}
function renderToday(app) {
  var w = S.wh, L = w.lsh, br = S.br[w.branch] || {}, tk = br.take || S.take || {}, cards = [];
  if (has(["admin", "sup", "om"]) && !w.me && !w.meLoading) { w.meLoading = true; loadMe().finally(function () { w.meLoading = false; }); }
  if (w.me && w.me.stockTake && has(["admin", "sup", "om"])) cards.push(task("var(--infobg)", "var(--info)", WH_ICON.count, t("joinTake"), "", w.me.stockTake.name + " · " + t("joinTakeSub"), joinTake, "info"));
  if (has(["lo", "om"]) && !L && !w.lshLoading) { w.lshLoading = true; loadLsh().then(hooks.render, function () { }).finally(function () { w.lshLoading = false; }); }
  if (has(["admin", "sup", "om"]) && tk.kind === "daily" && tk.status === "open") {
    var m = Object.keys(S.mine.sessions).map(function (k) { return S.mine.sessions[k]; }).filter(function (x) { return x.branch === w.branch; })[0];
    var sub = m && m.status === "submitted" ? "✓" : t("skusToCount", { n: tk.skuCount || 0 });
    if (!(m && m.status === "submitted")) cards.push(task("var(--infobg)", "var(--info)", WH_ICON.count, t("dailyCount"), tk.countTo ? t("byTime", { t: tk.countTo }) : "", sub, function () { whGo("count"); }, "info"));
  }
  if (L && L.enabled) {
    var wn = L.warnings || {};
    if (has(["lo", "om"]) && wn.stgOld) cards.push(task("var(--badbg)", "var(--bad)", WH_ICON.truck, t("stgLate"), "", t("stgLateSub", { n: wn.stgOld }), function () { S.wh.tab = "stock"; S.wh.view = "staging"; hooks.render(); }, "bad"));
    if (has(["lo", "om"]) && wn.failedWaiting) cards.push(task("var(--warnbg)", "var(--warn)", WH_ICON.truck, t("failedWait"), "", t("failedWaitSub", { n: wn.failedWaiting }), function () { S.wh.tab = "stock"; S.wh.view = "staging"; hooks.render(); }, "warn"));
    var pend = (L.pending || []).filter(function (x) { return !x.mine && !x.byOm; });
    if (has(["om"]) && pend.length) cards.push(task("var(--warnbg)", "var(--warn)", WH_ICON.alert, t("toApprove"), "", t("toApproveSub", { n: pend.length }), function () { S.wh.tab = "stock"; S.wh.view = "approve"; hooks.render(); }, "warn"));
    var open = (L.diffs || []).filter(function (d) { return d.status === "open"; });
    if (has(["om"]) && open.length) cards.push(task("var(--warnbg)", "var(--warn)", WH_ICON.alert, t("diffs"), L.cutoff ? t("byTime", { t: L.cutoff }) : "", t("diffsSub", { n: open.length }), function () { S.wh.tab = "stock"; S.wh.view = "diffs"; hooks.render(); }, "warn"));
    if (has(["om"]) && !L.todayClosed) cards.push(task("var(--chip)", "var(--ink)", WH_ICON.lock, t("closeDay"), L.cutoff, leftTxt(L), function () { S.wh.tab = "stock"; S.wh.view = "close"; hooks.render(); }, minsLeft(L) < 0 ? "bad" : minsLeft(L) < 60 ? "warn" : ""));
  }
  app.append(el("div", { class: "wh-hello" }, el("h2", { style: "margin:0", text: cards.length === 1 ? t("oneThing") : cards.length ? t("thingsToday", { n: cards.length }) : t("nothingToday") }),
    cards.length ? el("div", { class: "small muted", text: t("inTimeOrder") }) : null));
  cards.forEach(function (c) { app.append(c); });
  if (has(["lo", "om"]) && L && L.enabled) {
    app.append(el("button", { class: "btn primary block big1", style: "margin-top:6px", onclick: function () { S.wh.tab = "stock"; S.wh.view = "pick"; hooks.render(); } }, svg('<path d="M12 5v14M5 12h14"/>', 20), t("recordMove")));
    if (L.todayClosed) app.append(el("p", { class: "small muted center", text: t("dayClosed", { t: hhmm(L.closedAt) }) + (L.closedBy ? " · " + L.closedBy : "") }));
    var nMoves = (L.entries || []).filter(function (e) { return e.status === "ok"; }).length;
    app.append(el("div", { class: "card", style: "margin-top:14px" }, el("b", { text: t("doneToday") }),
      el("div", { class: "wh-kv" }, el("span", { text: t("movesToday") }), el("b", { text: String(nMoves) }))));
  } else if (has(["lo"]) && L && !L.enabled) app.append(el("div", { class: "card muted", text: t("noLsh") }));
}

