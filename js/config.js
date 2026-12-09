/* Backend address. The publishable key is meant to be public: every table is closed,
   and each server function checks a PIN/password token itself. */
export var SUPABASE_URL = "https://opebjfttlucanxbvpwgs.supabase.co";
export var SUPABASE_KEY = "sb_publishable_qmbwK4pAX8XMcHEU4R-g1w_F5OP7cSq";

/* Local testing only: http://localhost:8787/?api=local points the app at tests/server.mjs */
if (/^(localhost|127\.0\.0\.1)$/.test(location.hostname) && /[?&]api=local/.test(location.search)) {
  SUPABASE_URL = location.origin;
}

/* TEST environment: the same site opened with ?env=test talks to the "test" copy of the database
   (public.test_rpc -> test.*), keeps its own logins on the device, and says TEST on every page. */
export var TEST = /[?&]env=test\b/.test(location.search);
if (TEST) {
  try {
    ["getItem", "setItem", "removeItem"].forEach(function (m) {
      var o = Storage.prototype[m];
      Storage.prototype[m] = function (k) { var a = [].slice.call(arguments); a[0] = "test:" + k; return o.apply(this, a); };
    });
  } catch (e) { }
  try {
    document.documentElement.classList.add("testenv");
    var tb = document.createElement("div"); tb.className = "testbar"; tb.textContent = "TEST ENVIRONMENT · dummy data, not live";
    tb.style.cssText = "background:#b91c1c;color:#fff;text-align:center;font:600 12px/1.5 system-ui,sans-serif;padding:4px 8px;letter-spacing:.02em";
    document.body.prepend(tb);
  } catch (e) { }
}

export var APP_VERSION = "2.27.3";
