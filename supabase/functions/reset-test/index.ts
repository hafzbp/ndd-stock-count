// Edge function "reset-test": "Reset test data" in the TEST environment (app opened with ?env=test).
// Anyone signed in to the test env (warehouse or HQ test account) can put the dummy data back to its start,
// moved so its last day is today (test_private.seed_restore, tools/test-env/reset.sql). Touches the test schema only.
// Runs on a direct database connection because a reset takes longer than the API's per-call limit.
// Deployed with verify_jwt = false (the test token check below is the gate). Delete it with the test environment.
import postgres from "npm:postgres@3";

const cors = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const json = (b: unknown, status = 200) => new Response(JSON.stringify(b), { status, headers: { ...cors, "Content-Type": "application/json" } });

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  if (req.method !== "POST") return json({ error: "POST only" }, 405);
  const sql = postgres(Deno.env.get("SUPABASE_DB_URL")!, { prepare: false, max: 1 });
  try {
    const body = await req.json().catch(() => ({}));
    const token = String(body.token || "");
    const [t] = await sql`select 1 as ok from test.tokens where token = ${token} and expires_at > now()`;
    if (!t) return json({ error: "AUTH: sign in to the test environment first" }, 403);
    const [r] = await sql`select test_private.seed_restore() as r`;
    return json(r.r);
  } catch (e) {
    return json({ error: String((e as Error).message || e) }, 400);
  } finally {
    await sql.end({ timeout: 5 });
  }
});
