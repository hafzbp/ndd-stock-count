// Edge function "photos-test": the "photos" function for the TEST environment (app opened with ?env=test).
// Same rules as "photos", but tables in schema "test" and files under "test/" in the same buckets.
// Kept apart so the live function never changes for testing. Delete it with the test environment.
// Deployed with verify_jwt = false (the token check below is the gate).
import { createClient } from "npm:@supabase/supabase-js@2";
import postgres from "npm:postgres@3";

const cors = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const json = (b: unknown, status = 200) => new Response(JSON.stringify(b), { status, headers: { ...cors, "Content-Type": "application/json" } });
const BUCKET = "photos";

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  if (req.method !== "POST") return json({ error: "POST only" }, 405);
  try {
    const db = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, { auth: { persistSession: false } });
    const body = await req.json();
    return await testEnv(db, body, String(body.action || ""));
  } catch (e) {
    const m = e instanceof Error ? e.message : String(e);
    return json({ error: m }, /^AUTH/.test(m) ? 403 : 400);
  }
});

// The test schema isn't exposed to the API, so its tables are read with a direct database connection.
// deno-lint-ignore no-explicit-any
async function testEnv(db: any, body: any, action: string) {
  const sql = postgres(Deno.env.get("SUPABASE_DB_URL")!, { max: 1, prepare: false });
  try {
    const [tok] = await sql`select kind, branch, expires_at from test.tokens where token = ${String(body.token || "")}`;
    if (!tok || new Date(tok.expires_at) < new Date()) return json({ error: "AUTH: enter the branch PIN again" }, 403);
    const admin = tok.kind === "owner" || tok.kind === "finance";
    const session = async (id: string) => {
      const [s] = await sql`select id, take_id, branch, role, device_id, status from test.count_sessions where id = ${id}::uuid`;
      if (!s) throw new Error("GONE: this count was cleared.");
      if (!admin && (tok.branch !== s.branch || s.device_id !== String(body.device || ""))) throw new Error("AUTH: not your count");
      return s;
    };
    const signedUrls = async (bucket: string, rows: { id?: string; path: string }[]) => {
      if (!rows.length) return [];
      const { data, error } = await db.storage.from(bucket).createSignedUrls(rows.map((r) => r.path), 3600);
      if (error) throw error;
      return rows.map((r, i) => ({ id: r.id, url: data![i].signedUrl }));
    };
    if (action === "list") {
      await session(String(body.session_id));
      const rows = await sql`select id, path from test.session_photos where session_id = ${String(body.session_id)}::uuid order by created_at`;
      return json({ photos: await signedUrls(BUCKET, rows as unknown as { id: string; path: string }[]) });
    }
    if (action === "upload") {
      const s = await session(String(body.session_id));
      if (s.status !== "counting") return json({ error: "This count is submitted. Ask Finance to reopen it to add photos." }, 400);
      const [mx] = await sql`select value from test.settings where key = 'photo_max'`;
      const max = Number(mx?.value ?? 5);
      const [c] = await sql`select count(*)::int n from test.session_photos where session_id = ${s.id}`;
      if (c.n >= max) return json({ error: "Maximum " + max + " photos." }, 400);
      const bytes = Uint8Array.from(atob(String(body.image || "")), (ch) => ch.charCodeAt(0));
      if (bytes.length < 1000 || bytes.length > 3 * 1024 * 1024) return json({ error: "Photo too small or too large." }, 400);
      if (!(bytes[0] === 0xff && bytes[1] === 0xd8)) return json({ error: "Only JPEG photos." }, 400);
      const path = `test/${s.take_id}/${s.branch.toLowerCase().replace(/[^a-z0-9]+/g, "-")}/${s.id}/${crypto.randomUUID()}.jpg`;
      const up = await db.storage.from(BUCKET).upload(path, bytes, { contentType: "image/jpeg", upsert: false });
      if (up.error) throw up.error;
      const [row] = await sql`insert into test.session_photos (session_id, path) values (${s.id}, ${path}) returning id, path`;
      await sql`update test.count_sessions set updated_at = now() where id = ${s.id}`;
      return json({ photo: (await signedUrls(BUCKET, [row as unknown as { id: string; path: string }]))[0] });
    }
    if (action === "delete") {
      const [p] = await sql`select id, path, session_id from test.session_photos where id = ${String(body.photo_id)}::uuid`;
      if (!p) return json({ ok: true });
      const s = await session(p.session_id);
      if (s.status !== "counting" && !admin) return json({ error: "This count is submitted." }, 400);
      await db.storage.from(BUCKET).remove([p.path]);
      await sql`delete from test.session_photos where id = ${p.id}`;
      return json({ ok: true });
    }
    if (action === "remove_paths") {
      if (!admin) return json({ error: "AUTH: admin login needed" }, 403);
      const sid = (x: string) => x.split("/")[3] || "";
      let paths: string[] = (body.paths || []).map(String).filter((x: string) => /^test\/[0-9a-f-]{36}\//.test(x) && /^[0-9a-f-]{36}$/.test(sid(x)));
      const ids = [...new Set(paths.map(sid))];
      const live = new Set((ids.length ? await sql`select id::text from test.count_sessions where id = any(${ids}::uuid[])` : []).map((r) => r.id));
      paths = paths.filter((x) => !live.has(sid(x)));
      for (let i = 0; i < paths.length; i += 100) await db.storage.from(BUCKET).remove(paths.slice(i, i + 100));
      return json({ ok: true, removed: paths.length });
    }
    if (action.startsWith("signed_")) {
      if (!admin) return json({ error: "AUTH: admin login needed" }, 403);
      const SB = "signoffs", takeId = String(body.take_id || "");
      if (!/^[0-9a-f-]{36}$/.test(takeId)) return json({ error: "Bad stock take" }, 400);
      const [tk] = await sql`select id from test.stock_takes where id = ${takeId}::uuid`;
      if (action === "signed_purge") return json({ ok: true, removed: 0 });
      if (!tk) return json({ error: "GONE: this stock take was deleted." }, 400);
      if (action === "signed_list") {
        const rows = await sql`select branch, path, file_name, size, uploaded_at, uploaded_by from test.signed_copies where take_id = ${takeId}::uuid order by branch`;
        if (!rows.length) return json({ copies: [] });
        const { data: urls, error } = await db.storage.from(SB).createSignedUrls(rows.map((r) => r.path), 3600, body.download ? { download: true } : undefined);
        if (error) throw error;
        return json({ copies: rows.map((r, i) => ({ branch: r.branch, name: r.file_name, size: Number(r.size), at: r.uploaded_at, by: r.uploaded_by, url: urls![i].signedUrl })) });
      }
      const branch = String(body.branch || "");
      const [br] = await sql`select name from test.branches where name = ${branch}`;
      if (!br) return json({ error: "Unknown warehouse: " + branch }, 400);
      if (action === "signed_upload") {
        const size = Number(body.size || 0);
        if (!(size > 100) || size > 50 * 1024 * 1024) return json({ error: "PDF is empty or bigger than 50 MB." }, 400);
        const path = `test/${takeId}/${branch.toLowerCase().replace(/[^a-z0-9]+/g, "-")}/${crypto.randomUUID()}.pdf`;
        const { data, error } = await db.storage.from(SB).createSignedUploadUrl(path);
        if (error) throw error;
        return json({ path, url: data.signedUrl });
      }
      if (action === "signed_commit") {
        const path = String(body.path || "");
        if (!path.startsWith("test/" + takeId + "/") || !/\.pdf$/.test(path)) return json({ error: "Bad path" }, 400);
        const dir = path.slice(0, path.lastIndexOf("/")), fname = path.slice(path.lastIndexOf("/") + 1);
        const { data: fs } = await db.storage.from(SB).list(dir, { search: fname });
        // deno-lint-ignore no-explicit-any
        const f = (fs || []).find((x: any) => x.name === fname);
        if (!f) return json({ error: "The upload didn't arrive. Try again." }, 400);
        const [old] = await sql`select path from test.signed_copies where take_id = ${takeId}::uuid and branch = ${branch}`;
        await sql`insert into test.signed_copies (take_id, branch, path, file_name, size, uploaded_at, uploaded_by)
                  values (${takeId}::uuid, ${branch}, ${path}, ${String(body.name || "signed.pdf").slice(0, 200)}, ${Number(f.metadata?.size || body.size || 0)}, now(), ${tok.kind})
                  on conflict (take_id, branch) do update set path = excluded.path, file_name = excluded.file_name, size = excluded.size, uploaded_at = excluded.uploaded_at, uploaded_by = excluded.uploaded_by`;
        if (old && old.path !== path) await db.storage.from(SB).remove([old.path]);
        return json({ ok: true });
      }
      if (action === "signed_delete") {
        const [old] = await sql`select path from test.signed_copies where take_id = ${takeId}::uuid and branch = ${branch}`;
        if (old) { await db.storage.from(SB).remove([old.path]); await sql`delete from test.signed_copies where take_id = ${takeId}::uuid and branch = ${branch}`; }
        return json({ ok: true });
      }
    }
    return json({ error: "Unknown action" }, 400);
  } finally {
    await sql.end({ timeout: 2 });
  }
}
