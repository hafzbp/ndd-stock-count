create schema if not exists test;
grant usage on schema test to anon, authenticated, service_role;
-- ===== 001_schema.sql
-- NDD Stock Count: schema
-- Every table is closed to the public API (RLS on, no policies, privileges revoked).
-- The app reaches data only through the functions in 002_functions.sql, which check a token.

create extension if not exists pgcrypto with schema extensions;
create schema if not exists test_private;
revoke all on schema test_private from public, anon, authenticated;

-- Key/value settings. New features add a key here instead of changing tables.
create table test.settings (
  key text primary key,
  value jsonb not null,
  updated_at timestamptz not null default now()
);

-- Secrets (password hashes, setup code). Never returned to any client.
create table test_private.secrets (
  key text primary key,
  value text not null,
  expires_at timestamptz,
  updated_at timestamptz not null default now()
);

create table test.stock_takes (
  id uuid primary key default gen_random_uuid(),
  name text not null,
  started_at timestamptz not null default now(),
  closed boolean not null default false,
  reset_id text not null default encode(extensions.gen_random_bytes(6), 'hex')
);

create table test.branches (
  name text primary key,
  pin text,                       -- 4-6 digits, blank = no PIN. Readable only by admin functions.
  active boolean not null default true,
  sort int not null default 0
);

create table test.team (
  id uuid primary key default gen_random_uuid(),
  name text not null,
  branch text not null references test.branches(name) on update cascade on delete cascade,
  role text not null check (role in ('Counter', 'Checker'))
);

create table test.skus (
  code text primary key,
  descr text not null default '',
  per numeric,                    -- pcs per carton
  per_box numeric,                -- pcs per box
  updated_at timestamptz not null default now()
);

create table test.barcodes (
  barcode text primary key,
  code text not null,
  uom text not null default 'PCS' check (uom in ('PCS', 'BOX', 'CTN')),
  updated_at timestamptz not null default now()
);

create table test.sys_stock (
  take_id uuid not null references test.stock_takes(id) on delete cascade,
  branch text not null,
  code text not null,
  batch text not null default '',
  qty numeric not null,
  unit_cost numeric,
  sloc text,
  primary key (take_id, branch, code, batch)
);

create table test.mb52_meta (
  take_id uuid primary key references test.stock_takes(id) on delete cascade,
  data jsonb not null,
  loaded_at timestamptz not null default now()
);

create table test.count_sessions (
  id uuid primary key default gen_random_uuid(),
  take_id uuid not null references test.stock_takes(id) on delete cascade,
  device_id text not null,
  branch text not null,
  role text not null check (role in ('ops', 'fin')),
  data jsonb not null default '{}'::jsonb,   -- member, names, countedBy, lines, extraSkus, sign, startedAt
  status text not null default 'counting' check (status in ('counting', 'submitted')),
  started_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  submitted_at timestamptz,
  reopened_at timestamptz,
  unique (take_id, device_id, branch, role)
);
create index count_sessions_take_branch on test.count_sessions (take_id, branch);

create table test.recount (
  take_id uuid not null references test.stock_takes(id) on delete cascade,
  branch text not null,
  items text[] not null default '{}',
  sent_at timestamptz not null default now(),
  primary key (take_id, branch)
);

create table test.session_photos (
  id uuid primary key default gen_random_uuid(),
  session_id uuid not null references test.count_sessions(id) on delete cascade,
  path text not null,
  created_at timestamptz not null default now()
);
create index session_photos_session on test.session_photos (session_id);

create table test.tokens (
  token text primary key,
  kind text not null check (kind in ('branch', 'finance', 'owner')),
  branch text,
  created_at timestamptz not null default now(),
  expires_at timestamptz not null
);

create table test.login_attempts (
  id bigserial primary key,
  key text not null,
  ok boolean not null,
  at timestamptz not null default now()
);
create index login_attempts_key_at on test.login_attempts (key, at);

-- Lock everything down.
do $$
declare t text;
begin
  for t in select tablename from pg_tables where schemaname = 'test' loop
    execute format('alter table test.%I enable row level security', t);
    execute format('revoke all on test.%I from anon, authenticated', t);
  end loop;
end $$;
alter table test_private.secrets enable row level security;

-- Defaults
insert into test.settings (key, value) values
  ('title', '"NDD Stock Count"'),
  ('tolerance', '2'),
  ('photo_min', '3'),
  ('photo_max', '5'),
  ('photo_roles', '["ops","fin"]'),
  ('dash_level', '"progress"');

with t as (insert into test.stock_takes (name) values ('Stock take 2026') returning id)
insert into test.settings (key, value) select 'current_take', to_jsonb(id::text) from t;

-- Private bucket for warehouse photos (written only by the photos edge function).
-- (bucket exists already)

-- ===== 002_functions.sql
-- NDD Stock Count: server functions
-- test_private.*  = helpers, not reachable from the API
-- test.*   = the only doors the app uses. Each one checks its token.

------------------------------------------------------------------ helpers
create or replace function test_private.setting(p_key text)
returns jsonb language sql stable set search_path = '' as $$
  select value from test.settings where key = p_key
$$;

create or replace function test_private.cur_take()
returns uuid language sql stable set search_path = '' as $$
  select (value #>> '{}')::uuid from test.settings where key = 'current_take'
$$;

create or replace function test_private.month_of(p text)
returns text language sql immutable set search_path = '' as $$
  select case when coalesce(p, '') ~ '^\d{4}-\d{2}-\d{2}$' then left(p, 7) else coalesce(p, '') end
$$;

create or replace function test_private.line_has_qty(l jsonb)
returns boolean language sql immutable set search_path = '' as $$
  select coalesce(jsonb_typeof(l -> 'ctn'), 'null') <> 'null'
      or coalesce(jsonb_typeof(l -> 'box'), 'null') <> 'null'
      or coalesce(jsonb_typeof(l -> 'pcs'), 'null') <> 'null'
$$;

create or replace function test_private.has_qty(p_data jsonb)
returns boolean language sql immutable set search_path = '' as $$
  select exists (select 1 from jsonb_each(coalesce(p_data -> 'lines', '{}'::jsonb)) e where test_private.line_has_qty(e.value))
$$;

create or replace function test_private.new_token(p_kind text, p_branch text, p_days int)
returns text language plpgsql set search_path = '' as $$
declare t text := encode(extensions.gen_random_bytes(24), 'hex');
begin
  delete from test.tokens where expires_at < now();
  insert into test.tokens (token, kind, branch, expires_at) values (t, p_kind, p_branch, now() + make_interval(days => p_days));
  return t;
end $$;

-- returns 'owner' | 'finance' | 'branch' or null
create or replace function test_private.tok_kind(p_token text, p_branch text default null)
returns text language sql stable set search_path = '' as $$
  select kind from test.tokens
  where token = p_token and expires_at > now()
    and (kind in ('owner', 'finance') or p_branch is null or branch = p_branch)
$$;

create or replace function test_private.need_admin(p_token text)
returns text language plpgsql stable set search_path = '' as $$
declare k text := test_private.tok_kind(p_token);
begin
  if k is null or k = 'branch' then raise exception 'AUTH: Finance login needed' using errcode = '28000'; end if;
  return k;
end $$;

create or replace function test_private.need_owner(p_token text)
returns void language plpgsql stable set search_path = '' as $$
begin
  if test_private.tok_kind(p_token) is distinct from 'owner' then raise exception 'AUTH: owner login needed' using errcode = '28000'; end if;
end $$;

create or replace function test_private.need_branch(p_token text, p_branch text)
returns text language plpgsql stable set search_path = '' as $$
declare k text := test_private.tok_kind(p_token, p_branch);
begin
  if k is null then raise exception 'AUTH: enter the branch PIN again' using errcode = '28000'; end if;
  return k;
end $$;

create or replace function test_private.too_many(p_key text)
returns void language plpgsql set search_path = '' as $$
begin
  if (select count(*) from test.login_attempts where key = p_key and not ok and at > now() - interval '15 minutes') >= 10 then
    raise exception 'LOCKED: too many wrong attempts. Wait 15 minutes.' using errcode = '28000';
  end if;
end $$;

create or replace function test_private.session_json(s test.count_sessions)
returns jsonb language sql stable set search_path = '' as $$
  select jsonb_build_object('id', s.id, 'branch', s.branch, 'role', s.role, 'device', s.device_id, 'data', s.data,
    'status', s.status, 'startedAt', s.started_at, 'updatedAt', s.updated_at, 'submittedAt', s.submitted_at,
    'reopenedAt', s.reopened_at,
    'photos', (select count(*) from test.session_photos p where p.session_id = s.id))
$$;

------------------------------------------------------------------ variance (used by the public dashboard)
-- Same rules as variance()/skuTolerance() in js/pure.js. Tested against each other in tests/.
create or replace function test_private.variance(p_take uuid)
returns table (branch text, code text, batch text, sys numeric, cost numeric, ops_q numeric, fin_q numeric,
               status text, phys numeric, v numeric, vv numeric, sku_flag text, sku_pct numeric)
language sql stable set search_path = '' as $$
with sy as (
  select s.branch, s.code, test_private.month_of(s.batch) as batch, sum(s.qty) as sys, max(nullif(s.unit_cost, 0)) as cost
  from test.sys_stock s where s.take_id = p_take group by 1, 2, 3
), cl as (
  select cs.branch, cs.role, e.value ->> 'code' as code, test_private.month_of(coalesce(e.value ->> 'batch', '')) as batch,
         sum(coalesce((e.value ->> 'ctn')::numeric, 0)) as ctn,
         sum(coalesce((e.value ->> 'box')::numeric, 0)) as box,
         sum(coalesce((e.value ->> 'pcs')::numeric, 0)) as pcs
  from test.count_sessions cs
  cross join lateral jsonb_each(coalesce(cs.data -> 'lines', '{}'::jsonb)) e
  where cs.take_id = p_take and test_private.line_has_qty(e.value)
  group by 1, 2, 3, 4
), pc as (
  select cl.*, case when (cl.ctn <> 0 and coalesce(k.per, 0) = 0) or (cl.box <> 0 and coalesce(k.per_box, 0) = 0) then null
                    else cl.pcs + cl.ctn * coalesce(k.per, 0) + cl.box * coalesce(k.per_box, 0) end as q
  from cl left join test.skus k on k.code = cl.code
), keys as (
  select sy.branch, sy.code, sy.batch from sy union select pc.branch, pc.code, pc.batch from pc
), j as (
  select k.branch, k.code, k.batch, sy.sys, sy.cost,
         o.code is not null as ops_has, o.q as ops_q0, f.code is not null as fin_has, f.q as fin_q0
  from keys k
  left join sy on sy.branch = k.branch and sy.code = k.code and sy.batch = k.batch
  left join pc o on o.role = 'ops' and o.branch = k.branch and o.code = k.code and o.batch = k.batch
  left join pc f on f.role = 'fin' and f.branch = k.branch and f.code = k.code and f.batch = k.batch
), z as (   -- a counted 0 on one side matches a blank on the other
  select j.*,
    case when not ops_has and fin_has and fin_q0 = 0 then true else ops_has end as co,
    case when not ops_has and fin_has and fin_q0 = 0 then 0 else ops_q0 end as oq,
    case when not fin_has and ops_has and ops_q0 = 0 then true else fin_has end as cf,
    case when not fin_has and ops_has and ops_q0 = 0 then 0 else fin_q0 end as fq,
    coalesce(j.cost, max(j.cost) over (partition by j.branch, j.code)) as cost2
  from j
), st as (
  select z.*,
    case when not co and not cf then 'NOT COUNTED'
         when (co and oq is null) or (cf and fq is null) then 'NEEDS PCS FACTOR'
         when not cf then 'WAITING FINANCE'
         when not co then 'WAITING OPS'
         when abs(oq - fq) < 1e-9 then 'MATCH' else 'RECOUNT' end as status
  from z
), g as (
  select st.*,
    sum(coalesce(st.sys, 0)) over w as g_sys,
    sum(case when st.status = 'MATCH' then st.oq else 0 end) over w as g_phys,
    bool_or(st.status = 'MATCH') over w as g_cnt,
    bool_or(st.status not in ('MATCH', 'NOT COUNTED')) over w as g_pend
  from st window w as (partition by st.branch, st.code)
)
select g.branch, g.code, g.batch, g.sys, g.cost2,
  case when g.co then g.oq end, case when g.cf then g.fq end, g.status,
  case when g.status = 'MATCH' then g.oq end,
  case when g.status = 'MATCH' then g.oq - coalesce(g.sys, 0) end,
  case when g.status = 'MATCH' and g.cost2 is not null then (g.oq - coalesce(g.sys, 0)) * g.cost2 end,
  case when g.g_pend then 'PENDING'
       when not g.g_cnt then 'NOT COUNTED'
       when g.g_sys = 0 then case when g.g_phys <> 0 then 'NOT IN SYSTEM' else 'OK' end
       when abs((g.g_phys - g.g_sys) / g.g_sys) <= coalesce((test_private.setting('tolerance') #>> '{}')::numeric, 2) / 100 + 1e-12
         then case when abs(g.g_phys - g.g_sys) < 1e-9 then 'OK' else 'WITHIN' end
       else 'OVER' end,
  case when not g.g_pend and g.g_cnt and g.g_sys <> 0 then (g.g_phys - g.g_sys) / g.g_sys end
from g
$$;

------------------------------------------------------------------ public (no login)
create or replace function test.public_config()
returns jsonb language sql stable security definer set search_path = '' as $$
  select jsonb_build_object(
    'title', test_private.setting('title'),
    'branches', coalesce((select jsonb_agg(b.name order by b.sort, b.name) from test.branches b where b.active), '[]'::jsonb),
    'take', (select jsonb_build_object('id', t.id, 'name', t.name, 'closed', t.closed, 'resetId', t.reset_id)
             from test.stock_takes t where t.id = test_private.cur_take()),
    'photoMin', test_private.setting('photo_min'), 'photoMax', test_private.setting('photo_max'),
    'photoRoles', test_private.setting('photo_roles'),
    'ownerReady', exists (select 1 from test_private.secrets where key = 'owner_hash'),
    'financeReady', exists (select 1 from test_private.secrets where key = 'finance_hash'))
$$;

create or replace function test.public_dashboard()
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare
  tk test.stock_takes;
  lvl text := coalesce(test_private.setting('dash_level') #>> '{}', 'progress');
  show_var boolean;
  res jsonb;
begin
  select * into tk from test.stock_takes where id = test_private.cur_take();
  show_var := lvl in ('qty', 'value') and tk.closed;
  with br as (select name, sort from test.branches where active),
  ses as (select s.branch, s.role, s.status, s.updated_at, test_private.has_qty(s.data) as hq, s.data from test.count_sessions s where s.take_id = tk.id),
  exp as (select ss.branch, count(distinct ss.code) as n from test.sys_stock ss where ss.take_id = tk.id group by 1),
  done as (
    select s.branch, s.role, count(distinct e.value ->> 'code') as n
    from ses s cross join lateral jsonb_each(coalesce(s.data -> 'lines', '{}'::jsonb)) e
    where test_private.line_has_qty(e.value)
      and exists (select 1 from test.sys_stock x where x.take_id = tk.id and x.branch = s.branch and x.code = e.value ->> 'code')
    group by 1, 2),
  var as (select * from test_private.variance(tk.id) where show_var),
  vb as (
    select v.branch,
      count(*) filter (where v.status = 'MATCH') as l_match,
      count(*) filter (where v.status = 'RECOUNT') as l_recount,
      count(*) filter (where v.status like 'WAITING%' or v.status = 'NEEDS PCS FACTOR') as l_wait,
      count(distinct v.code) filter (where v.sku_flag = 'OVER') as sku_over,
      count(distinct v.code) filter (where v.sku_flag in ('OK', 'WITHIN')) as sku_ok,
      sum(v.sys) as sys_q, sum(v.phys) as phys_q, sum(v.v) as var_q, sum(v.vv) as var_rm,
      sum(coalesce(v.sys, 0) * coalesce(v.cost, 0)) as sys_rm
    from var v group by 1)
  select jsonb_build_object(
    'title', test_private.setting('title'), 'take', tk.name, 'closed', tk.closed, 'level', lvl, 'showVariance', show_var,
    'generatedAt', now(),
    'branches', coalesce(jsonb_agg(jsonb_build_object(
      'branch', br.name,
      'ops', case when not exists (select 1 from ses where ses.branch = br.name and role = 'ops') then 'not_started'
                  when (select bool_and(status = 'submitted') from ses where ses.branch = br.name and role = 'ops') then 'submitted' else 'counting' end,
      'fin', case when not exists (select 1 from ses where ses.branch = br.name and role = 'fin') then 'not_started'
                  when (select bool_and(status = 'submitted') from ses where ses.branch = br.name and role = 'fin') then 'submitted' else 'counting' end,
      'expected', coalesce(exp.n, 0),
      'opsDone', coalesce((select n from done where done.branch = br.name and role = 'ops'), 0),
      'finDone', coalesce((select n from done where done.branch = br.name and role = 'fin'), 0),
      'updatedAt', (select max(updated_at) from ses where ses.branch = br.name),
      'variance', case when show_var then jsonb_build_object(
          'match', coalesce(vb.l_match, 0), 'recount', coalesce(vb.l_recount, 0), 'waiting', coalesce(vb.l_wait, 0),
          'skuOver', coalesce(vb.sku_over, 0), 'skuOk', coalesce(vb.sku_ok, 0),
          'sysQ', vb.sys_q, 'physQ', vb.phys_q, 'varQ', vb.var_q,
          'varRM', case when lvl = 'value' then vb.var_rm end, 'sysRM', case when lvl = 'value' then vb.sys_rm end) end
    ) order by br.sort, br.name), '[]'::jsonb))
  into res
  from br left join exp on exp.branch = br.name left join vb on vb.branch = br.name
  group by ();
  return res;
end $$;

------------------------------------------------------------------ logins
create or replace function test.pin_login(p_branch text, p_pin text)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare b test.branches; k text := 'pin:' || coalesce(p_branch, '');
begin
  perform test_private.too_many(k);
  select * into b from test.branches where name = p_branch and active;
  if not found then raise exception 'Branch not found'; end if;
  if coalesce(b.pin, '') <> '' and b.pin is distinct from trim(coalesce(p_pin, '')) then
    insert into test.login_attempts (key, ok) values (k, false);
    return jsonb_build_object('ok', false);
  end if;
  insert into test.login_attempts (key, ok) values (k, true);
  return jsonb_build_object('ok', true, 'token', test_private.new_token('branch', p_branch, 30), 'branch', p_branch);
end $$;

create or replace function test.admin_login(p_password text)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare oh text; fh text; pw text := coalesce(p_password, '');
begin
  perform test_private.too_many('admin');
  select value into oh from test_private.secrets where key = 'owner_hash';
  select value into fh from test_private.secrets where key = 'finance_hash';
  if pw <> '' and oh is not null and extensions.crypt(pw, oh) = oh then
    insert into test.login_attempts (key, ok) values ('admin', true);
    return jsonb_build_object('ok', true, 'kind', 'owner', 'token', test_private.new_token('owner', null, 14));
  elsif pw <> '' and fh is not null and extensions.crypt(pw, fh) = fh then
    insert into test.login_attempts (key, ok) values ('admin', true);
    return jsonb_build_object('ok', true, 'kind', 'finance', 'token', test_private.new_token('finance', null, 14));
  end if;
  insert into test.login_attempts (key, ok) values ('admin', false);
  return jsonb_build_object('ok', false);
end $$;

-- First-time owner password, using a one-time setup code.
create or replace function test.owner_bootstrap(p_code text, p_password text)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare c test_private.secrets;
begin
  perform test_private.too_many('bootstrap');
  select * into c from test_private.secrets where key = 'bootstrap_code';
  if c.value is null or c.expires_at < now() or extensions.crypt(coalesce(p_code, ''), c.value) <> c.value then
    insert into test.login_attempts (key, ok) values ('bootstrap', false);
    return jsonb_build_object('ok', false);
  end if;
  if length(coalesce(p_password, '')) < 8 then raise exception 'Use at least 8 characters'; end if;
  insert into test_private.secrets (key, value) values ('owner_hash', extensions.crypt(p_password, extensions.gen_salt('bf')))
    on conflict (key) do update set value = excluded.value, updated_at = now();
  delete from test_private.secrets where key = 'bootstrap_code';
  return jsonb_build_object('ok', true, 'kind', 'owner', 'token', test_private.new_token('owner', null, 14));
end $$;

create or replace function test.logout(p_token text)
returns void language sql volatile security definer set search_path = '' as $$
  delete from test.tokens where token = p_token
$$;

create or replace function test.whoami(p_tokens text[])
returns jsonb language sql stable security definer set search_path = '' as $$
  select coalesce(jsonb_agg(jsonb_build_object('token', t.token, 'kind', t.kind, 'branch', t.branch)), '[]'::jsonb)
  from test.tokens t where t.token = any (p_tokens) and t.expires_at > now()
$$;

------------------------------------------------------------------ counter
-- SKU list and barcode master. No quantities.
create or replace function test.counter_master(p_token text)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
begin
  if test_private.tok_kind(p_token) is null then raise exception 'AUTH: enter the branch PIN again' using errcode = '28000'; end if;
  return jsonb_build_object(
    'skus', coalesce((select jsonb_agg(jsonb_build_object('code', code, 'desc', descr, 'per', per, 'perBox', per_box) order by code) from test.skus), '[]'::jsonb),
    'barcodes', coalesce((select jsonb_object_agg(barcode, jsonb_build_object('code', code, 'uom', uom)) from test.barcodes), '{}'::jsonb),
    'team', coalesce((select jsonb_agg(jsonb_build_object('name', name, 'branch', branch, 'role', role) order by name) from test.team), '[]'::jsonb));
end $$;

-- Which SKUs / batch months the system has for a branch (no quantities) + the recount list.
create or replace function test.counter_branch(p_token text, p_branch text)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare tk uuid := test_private.cur_take();
begin
  perform test_private.need_branch(p_token, p_branch);
  return jsonb_build_object(
    'branch', p_branch,
    'codes', coalesce((select jsonb_agg(distinct code) from test.sys_stock where take_id = tk and branch = p_branch), '[]'::jsonb),
    'batches', coalesce((select jsonb_object_agg(code, bs) from (
        select code, jsonb_agg(distinct test_private.month_of(batch)) filter (where batch <> '') as bs
        from test.sys_stock where take_id = tk and branch = p_branch group by code) x where bs is not null), '{}'::jsonb),
    'recount', coalesce((select to_jsonb(items) from test.recount where take_id = tk and branch = p_branch), '[]'::jsonb));
end $$;

-- Poll: this device's sessions in the branches its tokens open, plus stock take state.
create or replace function test.counter_sync(p_tokens text[], p_device text)
returns jsonb language sql stable security definer set search_path = '' as $$
  with tk as (select * from test.stock_takes where id = test_private.cur_take()),
  ok as (select t.kind, t.branch from test.tokens t where t.token = any (p_tokens) and t.expires_at > now())
  select jsonb_build_object(
    'take', (select jsonb_build_object('id', id, 'name', name, 'closed', closed, 'resetId', reset_id) from tk),
    'sessions', coalesce((select jsonb_agg(test_private.session_json(s)) from test.count_sessions s, tk
        where s.take_id = tk.id and s.device_id = p_device
          and (exists (select 1 from ok where kind in ('owner', 'finance')) or s.branch in (select branch from ok))), '[]'::jsonb),
    'recount', coalesce((select jsonb_object_agg(r.branch, to_jsonb(r.items)) from test.recount r, tk
        where r.take_id = tk.id and (exists (select 1 from ok where kind in ('owner', 'finance')) or r.branch in (select branch from ok))), '{}'::jsonb))
$$;

create or replace function test.counter_start(p_token text, p_device text, p_branch text, p_role text, p_data jsonb)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare k text := test_private.need_branch(p_token, p_branch); tk test.stock_takes; s test.count_sessions;
begin
  select * into tk from test.stock_takes where id = test_private.cur_take();
  if tk.closed and k = 'branch' then raise exception 'Counting is closed by Finance.'; end if;
  if p_role not in ('ops', 'fin') then raise exception 'Bad role'; end if;
  if k <> 'owner' and exists (select 1 from test.count_sessions x where x.take_id = tk.id and x.device_id = p_device
       and x.branch = p_branch and x.role <> p_role and test_private.has_qty(x.data)) then
    raise exception 'NOT ALLOWED: this phone already has a % count for %. Ops and Finance must count on different phones so the two counts stay independent.',
      case when p_role = 'ops' then 'Finance' else 'Ops' end, p_branch;
  end if;
  insert into test.count_sessions (take_id, device_id, branch, role, data)
  values (tk.id, p_device, p_branch, p_role, coalesce(p_data, '{}'::jsonb))
  on conflict (take_id, device_id, branch, role) do update
    set data = test.count_sessions.data || jsonb_build_object('member', excluded.data -> 'member', 'names', excluded.data -> 'names', 'countedBy', excluded.data -> 'countedBy'),
        updated_at = now()
  returning * into s;
  return test_private.session_json(s);
end $$;

create or replace function test.counter_save(p_token text, p_device text, p_id uuid, p_data jsonb)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare s test.count_sessions; k text; closed boolean;
begin
  select * into s from test.count_sessions where id = p_id;
  if not found then raise exception 'GONE: this count was cleared by the owner.'; end if;
  k := test_private.need_branch(p_token, s.branch);
  if s.device_id <> p_device and k = 'branch' then raise exception 'Not your count'; end if;
  select t.closed into closed from test.stock_takes t where t.id = s.take_id;
  if s.status = 'submitted' or (closed and k = 'branch') or s.take_id <> test_private.cur_take() then
    return jsonb_build_object('ok', false, 'session', test_private.session_json(s), 'closed', closed);
  end if;
  update test.count_sessions set data = p_data, updated_at = now() where id = p_id returning * into s;
  return jsonb_build_object('ok', true, 'session', test_private.session_json(s));
end $$;

create or replace function test.counter_submit(p_token text, p_device text, p_id uuid, p_data jsonb)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare s test.count_sessions; k text; n int; mn int; closed boolean;
begin
  select * into s from test.count_sessions where id = p_id;
  if not found then raise exception 'GONE: this count was cleared by the owner.'; end if;
  k := test_private.need_branch(p_token, s.branch);
  if s.device_id <> p_device and k = 'branch' then raise exception 'Not your count'; end if;
  select t.closed into closed from test.stock_takes t where t.id = s.take_id;
  if closed and k = 'branch' then raise exception 'Counting is closed by Finance.'; end if;
  if s.status = 'submitted' then return jsonb_build_object('ok', true, 'session', test_private.session_json(s)); end if;
  mn := coalesce((test_private.setting('photo_min') #>> '{}')::int, 0);
  select count(*) into n from test.session_photos where session_id = p_id;
  if test_private.setting('photo_roles') ? s.role and n < mn then
    raise exception 'PHOTOS: add at least % warehouse photo(s) before submitting (now %).', mn, n;
  end if;
  update test.count_sessions set data = p_data, status = 'submitted', submitted_at = now(), updated_at = now()
    where id = p_id returning * into s;
  return jsonb_build_object('ok', true, 'session', test_private.session_json(s));
end $$;

------------------------------------------------------------------ admin (Finance password or owner)
create or replace function test.admin_load(p_token text, p_take uuid default null)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare k text := test_private.need_admin(p_token); tk uuid := coalesce(p_take, test_private.cur_take());
begin
  return jsonb_build_object(
    'kind', k,
    'settings', (select jsonb_object_agg(key, value) from test.settings),
    'takes', (select jsonb_agg(jsonb_build_object('id', id, 'name', name, 'closed', closed, 'startedAt', started_at, 'resetId', reset_id) order by started_at desc) from test.stock_takes),
    'take', tk,
    'branches', coalesce((select jsonb_agg(jsonb_build_object('name', name, 'pin', coalesce(pin, ''), 'active', active) order by sort, name) from test.branches), '[]'::jsonb),
    'team', coalesce((select jsonb_agg(jsonb_build_object('name', name, 'branch', branch, 'role', role) order by branch, name) from test.team), '[]'::jsonb),
    'skus', coalesce((select jsonb_agg(jsonb_build_object('code', code, 'desc', descr, 'per', per, 'perBox', per_box) order by code) from test.skus), '[]'::jsonb),
    'barcodeCount', (select count(*) from test.barcodes),
    'sessions', coalesce((select jsonb_agg(test_private.session_json(s) order by s.branch, s.role, s.started_at) from test.count_sessions s where s.take_id = tk), '[]'::jsonb),
    'sys', coalesce((select jsonb_object_agg(branch, rows) from (
        select branch, jsonb_agg(jsonb_build_array(code, batch, qty, coalesce(unit_cost, 0), coalesce(sloc, '')) order by code, batch) as rows
        from test.sys_stock where take_id = tk group by branch) x), '{}'::jsonb),
    'meta', (select data || jsonb_build_object('loadedAt', loaded_at) from test.mb52_meta where take_id = tk),
    'recount', coalesce((select jsonb_object_agg(branch, to_jsonb(items)) from test.recount where take_id = tk), '{}'::jsonb),
    'financeReady', exists (select 1 from test_private.secrets where key = 'finance_hash'));
end $$;

create or replace function test.admin_settings(p_token text, p_patch jsonb)
returns void language plpgsql volatile security definer set search_path = '' as $$
declare k text; v jsonb;
begin
  perform test_private.need_admin(p_token);
  for k, v in select * from jsonb_each(p_patch) loop
    if k = 'closed' then
      update test.stock_takes set closed = (v #>> '{}')::boolean where id = test_private.cur_take();
    elsif k in ('title', 'tolerance', 'photo_min', 'photo_max', 'photo_roles', 'dash_level') or k like 'x_%' then
      if k = 'tolerance' and ((v #>> '{}')::numeric < 0 or (v #>> '{}')::numeric > 100) then raise exception 'Tolerance must be 0-100'; end if;
      if k = 'dash_level' and (v #>> '{}') not in ('progress', 'qty', 'value') then raise exception 'Bad dashboard level'; end if;
      insert into test.settings (key, value) values (k, v) on conflict (key) do update set value = excluded.value, updated_at = now();
    else
      raise exception 'Unknown setting %', k;
    end if;
  end loop;
end $$;

create or replace function test.admin_reopen(p_token text, p_id uuid)
returns void language plpgsql volatile security definer set search_path = '' as $$
begin
  perform test_private.need_admin(p_token);
  update test.count_sessions set status = 'counting', reopened_at = now(), updated_at = now() where id = p_id;
end $$;

create or replace function test.admin_send_recount(p_token text, p_branch text, p_items text[])
returns int language plpgsql volatile security definer set search_path = '' as $$
declare n int := 0; tk uuid := test_private.cur_take();
begin
  perform test_private.need_admin(p_token);
  insert into test.recount (take_id, branch, items, sent_at) values (tk, p_branch, coalesce(p_items, '{}'), now())
    on conflict (take_id, branch) do update set items = excluded.items, sent_at = now();
  if coalesce(array_length(p_items, 1), 0) > 0 then
    update test.count_sessions set status = 'counting', reopened_at = now(), updated_at = now()
      where take_id = tk and branch = p_branch and status = 'submitted';
    get diagnostics n = row_count;
  end if;
  return n;
end $$;

-- payload: {meta:{...}, byBr:{branch:[[code,batch,qty,cost,sloc],...]}, descs:{code:desc}}
create or replace function test.admin_load_mb52(p_token text, p_payload jsonb)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare tk uuid := test_private.cur_take(); b text; n int := 0;
begin
  perform test_private.need_admin(p_token);
  insert into test.mb52_meta (take_id, data, loaded_at) values (tk, coalesce(p_payload -> 'meta', '{}'::jsonb), now())
    on conflict (take_id) do update set data = excluded.data, loaded_at = now();
  for b in select jsonb_object_keys(p_payload -> 'byBr') loop
    delete from test.sys_stock where take_id = tk and branch = b;
    insert into test.sys_stock (take_id, branch, code, batch, qty, unit_cost, sloc)
    select tk, b, r ->> 0, coalesce(r ->> 1, ''), (r ->> 2)::numeric, nullif(r ->> 3, '')::numeric, r ->> 4
    from jsonb_array_elements(p_payload -> 'byBr' -> b) r;
    n := n + 1;
  end loop;
  insert into test.skus (code, descr)
  select x.code, coalesce(p_payload -> 'descs' ->> x.code, '')
  from (select distinct code from test.sys_stock where take_id = tk) x
  on conflict (code) do update set descr = case when test.skus.descr = '' then excluded.descr else test.skus.descr end;
  insert into test.skus (code, descr)
  select d.key, d.value #>> '{}' from jsonb_each(coalesce(p_payload -> 'descs', '{}'::jsonb)) d
  on conflict (code) do update set descr = case when test.skus.descr = '' then excluded.descr else test.skus.descr end;
  return jsonb_build_object('branches', n);
end $$;

-- items: [{code, desc?, per?, perBox?}]. Only fields present are changed.
create or replace function test.admin_save_skus(p_token text, p_items jsonb)
returns int language plpgsql volatile security definer set search_path = '' as $$
declare n int;
begin
  perform test_private.need_admin(p_token);
  insert into test.skus as s (code, descr, per, per_box)
  select i ->> 'code', coalesce(i ->> 'desc', ''), nullif(i ->> 'per', '')::numeric, nullif(i ->> 'perBox', '')::numeric
  from jsonb_array_elements(p_items) i where coalesce(i ->> 'code', '') <> ''
  on conflict (code) do update set
    descr = case when excluded.descr <> '' then excluded.descr else s.descr end,
    per = coalesce(excluded.per, s.per), per_box = coalesce(excluded.per_box, s.per_box), updated_at = now();
  get diagnostics n = row_count;
  return n;
end $$;

-- Replace the branch list (PINs of kept branches stay) and the team.
create or replace function test.admin_save_team(p_token text, p_branches text[], p_team jsonb)
returns void language plpgsql volatile security definer set search_path = '' as $$
begin
  perform test_private.need_admin(p_token);
  insert into test.branches (name, active, sort)
  select b, true, ord from unnest(p_branches) with ordinality as u(b, ord) where trim(b) <> ''
  on conflict (name) do update set active = true, sort = excluded.sort;
  update test.branches set active = false where name <> all (p_branches);
  delete from test.team where true;
  insert into test.team (name, branch, role)
  select t ->> 'name', t ->> 'branch', case when t ->> 'role' = 'Counter' then 'Counter' else 'Checker' end
  from jsonb_array_elements(coalesce(p_team, '[]'::jsonb)) t
  where coalesce(t ->> 'name', '') <> '' and t ->> 'branch' = any (p_branches);
end $$;

-- pins: {branch: "1234" | ""}. Changing a PIN logs that branch's phones out.
create or replace function test.admin_save_pins(p_token text, p_pins jsonb)
returns void language plpgsql volatile security definer set search_path = '' as $$
declare b text; v text;
begin
  perform test_private.need_admin(p_token);
  for b, v in select key, value #>> '{}' from jsonb_each(p_pins) loop
    v := trim(coalesce(v, ''));
    if v <> '' and v !~ '^\d{4,6}$' then raise exception 'PIN for % must be 4-6 digits', b; end if;
    if exists (select 1 from test.branches where name = b and coalesce(pin, '') is distinct from v) then
      update test.branches set pin = nullif(v, '') where name = b;
      delete from test.tokens where kind = 'branch' and branch = b;
    end if;
  end loop;
end $$;

-- rows: [{barcode, code, uom}]
create or replace function test.admin_save_barcodes(p_token text, p_rows jsonb, p_replace boolean default false)
returns int language plpgsql volatile security definer set search_path = '' as $$
declare n int;
begin
  perform test_private.need_admin(p_token);
  if p_replace then delete from test.barcodes where true; end if;
  insert into test.barcodes (barcode, code, uom)
  select distinct on (trim(r ->> 'barcode')) trim(r ->> 'barcode'), trim(r ->> 'code'), upper(coalesce(nullif(trim(r ->> 'uom'), ''), 'PCS'))
  from jsonb_array_elements(p_rows) r
  where coalesce(trim(r ->> 'barcode'), '') <> '' and coalesce(trim(r ->> 'code'), '') <> ''
    and upper(coalesce(nullif(trim(r ->> 'uom'), ''), 'PCS')) in ('PCS', 'BOX', 'CTN')
  on conflict (barcode) do update set code = excluded.code, uom = excluded.uom, updated_at = now();
  get diagnostics n = row_count;
  return n;
end $$;

------------------------------------------------------------------ owner only
create or replace function test.owner_set_password(p_token text, p_which text, p_password text)
returns void language plpgsql volatile security definer set search_path = '' as $$
declare pw text := trim(coalesce(p_password, ''));
begin
  perform test_private.need_owner(p_token);
  if p_which not in ('finance', 'owner') then raise exception 'Bad target'; end if;
  if p_which = 'finance' and pw = '' then
    delete from test_private.secrets where key = 'finance_hash';
  else
    if length(pw) < (case when p_which = 'owner' then 8 else 6 end) then raise exception 'Password too short'; end if;
    insert into test_private.secrets (key, value) values (p_which || '_hash', extensions.crypt(pw, extensions.gen_salt('bf')))
      on conflict (key) do update set value = excluded.value, updated_at = now();
  end if;
  delete from test.tokens where kind = p_which and token <> p_token;
end $$;

-- Wipes counts of the current stock take (test data). Returns photo paths so the app can delete the files.
create or replace function test.owner_clear_counts(p_token text)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare tk uuid := test_private.cur_take(); paths jsonb; n int;
begin
  perform test_private.need_owner(p_token);
  select coalesce(jsonb_agg(p.path), '[]'::jsonb) into paths
    from test.session_photos p join test.count_sessions s on s.id = p.session_id where s.take_id = tk;
  delete from test.count_sessions where take_id = tk;
  get diagnostics n = row_count;
  delete from test.recount where take_id = tk;
  update test.stock_takes set reset_id = encode(extensions.gen_random_bytes(6), 'hex') where id = tk;
  return jsonb_build_object('sessions', n, 'paths', paths);
end $$;

-- Starts a new stock take. The old one stays for history.
create or replace function test.owner_new_take(p_token text, p_name text)
returns uuid language plpgsql volatile security definer set search_path = '' as $$
declare nid uuid;
begin
  perform test_private.need_owner(p_token);
  if coalesce(trim(p_name), '') = '' then raise exception 'Give the stock take a name'; end if;
  update test.stock_takes set closed = true where id = test_private.cur_take();
  insert into test.stock_takes (name) values (trim(p_name)) returning id into nid;
  update test.settings set value = to_jsonb(nid::text), updated_at = now() where key = 'current_take';
  return nid;
end $$;

create or replace function test.owner_set_take(p_token text, p_take uuid)
returns void language plpgsql volatile security definer set search_path = '' as $$
begin
  perform test_private.need_owner(p_token);
  if not exists (select 1 from test.stock_takes where id = p_take) then raise exception 'Unknown stock take'; end if;
  update test.settings set value = to_jsonb(p_take::text), updated_at = now() where key = 'current_take';
end $$;

-- Full backup of everything (Free plan has no automatic backups).
create or replace function test.owner_backup(p_token text)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
begin
  perform test_private.need_owner(p_token);
  return jsonb_build_object(
    'exportedAt', now(),
    'settings', (select jsonb_agg(to_jsonb(x)) from test.settings x),
    'stock_takes', (select jsonb_agg(to_jsonb(x)) from test.stock_takes x),
    'branches', (select jsonb_agg(to_jsonb(x)) from test.branches x),
    'team', (select jsonb_agg(to_jsonb(x)) from test.team x),
    'skus', (select jsonb_agg(to_jsonb(x)) from test.skus x),
    'barcodes', (select jsonb_agg(to_jsonb(x)) from test.barcodes x),
    'sys_stock', (select jsonb_agg(to_jsonb(x)) from test.sys_stock x),
    'mb52_meta', (select jsonb_agg(to_jsonb(x)) from test.mb52_meta x),
    'count_sessions', (select jsonb_agg(to_jsonb(x)) from test.count_sessions x),
    'recount', (select jsonb_agg(to_jsonb(x)) from test.recount x),
    'session_photos', (select jsonb_agg(to_jsonb(x)) from test.session_photos x));
end $$;

------------------------------------------------------------------ grants
revoke execute on all functions in schema test from public, anon, authenticated;
revoke execute on all functions in schema test_private from public, anon, authenticated;
grant usage on schema test to anon, authenticated;
grant execute on function
  test.public_config(), test.public_dashboard(),
  test.pin_login(text, text), test.admin_login(text), test.owner_bootstrap(text, text), test.logout(text), test.whoami(text[]),
  test.counter_master(text), test.counter_branch(text, text), test.counter_sync(text[], text),
  test.counter_start(text, text, text, text, jsonb), test.counter_save(text, text, uuid, jsonb), test.counter_submit(text, text, uuid, jsonb),
  test.admin_load(text, uuid), test.admin_settings(text, jsonb), test.admin_reopen(text, uuid), test.admin_send_recount(text, text, text[]),
  test.admin_load_mb52(text, jsonb), test.admin_save_skus(text, jsonb), test.admin_save_team(text, text[], jsonb),
  test.admin_save_pins(text, jsonb), test.admin_save_barcodes(text, jsonb, boolean),
  test.owner_set_password(text, text, text), test.owner_clear_counts(text), test.owner_new_take(text, text),
  test.owner_set_take(text, uuid), test.owner_backup(text)
to anon, authenticated;
alter default privileges in schema test revoke execute on functions from public, anon, authenticated;

-- ===== 003_nodate_batch.sql
-- Show a "No date" batch row to counters when SAP has stock without a batch for that SKU.
create or replace function test.counter_branch(p_token text, p_branch text)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare tk uuid := test_private.cur_take();
begin
  perform test_private.need_branch(p_token, p_branch);
  return jsonb_build_object(
    'branch', p_branch,
    'codes', coalesce((select jsonb_agg(distinct code) from test.sys_stock where take_id = tk and branch = p_branch), '[]'::jsonb),
    'batches', coalesce((select jsonb_object_agg(code, bs) from (
        select code, jsonb_agg(distinct test_private.month_of(batch)) as bs
        from test.sys_stock where take_id = tk and branch = p_branch group by code) x), '{}'::jsonb),
    'recount', coalesce((select to_jsonb(items) from test.recount where take_id = tk and branch = p_branch), '[]'::jsonb));
end $$;

-- ===== 004a_new_pin_add_branches.sql
-- New branches get a random 4-digit PIN automatically (unique among branches).
create or replace function test_private.new_pin()
returns text language plpgsql volatile set search_path = '' as $$
declare p text;
begin
  loop
    p := (1000 + floor(random() * 9000))::int::text;
    exit when not exists (select 1 from test.branches where pin = p);
  end loop;
  return p;
end $$;
revoke execute on function test_private.new_pin() from public, anon, authenticated;

-- Add branches without touching the team (used when MB52 has new branch names).
create or replace function test.admin_add_branches(p_token text, p_branches text[])
returns int language plpgsql volatile security definer set search_path = '' as $$
declare b text; n int := 0; mx int;
begin
  perform test_private.need_admin(p_token);
  select coalesce(max(sort), 0) into mx from test.branches;
  foreach b in array p_branches loop
    if trim(b) = '' then continue; end if;
    if exists (select 1 from test.branches where name = trim(b)) then
      update test.branches set active = true where name = trim(b);
    else
      mx := mx + 1; n := n + 1;
      insert into test.branches (name, active, sort, pin) values (trim(b), true, mx, test_private.new_pin());
    end if;
  end loop;
  return n;
end $$;
revoke execute on function test.admin_add_branches(text, text[]) from public;
grant execute on function test.admin_add_branches(text, text[]) to anon, authenticated;

-- ===== 005_status_scope_plants.sql
-- Stock take lifecycle (draft → open → closed), Total/Partial scope, login with plant code.

alter table test.stock_takes add column if not exists status text not null default 'draft' check (status in ('draft', 'open', 'closed'));
alter table test.stock_takes add column if not exists scope text not null default 'total' check (scope in ('total', 'partial'));
alter table test.stock_takes add column if not exists skus text[] not null default '{}';
alter table test.stock_takes add column if not exists opened_at timestamptz;
alter table test.stock_takes add column if not exists closed_at timestamptz;
update test.stock_takes set status = case when closed then 'closed' else 'draft' end;
alter table test.branches add column if not exists plants text[] not null default '{}';

------------------------------------------------------------------ helpers
create or replace function test_private.cur()
returns test.stock_takes language sql stable set search_path = '' as $$
  select * from test.stock_takes where id = test_private.cur_take()
$$;

create or replace function test_private.take_json(t test.stock_takes)
returns jsonb language sql stable set search_path = '' as $$
  select jsonb_build_object('id', t.id, 'name', t.name, 'status', t.status, 'closed', t.status = 'closed',
    'scope', t.scope, 'skuCount', coalesce(array_length(t.skus, 1), 0), 'resetId', t.reset_id,
    'startedAt', t.started_at, 'openedAt', t.opened_at, 'closedAt', t.closed_at)
$$;

-- system stock of a take, limited to the partial SKU list when the take is partial
create or replace function test_private.scoped_sys(p_take uuid)
returns setof test.sys_stock language sql stable set search_path = '' as $$
  select s.* from test.sys_stock s join test.stock_takes t on t.id = s.take_id
  where s.take_id = p_take and (t.scope = 'total' or s.code = any (t.skus))
$$;

------------------------------------------------------------------ variance: system side limited to scope
create or replace function test_private.variance(p_take uuid)
returns table (branch text, code text, batch text, sys numeric, cost numeric, ops_q numeric, fin_q numeric,
               status text, phys numeric, v numeric, vv numeric, sku_flag text, sku_pct numeric)
language sql stable set search_path = '' as $$
with sy as (
  select s.branch, s.code, test_private.month_of(s.batch) as batch, sum(s.qty) as sys, max(nullif(s.unit_cost, 0)) as cost
  from test_private.scoped_sys(p_take) s group by 1, 2, 3
), cl as (
  select cs.branch, cs.role, e.value ->> 'code' as code, test_private.month_of(coalesce(e.value ->> 'batch', '')) as batch,
         sum(coalesce((e.value ->> 'ctn')::numeric, 0)) as ctn,
         sum(coalesce((e.value ->> 'box')::numeric, 0)) as box,
         sum(coalesce((e.value ->> 'pcs')::numeric, 0)) as pcs
  from test.count_sessions cs
  cross join lateral jsonb_each(coalesce(cs.data -> 'lines', '{}'::jsonb)) e
  where cs.take_id = p_take and test_private.line_has_qty(e.value)
  group by 1, 2, 3, 4
), pc as (
  select cl.*, case when (cl.ctn <> 0 and coalesce(k.per, 0) = 0) or (cl.box <> 0 and coalesce(k.per_box, 0) = 0) then null
                    else cl.pcs + cl.ctn * coalesce(k.per, 0) + cl.box * coalesce(k.per_box, 0) end as q
  from cl left join test.skus k on k.code = cl.code
), keys as (
  select sy.branch, sy.code, sy.batch from sy union select pc.branch, pc.code, pc.batch from pc
), j as (
  select k.branch, k.code, k.batch, sy.sys, sy.cost,
         o.code is not null as ops_has, o.q as ops_q0, f.code is not null as fin_has, f.q as fin_q0
  from keys k
  left join sy on sy.branch = k.branch and sy.code = k.code and sy.batch = k.batch
  left join pc o on o.role = 'ops' and o.branch = k.branch and o.code = k.code and o.batch = k.batch
  left join pc f on f.role = 'fin' and f.branch = k.branch and f.code = k.code and f.batch = k.batch
), z as (
  select j.*,
    case when not ops_has and fin_has and fin_q0 = 0 then true else ops_has end as co,
    case when not ops_has and fin_has and fin_q0 = 0 then 0 else ops_q0 end as oq,
    case when not fin_has and ops_has and ops_q0 = 0 then true else fin_has end as cf,
    case when not fin_has and ops_has and ops_q0 = 0 then 0 else fin_q0 end as fq,
    coalesce(j.cost, max(j.cost) over (partition by j.branch, j.code)) as cost2
  from j
), st as (
  select z.*,
    case when not co and not cf then 'NOT COUNTED'
         when (co and oq is null) or (cf and fq is null) then 'NEEDS PCS FACTOR'
         when not cf then 'WAITING FINANCE'
         when not co then 'WAITING OPS'
         when abs(oq - fq) < 1e-9 then 'MATCH' else 'RECOUNT' end as status
  from z
), g as (
  select st.*,
    sum(coalesce(st.sys, 0)) over w as g_sys,
    sum(case when st.status = 'MATCH' then st.oq else 0 end) over w as g_phys,
    bool_or(st.status = 'MATCH') over w as g_cnt,
    bool_or(st.status not in ('MATCH', 'NOT COUNTED')) over w as g_pend
  from st window w as (partition by st.branch, st.code)
)
select g.branch, g.code, g.batch, g.sys, g.cost2,
  case when g.co then g.oq end, case when g.cf then g.fq end, g.status,
  case when g.status = 'MATCH' then g.oq end,
  case when g.status = 'MATCH' then g.oq - coalesce(g.sys, 0) end,
  case when g.status = 'MATCH' and g.cost2 is not null then (g.oq - coalesce(g.sys, 0)) * g.cost2 end,
  case when g.g_pend then 'PENDING'
       when not g.g_cnt then 'NOT COUNTED'
       when g.g_sys = 0 then case when g.g_phys <> 0 then 'NOT IN SYSTEM' else 'OK' end
       when abs((g.g_phys - g.g_sys) / g.g_sys) <= coalesce((test_private.setting('tolerance') #>> '{}')::numeric, 2) / 100 + 1e-12
         then case when abs(g.g_phys - g.g_sys) < 1e-9 then 'OK' else 'WITHIN' end
       else 'OVER' end,
  case when not g.g_pend and g.g_cnt and g.g_sys <> 0 then (g.g_phys - g.g_sys) / g.g_sys end
from g
$$;

------------------------------------------------------------------ public
create or replace function test.public_config()
returns jsonb language sql stable security definer set search_path = '' as $$
  select jsonb_build_object(
    'title', test_private.setting('title'),
    'branches', coalesce((select jsonb_agg(b.name order by b.sort, b.name) from test.branches b where b.active), '[]'::jsonb),
    'take', (select test_private.take_json(t) from test.stock_takes t where t.id = test_private.cur_take()),
    'photoMin', test_private.setting('photo_min'), 'photoMax', test_private.setting('photo_max'),
    'photoRoles', test_private.setting('photo_roles'),
    'ownerReady', exists (select 1 from test_private.secrets where key = 'owner_hash'),
    'financeReady', exists (select 1 from test_private.secrets where key = 'finance_hash'))
$$;

create or replace function test.public_dashboard()
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare
  tk test.stock_takes;
  lvl text := coalesce(test_private.setting('dash_level') #>> '{}', 'progress');
  show_var boolean;
  res jsonb;
begin
  tk := test_private.cur();
  show_var := lvl in ('qty', 'value') and tk.status = 'closed';
  with br as (select name, sort from test.branches where active),
  ses as (select s.branch, s.role, s.status, s.updated_at, s.data from test.count_sessions s where s.take_id = tk.id),
  ss as (select * from test_private.scoped_sys(tk.id)),
  exp as (select ss.branch, count(distinct ss.code) as n from ss group by 1),
  done as (
    select s.branch, s.role, count(distinct e.value ->> 'code') as n
    from ses s cross join lateral jsonb_each(coalesce(s.data -> 'lines', '{}'::jsonb)) e
    where test_private.line_has_qty(e.value)
      and exists (select 1 from ss x where x.branch = s.branch and x.code = e.value ->> 'code')
    group by 1, 2),
  var as (select * from test_private.variance(tk.id) where show_var),
  vb as (
    select v.branch,
      count(*) filter (where v.status = 'MATCH') as l_match,
      count(*) filter (where v.status = 'RECOUNT') as l_recount,
      count(*) filter (where v.status like 'WAITING%' or v.status = 'NEEDS PCS FACTOR') as l_wait,
      count(distinct v.code) filter (where v.sku_flag = 'OVER') as sku_over,
      count(distinct v.code) filter (where v.sku_flag in ('OK', 'WITHIN')) as sku_ok,
      sum(v.sys) as sys_q, sum(v.phys) as phys_q, sum(v.v) as var_q, sum(v.vv) as var_rm,
      sum(coalesce(v.sys, 0) * coalesce(v.cost, 0)) as sys_rm
    from var v group by 1)
  select jsonb_build_object(
    'title', test_private.setting('title'), 'take', tk.name, 'status', tk.status, 'closed', tk.status = 'closed',
    'scope', tk.scope, 'skuCount', coalesce(array_length(tk.skus, 1), 0),
    'level', lvl, 'showVariance', show_var, 'generatedAt', now(),
    'branches', coalesce(jsonb_agg(jsonb_build_object(
      'branch', br.name,
      'ops', case when not exists (select 1 from ses where ses.branch = br.name and role = 'ops') then 'not_started'
                  when (select bool_and(status = 'submitted') from ses where ses.branch = br.name and role = 'ops') then 'submitted' else 'counting' end,
      'fin', case when not exists (select 1 from ses where ses.branch = br.name and role = 'fin') then 'not_started'
                  when (select bool_and(status = 'submitted') from ses where ses.branch = br.name and role = 'fin') then 'submitted' else 'counting' end,
      'expected', coalesce(exp.n, 0),
      'opsDone', coalesce((select n from done where done.branch = br.name and role = 'ops'), 0),
      'finDone', coalesce((select n from done where done.branch = br.name and role = 'fin'), 0),
      'updatedAt', (select max(updated_at) from ses where ses.branch = br.name),
      'variance', case when show_var then jsonb_build_object(
          'match', coalesce(vb.l_match, 0), 'recount', coalesce(vb.l_recount, 0), 'waiting', coalesce(vb.l_wait, 0),
          'skuOver', coalesce(vb.sku_over, 0), 'skuOk', coalesce(vb.sku_ok, 0),
          'sysQ', vb.sys_q, 'physQ', vb.phys_q, 'varQ', vb.var_q,
          'varRM', case when lvl = 'value' then vb.var_rm end, 'sysRM', case when lvl = 'value' then vb.sys_rm end) end
    ) order by br.sort, br.name) filter (where exp.n > 0 or tk.status = 'draft' or exists (select 1 from ses where ses.branch = br.name)), '[]'::jsonb))
  into res
  from br left join exp on exp.branch = br.name left join vb on vb.branch = br.name
  group by ();
  return res;
end $$;

-- Counter login with the branch's SAP plant code (from MB52).
create or replace function test.plant_login(p_code text)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare b test.branches; c text := trim(coalesce(p_code, ''));
begin
  perform test_private.too_many('plant');
  select * into b from test.branches where active and c = any (plants) limit 1;
  if not found then
    insert into test.login_attempts (key, ok) values ('plant', false);
    return jsonb_build_object('ok', false);
  end if;
  return jsonb_build_object('ok', true, 'token', test_private.new_token('branch', b.name, 30), 'branch', b.name, 'plant', c,
    'take', (select test_private.take_json(t) from test.stock_takes t where t.id = test_private.cur_take()));
end $$;

------------------------------------------------------------------ counter (scope + status)
create or replace function test.counter_branch(p_token text, p_branch text)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare tk uuid := test_private.cur_take();
begin
  perform test_private.need_branch(p_token, p_branch);
  return jsonb_build_object(
    'branch', p_branch,
    'codes', coalesce((select jsonb_agg(distinct code) from test_private.scoped_sys(tk) where branch = p_branch), '[]'::jsonb),
    'batches', coalesce((select jsonb_object_agg(code, bs) from (
        select code, jsonb_agg(distinct test_private.month_of(batch)) as bs
        from test_private.scoped_sys(tk) where branch = p_branch group by code) x), '{}'::jsonb),
    'recount', coalesce((select to_jsonb(items) from test.recount where take_id = tk and branch = p_branch), '[]'::jsonb));
end $$;

create or replace function test.counter_sync(p_tokens text[], p_device text)
returns jsonb language sql stable security definer set search_path = '' as $$
  with tk as (select * from test.stock_takes where id = test_private.cur_take()),
  ok as (select t.kind, t.branch from test.tokens t where t.token = any (p_tokens) and t.expires_at > now())
  select jsonb_build_object(
    'take', (select test_private.take_json(tk) from tk),
    'sessions', coalesce((select jsonb_agg(test_private.session_json(s)) from test.count_sessions s, tk
        where s.take_id = tk.id and s.device_id = p_device
          and (exists (select 1 from ok where kind in ('owner', 'finance')) or s.branch in (select branch from ok))), '[]'::jsonb),
    'recount', coalesce((select jsonb_object_agg(r.branch, to_jsonb(r.items)) from test.recount r, tk
        where r.take_id = tk.id and (exists (select 1 from ok where kind in ('owner', 'finance')) or r.branch in (select branch from ok))), '{}'::jsonb))
$$;

create or replace function test.counter_start(p_token text, p_device text, p_branch text, p_role text, p_data jsonb)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare k text := test_private.need_branch(p_token, p_branch); tk test.stock_takes; s test.count_sessions;
begin
  tk := test_private.cur();
  if tk.status = 'draft' and k = 'branch' then raise exception 'NOT OPEN: Counting hasn''t started yet. Your admin will open it.'; end if;
  if tk.status = 'closed' and k = 'branch' then raise exception 'CLOSED: Counting is closed.'; end if;
  if p_role not in ('ops', 'fin') then raise exception 'Bad role'; end if;
  if k <> 'owner' and exists (select 1 from test.count_sessions x where x.take_id = tk.id and x.device_id = p_device
       and x.branch = p_branch and x.role <> p_role and test_private.has_qty(x.data)) then
    raise exception 'NOT ALLOWED: this phone already has a % count for %. Ops and Finance must count on different phones so the two counts stay independent.',
      case when p_role = 'ops' then 'Finance' else 'Ops' end, p_branch;
  end if;
  insert into test.count_sessions (take_id, device_id, branch, role, data)
  values (tk.id, p_device, p_branch, p_role, coalesce(p_data, '{}'::jsonb))
  on conflict (take_id, device_id, branch, role) do update
    set data = test.count_sessions.data || jsonb_build_object('member', excluded.data -> 'member', 'names', excluded.data -> 'names', 'countedBy', excluded.data -> 'countedBy'),
        updated_at = now()
  returning * into s;
  return test_private.session_json(s);
end $$;

create or replace function test.counter_save(p_token text, p_device text, p_id uuid, p_data jsonb)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare s test.count_sessions; k text; st text;
begin
  select * into s from test.count_sessions where id = p_id;
  if not found then raise exception 'GONE: this count was cleared by the owner.'; end if;
  k := test_private.need_branch(p_token, s.branch);
  if s.device_id <> p_device and k = 'branch' then raise exception 'Not your count'; end if;
  select t.status into st from test.stock_takes t where t.id = s.take_id;
  if s.status = 'submitted' or (st <> 'open' and k = 'branch') or s.take_id <> test_private.cur_take() then
    return jsonb_build_object('ok', false, 'session', test_private.session_json(s), 'closed', st <> 'open');
  end if;
  update test.count_sessions set data = p_data, updated_at = now() where id = p_id returning * into s;
  return jsonb_build_object('ok', true, 'session', test_private.session_json(s));
end $$;

create or replace function test.counter_submit(p_token text, p_device text, p_id uuid, p_data jsonb)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare s test.count_sessions; k text; n int; mn int; st text;
begin
  select * into s from test.count_sessions where id = p_id;
  if not found then raise exception 'GONE: this count was cleared by the owner.'; end if;
  k := test_private.need_branch(p_token, s.branch);
  if s.device_id <> p_device and k = 'branch' then raise exception 'Not your count'; end if;
  select t.status into st from test.stock_takes t where t.id = s.take_id;
  if st <> 'open' and k = 'branch' then raise exception 'CLOSED: Counting is closed.'; end if;
  if s.status = 'submitted' then return jsonb_build_object('ok', true, 'session', test_private.session_json(s)); end if;
  mn := coalesce((test_private.setting('photo_min') #>> '{}')::int, 0);
  select count(*) into n from test.session_photos where session_id = p_id;
  if test_private.setting('photo_roles') ? s.role and n < mn then
    raise exception 'PHOTOS: add at least % warehouse photo(s) before submitting (now %).', mn, n;
  end if;
  update test.count_sessions set data = p_data, status = 'submitted', submitted_at = now(), updated_at = now()
    where id = p_id returning * into s;
  return jsonb_build_object('ok', true, 'session', test_private.session_json(s));
end $$;

------------------------------------------------------------------ admin
create or replace function test.admin_load(p_token text, p_take uuid default null)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare k text := test_private.need_admin(p_token); tk uuid := coalesce(p_take, test_private.cur_take());
begin
  return jsonb_build_object(
    'kind', k,
    'settings', (select jsonb_object_agg(key, value) from test.settings),
    'takes', (select jsonb_agg(test_private.take_json(t) order by t.started_at desc) from test.stock_takes t),
    'take', tk, 'current', test_private.cur_take(),
    'takeInfo', (select test_private.take_json(t) || jsonb_build_object('skus', to_jsonb(t.skus)) from test.stock_takes t where t.id = tk),
    'branches', coalesce((select jsonb_agg(jsonb_build_object('name', name, 'pin', coalesce(pin, ''), 'plants', to_jsonb(plants), 'active', active) order by sort, name) from test.branches), '[]'::jsonb),
    'team', coalesce((select jsonb_agg(jsonb_build_object('name', name, 'branch', branch, 'role', role) order by branch, name) from test.team), '[]'::jsonb),
    'skus', coalesce((select jsonb_agg(jsonb_build_object('code', code, 'desc', descr, 'per', per, 'perBox', per_box) order by code) from test.skus), '[]'::jsonb),
    'barcodeCount', (select count(*) from test.barcodes),
    'sessions', coalesce((select jsonb_agg(test_private.session_json(s) order by s.branch, s.role, s.started_at) from test.count_sessions s where s.take_id = tk), '[]'::jsonb),
    'sys', coalesce((select jsonb_object_agg(branch, rows) from (
        select branch, jsonb_agg(jsonb_build_array(code, batch, qty, coalesce(unit_cost, 0), coalesce(sloc, '')) order by code, batch) as rows
        from test_private.scoped_sys(tk) group by branch) x), '{}'::jsonb),
    'sysAllCodes', coalesce((select jsonb_agg(distinct code) from test.sys_stock where take_id = tk), '[]'::jsonb),
    'meta', (select data || jsonb_build_object('loadedAt', loaded_at) from test.mb52_meta where take_id = tk),
    'recount', coalesce((select jsonb_object_agg(branch, to_jsonb(items)) from test.recount where take_id = tk), '{}'::jsonb),
    'financeReady', exists (select 1 from test_private.secrets where key = 'finance_hash'));
end $$;

-- Create or edit the draft stock take. A new draft can only start when nothing is open.
create or replace function test.admin_draft(p_token text, p_name text, p_scope text, p_skus text[])
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare t test.stock_takes; nid uuid;
begin
  perform test_private.need_admin(p_token);
  if coalesce(trim(p_name), '') = '' then raise exception 'Give the stock take a name'; end if;
  if p_scope not in ('total', 'partial') then raise exception 'Bad type'; end if;
  t := test_private.cur();
  if t.status = 'open' then raise exception 'OPEN: close the current stock take first.'; end if;
  if t.status = 'draft' then
    update test.stock_takes set name = trim(p_name), scope = p_scope, skus = coalesce(p_skus, '{}') where id = t.id returning * into t;
  else
    insert into test.stock_takes (name, scope, skus, status) values (trim(p_name), p_scope, coalesce(p_skus, '{}'), 'draft') returning * into t;
    update test.settings set value = to_jsonb(t.id::text), updated_at = now() where key = 'current_take';
  end if;
  return test_private.take_json(t);
end $$;

-- draft → open (needs MB52, and SKUs if partial); open → closed; closed → open (reopen).
create or replace function test.admin_set_status(p_token text, p_status text)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare t test.stock_takes := test_private.cur();
begin
  perform test_private.need_admin(p_token);
  if p_status = 'open' then
    if not exists (select 1 from test_private.scoped_sys(t.id)) then
      raise exception 'Upload the MB52 first%', case when t.scope = 'partial' then ' (and check the picked SKUs are in it)' else '' end;
    end if;
    if t.scope = 'partial' and coalesce(array_length(t.skus, 1), 0) = 0 then raise exception 'Pick at least one SKU'; end if;
    update test.stock_takes set status = 'open', closed = false, opened_at = coalesce(opened_at, now()), closed_at = null where id = t.id returning * into t;
  elsif p_status = 'closed' then
    if t.status <> 'open' then raise exception 'Only an open stock take can be closed'; end if;
    update test.stock_takes set status = 'closed', closed = true, closed_at = now() where id = t.id returning * into t;
  else
    raise exception 'Bad status';
  end if;
  return test_private.take_json(t);
end $$;

create or replace function test.admin_settings(p_token text, p_patch jsonb)
returns void language plpgsql volatile security definer set search_path = '' as $$
declare k text; v jsonb;
begin
  perform test_private.need_admin(p_token);
  for k, v in select * from jsonb_each(p_patch) loop
    if k in ('title', 'tolerance', 'photo_min', 'photo_max', 'photo_roles', 'dash_level') or k like 'x_%' then
      if k = 'tolerance' and ((v #>> '{}')::numeric < 0 or (v #>> '{}')::numeric > 100) then raise exception 'Tolerance must be 0-100'; end if;
      if k = 'dash_level' and (v #>> '{}') not in ('progress', 'qty', 'value') then raise exception 'Bad dashboard level'; end if;
      insert into test.settings (key, value) values (k, v) on conflict (key) do update set value = excluded.value, updated_at = now();
    else
      raise exception 'Unknown setting %', k;
    end if;
  end loop;
end $$;

-- MB52 also records each branch's plant code(s), used for counter login.
create or replace function test.admin_load_mb52(p_token text, p_payload jsonb)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare tk uuid := test_private.cur_take(); b text; n int := 0; pl jsonb;
begin
  perform test_private.need_admin(p_token);
  if (test_private.cur()).status = 'closed' then raise exception 'This stock take is closed. Start a new one first.'; end if;
  insert into test.mb52_meta (take_id, data, loaded_at) values (tk, coalesce(p_payload -> 'meta', '{}'::jsonb), now())
    on conflict (take_id) do update set data = excluded.data, loaded_at = now();
  for b in select jsonb_object_keys(p_payload -> 'byBr') loop
    delete from test.sys_stock where take_id = tk and branch = b;
    insert into test.sys_stock (take_id, branch, code, batch, qty, unit_cost, sloc)
    select tk, b, r ->> 0, coalesce(r ->> 1, ''), (r ->> 2)::numeric, nullif(r ->> 3, '')::numeric, r ->> 4
    from jsonb_array_elements(p_payload -> 'byBr' -> b) r;
    n := n + 1;
  end loop;
  for b, pl in select key, value from jsonb_each(coalesce(p_payload -> 'plants', '{}'::jsonb)) loop
    update test.branches set plants = array(select distinct x from unnest(plants || array(select jsonb_array_elements_text(pl))) x where x <> '')
      where name = b;
  end loop;
  insert into test.skus (code, descr)
  select d.key, d.value #>> '{}' from jsonb_each(coalesce(p_payload -> 'descs', '{}'::jsonb)) d
  on conflict (code) do update set descr = case when test.skus.descr = '' then excluded.descr else test.skus.descr end;
  insert into test.skus (code, descr)
  select distinct s.code, '' from test.sys_stock s where s.take_id = tk
  on conflict (code) do nothing;
  return jsonb_build_object('branches', n);
end $$;

revoke execute on function test.pin_login(text, text) from anon, authenticated;
revoke execute on function test.owner_new_take(text, text) from anon, authenticated;
grant execute on function test.plant_login(text), test.admin_draft(text, text, text, text[]), test.admin_set_status(text, text) to anon, authenticated;
revoke execute on function test_private.cur(), test_private.take_json(test.stock_takes), test_private.scoped_sys(uuid) from public, anon, authenticated;

-- ===== 006_count_mode.sql
-- Count mode per stock take: 'double' (Ops and Finance count separately and must match) or
-- 'single' (one team's count is the agreed count; if both teams count a line they must still match).

alter table test.stock_takes add column if not exists mode text not null default 'double' check (mode in ('double', 'single'));

create or replace function test_private.take_json(t test.stock_takes)
returns jsonb language sql stable set search_path = '' as $$
  select jsonb_build_object('id', t.id, 'name', t.name, 'status', t.status, 'closed', t.status = 'closed',
    'scope', t.scope, 'mode', t.mode, 'skuCount', coalesce(array_length(t.skus, 1), 0), 'resetId', t.reset_id,
    'startedAt', t.started_at, 'openedAt', t.opened_at, 'closedAt', t.closed_at)
$$;

create or replace function test_private.variance(p_take uuid)
returns table (branch text, code text, batch text, sys numeric, cost numeric, ops_q numeric, fin_q numeric,
               status text, phys numeric, v numeric, vv numeric, sku_flag text, sku_pct numeric)
language sql stable set search_path = '' as $$
with sy as (
  select s.branch, s.code, test_private.month_of(s.batch) as batch, sum(s.qty) as sys, max(nullif(s.unit_cost, 0)) as cost
  from test_private.scoped_sys(p_take) s group by 1, 2, 3
), md as (
  select coalesce((select mode = 'single' from test.stock_takes where id = p_take), false) as single
), cl as (
  select cs.branch, cs.role, e.value ->> 'code' as code, test_private.month_of(coalesce(e.value ->> 'batch', '')) as batch,
         sum(coalesce((e.value ->> 'ctn')::numeric, 0)) as ctn,
         sum(coalesce((e.value ->> 'box')::numeric, 0)) as box,
         sum(coalesce((e.value ->> 'pcs')::numeric, 0)) as pcs
  from test.count_sessions cs
  cross join lateral jsonb_each(coalesce(cs.data -> 'lines', '{}'::jsonb)) e
  where cs.take_id = p_take and test_private.line_has_qty(e.value)
  group by 1, 2, 3, 4
), pc as (
  select cl.*, case when (cl.ctn <> 0 and coalesce(k.per, 0) = 0) or (cl.box <> 0 and coalesce(k.per_box, 0) = 0) then null
                    else cl.pcs + cl.ctn * coalesce(k.per, 0) + cl.box * coalesce(k.per_box, 0) end as q
  from cl left join test.skus k on k.code = cl.code
), keys as (
  select sy.branch, sy.code, sy.batch from sy union select pc.branch, pc.code, pc.batch from pc
), j as (
  select k.branch, k.code, k.batch, sy.sys, sy.cost,
         o.code is not null as ops_has, o.q as ops_q0, f.code is not null as fin_has, f.q as fin_q0
  from keys k
  left join sy on sy.branch = k.branch and sy.code = k.code and sy.batch = k.batch
  left join pc o on o.role = 'ops' and o.branch = k.branch and o.code = k.code and o.batch = k.batch
  left join pc f on f.role = 'fin' and f.branch = k.branch and f.code = k.code and f.batch = k.batch
), z as (
  select j.*,
    case when not ops_has and fin_has and fin_q0 = 0 then true else ops_has end as co,
    case when not ops_has and fin_has and fin_q0 = 0 then 0 else ops_q0 end as oq,
    case when not fin_has and ops_has and ops_q0 = 0 then true else fin_has end as cf,
    case when not fin_has and ops_has and ops_q0 = 0 then 0 else fin_q0 end as fq,
    coalesce(j.cost, max(j.cost) over (partition by j.branch, j.code)) as cost2, md.single
  from j cross join md
), st as (
  select z.*,
    case when not co and not cf then 'NOT COUNTED'
         when (co and oq is null) or (cf and fq is null) then 'NEEDS PCS FACTOR'
         when single and not (co and cf) then 'MATCH'
         when not cf then 'WAITING FINANCE'
         when not co then 'WAITING OPS'
         when abs(oq - fq) < 1e-9 then 'MATCH' else 'RECOUNT' end as status,
    case when co then oq else fq end as aq
  from z
), g as (
  select st.*,
    sum(coalesce(st.sys, 0)) over w as g_sys,
    sum(case when st.status = 'MATCH' then st.aq else 0 end) over w as g_phys,
    bool_or(st.status = 'MATCH') over w as g_cnt,
    bool_or(st.status not in ('MATCH', 'NOT COUNTED')) over w as g_pend
  from st window w as (partition by st.branch, st.code)
)
select g.branch, g.code, g.batch, g.sys, g.cost2,
  case when g.co then g.oq end, case when g.cf then g.fq end, g.status,
  case when g.status = 'MATCH' then g.aq end,
  case when g.status = 'MATCH' then g.aq - coalesce(g.sys, 0) end,
  case when g.status = 'MATCH' and g.cost2 is not null then (g.aq - coalesce(g.sys, 0)) * g.cost2 end,
  case when g.g_pend then 'PENDING'
       when not g.g_cnt then 'NOT COUNTED'
       when g.g_sys = 0 then case when g.g_phys <> 0 then 'NOT IN SYSTEM' else 'OK' end
       when abs((g.g_phys - g.g_sys) / g.g_sys) <= coalesce((test_private.setting('tolerance') #>> '{}')::numeric, 2) / 100 + 1e-12
         then case when abs(g.g_phys - g.g_sys) < 1e-9 then 'OK' else 'WITHIN' end
       else 'OVER' end,
  case when not g.g_pend and g.g_cnt and g.g_sys <> 0 then (g.g_phys - g.g_sys) / g.g_sys end
from g
$$;

create or replace function test.public_dashboard()
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare
  tk test.stock_takes;
  lvl text := coalesce(test_private.setting('dash_level') #>> '{}', 'progress');
  show_var boolean;
  res jsonb;
begin
  tk := test_private.cur();
  show_var := lvl in ('qty', 'value') and tk.status = 'closed';
  with br as (select name, sort from test.branches where active),
  ses as (select s.branch, s.role, s.status, s.updated_at, s.data from test.count_sessions s where s.take_id = tk.id),
  ss as (select * from test_private.scoped_sys(tk.id)),
  exp as (select ss.branch, count(distinct ss.code) as n from ss group by 1),
  done as (
    select s.branch, s.role, count(distinct e.value ->> 'code') as n
    from ses s cross join lateral jsonb_each(coalesce(s.data -> 'lines', '{}'::jsonb)) e
    where test_private.line_has_qty(e.value)
      and exists (select 1 from ss x where x.branch = s.branch and x.code = e.value ->> 'code')
    group by 1, 2),
  var as (select * from test_private.variance(tk.id) where show_var),
  vb as (
    select v.branch,
      count(*) filter (where v.status = 'MATCH') as l_match,
      count(*) filter (where v.status = 'RECOUNT') as l_recount,
      count(*) filter (where v.status like 'WAITING%' or v.status = 'NEEDS PCS FACTOR') as l_wait,
      count(distinct v.code) filter (where v.sku_flag = 'OVER') as sku_over,
      count(distinct v.code) filter (where v.sku_flag in ('OK', 'WITHIN')) as sku_ok,
      sum(v.sys) as sys_q, sum(v.phys) as phys_q, sum(v.v) as var_q, sum(v.vv) as var_rm,
      sum(coalesce(v.sys, 0) * coalesce(v.cost, 0)) as sys_rm
    from var v group by 1)
  select jsonb_build_object(
    'title', test_private.setting('title'), 'take', tk.name, 'status', tk.status, 'closed', tk.status = 'closed',
    'scope', tk.scope, 'mode', tk.mode, 'skuCount', coalesce(array_length(tk.skus, 1), 0),
    'level', lvl, 'showVariance', show_var, 'generatedAt', now(),
    'branches', coalesce(jsonb_agg(jsonb_build_object(
      'branch', br.name,
      'ops', case when not exists (select 1 from ses where ses.branch = br.name and role = 'ops') then 'not_started'
                  when (select bool_and(status = 'submitted') from ses where ses.branch = br.name and role = 'ops') then 'submitted' else 'counting' end,
      'fin', case when not exists (select 1 from ses where ses.branch = br.name and role = 'fin') then 'not_started'
                  when (select bool_and(status = 'submitted') from ses where ses.branch = br.name and role = 'fin') then 'submitted' else 'counting' end,
      'expected', coalesce(exp.n, 0),
      'opsDone', coalesce((select n from done where done.branch = br.name and role = 'ops'), 0),
      'finDone', coalesce((select n from done where done.branch = br.name and role = 'fin'), 0),
      'updatedAt', (select max(updated_at) from ses where ses.branch = br.name),
      'variance', case when show_var then jsonb_build_object(
          'match', coalesce(vb.l_match, 0), 'recount', coalesce(vb.l_recount, 0), 'waiting', coalesce(vb.l_wait, 0),
          'skuOver', coalesce(vb.sku_over, 0), 'skuOk', coalesce(vb.sku_ok, 0),
          'sysQ', vb.sys_q, 'physQ', vb.phys_q, 'varQ', vb.var_q,
          'varRM', case when lvl = 'value' then vb.var_rm end, 'sysRM', case when lvl = 'value' then vb.sys_rm end) end
    ) order by br.sort, br.name) filter (where exp.n > 0 or tk.status = 'draft' or exists (select 1 from ses where ses.branch = br.name)), '[]'::jsonb))
  into res
  from br left join exp on exp.branch = br.name left join vb on vb.branch = br.name
  group by ();
  return res;
end $$;

-- Set the count mode of the draft stock take (can't change once counting is open).
create or replace function test.admin_set_mode(p_token text, p_mode text)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare t test.stock_takes;
begin
  perform test_private.need_admin(p_token);
  if p_mode not in ('double', 'single') then raise exception 'Bad count mode'; end if;
  t := test_private.cur();
  if t.status <> 'draft' then raise exception 'OPEN: the count mode can only be changed before counting opens.'; end if;
  update test.stock_takes set mode = p_mode where id = t.id returning * into t;
  return test_private.take_json(t);
end $$;

revoke execute on function test.admin_set_mode(text, text) from public;
grant execute on function test.admin_set_mode(text, text) to anon, authenticated;

-- ===== 007_daily_count.sql
-- Daily cycle count (DCC).
-- Each NDD gets its own small stock take per working day (kind = 'daily'), planned automatically:
--   ABC per NDD per month (by stock value from the latest daily stock upload), monthly targets per class
--   (default A 4x, B 2x, C 1x), spread over the remaining working days, plus next-day recounts of SKUs
--   that were outside tolerance. The monthly stock take (kind = 'monthly') works as before and takes
--   precedence for a warehouse while it is open there.
-- Supervisors (plant code + PIN) review their own warehouse, add SKUs to today's list, or skip a day.

------------------------------------------------------------------ schema
alter table test.stock_takes add column if not exists kind text not null default 'monthly' check (kind in ('monthly', 'daily'));
alter table test.stock_takes add column if not exists branch text;
alter table test.stock_takes add column if not exists count_date date;
alter table test.stock_takes add column if not exists snap_id uuid;
alter table test.stock_takes add column if not exists skip_reason text;
alter table test.stock_takes add column if not exists added_skus text[] not null default '{}';
alter table test.stock_takes add column if not exists plan jsonb not null default '{}'::jsonb;
create unique index if not exists stock_takes_daily_uq on test.stock_takes (branch, count_date) where kind = 'daily';

alter table test.branches add column if not exists work_days int[] not null default '{1,2,3,4,5,6}';  -- ISO weekday, 1 = Monday
alter table test.branches add column if not exists count_from time not null default '07:00';
alter table test.branches add column if not exists count_to time not null default '10:00';
alter table test.branches add column if not exists sup_hash text;
alter table test.branches add column if not exists sup_must_change boolean not null default false;

alter table test.tokens add column if not exists sup boolean not null default false;

-- daily stock upload (one file for all plants), kept for the last 14 upload dates
create table if not exists test.snapshots (
  id uuid primary key default gen_random_uuid(),
  snap_date date not null unique,
  loaded_at timestamptz not null default now(),
  meta jsonb not null default '{}'::jsonb
);
create table if not exists test.snap_stock (
  snap_id uuid not null references test.snapshots(id) on delete cascade,
  branch text not null,
  code text not null,
  batch text not null default '',
  qty numeric not null,
  unit_cost numeric,
  sloc text,
  stype text not null default 'good' check (stype in ('good', 'bad'))   -- bad stock: later phase
);
create index if not exists snap_stock_idx on test.snap_stock (snap_id, branch, code);

create table if not exists test.sku_class (
  branch text not null,
  month date not null,
  code text not null,
  cls text not null check (cls in ('A', 'B', 'C')),
  value numeric not null default 0,
  share numeric not null default 0,
  override boolean not null default false,
  primary key (branch, month, code)
);

-- one row per SKU per closed count (daily or monthly): drives the schedule and the dashboard
create table if not exists test.count_log (
  take_id uuid not null references test.stock_takes(id) on delete cascade,
  branch text not null,
  code text not null,
  count_date date not null,
  kind text not null,
  sys_q numeric, phys_q numeric, var_q numeric, var_rm numeric,
  flag text,
  primary key (take_id, branch, code)
);
create index if not exists count_log_bcd on test.count_log (branch, code, count_date);

do $$ declare t text; begin
  foreach t in array array['snapshots', 'snap_stock', 'sku_class', 'count_log'] loop
    execute format('alter table test.%I enable row level security', t);
    execute format('revoke all on test.%I from anon, authenticated', t);
  end loop;
end $$;

insert into test.settings (key, value) values
  ('dcc_enabled', 'true'::jsonb), ('dcc_abc', '{"a": 80, "b": 95}'::jsonb), ('dcc_target', '{"A": 4, "B": 2, "C": 1}'::jsonb)
on conflict (key) do nothing;

------------------------------------------------------------------ helpers
create or replace function test_private.today()
returns date language sql stable set search_path = '' as $$
  select coalesce((select (value #>> '{}')::date from test.settings where key = 'test_today'),
                  (now() at time zone 'Asia/Kuala_Lumpur')::date)
$$;

create or replace function test_private.workdays(b test.branches, d1 date, d2 date)
returns int language sql stable set search_path = '' as $$
  select count(*)::int from generate_series(d1, d2, interval '1 day') g where extract(isodow from g)::int = any (b.work_days)
$$;

create or replace function test_private.take_json(t test.stock_takes)
returns jsonb language sql stable set search_path = '' as $$
  select jsonb_build_object('id', t.id, 'name', t.name, 'status', t.status, 'closed', t.status = 'closed',
    'scope', t.scope, 'mode', t.mode, 'skuCount', coalesce(array_length(t.skus, 1), 0), 'resetId', t.reset_id,
    'startedAt', t.started_at, 'openedAt', t.opened_at, 'closedAt', t.closed_at,
    'kind', t.kind, 'branch', t.branch, 'countDate', t.count_date, 'skipReason', t.skip_reason)
$$;

-- ABC for one warehouse and month, from one stock upload. A = SKUs making up the first 80% of stock value,
-- B = the next 15%, C = the rest (thresholds in settings). Without RM values, quantity is used instead.
create or replace function test_private.ensure_abc(p_branch text, p_month date, p_snap uuid)
returns void language plpgsql set search_path = '' as $$
declare a numeric := coalesce((test_private.setting('dcc_abc') ->> 'a')::numeric, 80) / 100;
        bb numeric := coalesce((test_private.setting('dcc_abc') ->> 'b')::numeric, 95) / 100;
begin
  if exists (select 1 from test.sku_class where branch = p_branch and month = p_month) then return; end if;
  insert into test.sku_class (branch, month, code, cls, value, share)
  with v as (
    select code, sum(qty * coalesce(unit_cost, 0)) as val, sum(qty) as q
    from test.snap_stock where snap_id = p_snap and branch = p_branch and stype = 'good'
    group by code having sum(qty) > 0
  ), t as (select sum(val) as tv, sum(q) as tq from v),
  r as (select v.code, v.val, case when t.tv > 0 then v.val / t.tv else v.q / t.tq end as sh from v, t),
  c as (select r.*, coalesce(sum(sh) over (order by sh desc, code rows between unbounded preceding and 1 preceding), 0) as before from r)
  select p_branch, p_month, code, case when before < a then 'A' when before < bb then 'B' else 'C' end, val, sh from c;
end $$;

-- Write the per-SKU result of a closed count to count_log.
create or replace function test_private.log_take(p_take uuid)
returns void language plpgsql set search_path = '' as $$
declare t test.stock_takes;
begin
  select * into t from test.stock_takes where id = p_take;
  delete from test.count_log where take_id = p_take;
  insert into test.count_log (take_id, branch, code, count_date, kind, sys_q, phys_q, var_q, var_rm, flag)
  select p_take, v.branch, v.code,
         coalesce(t.count_date, (coalesce(t.closed_at, now()) at time zone 'Asia/Kuala_Lumpur')::date), t.kind,
         sum(v.sys), sum(v.phys), sum(v.v), sum(v.vv), max(v.sku_flag)
  from test_private.variance(p_take) v
  where v.sku_flag not in ('PENDING', 'NOT COUNTED')
  group by v.branch, v.code;
end $$;

-- Plan today's list for one warehouse (or return the existing one). Returns null when there is nothing to plan:
-- not a working day, monthly stock take open there, no stock upload yet, or nothing due.
create or replace function test_private.plan_daily(p_branch text, d date)
returns test.stock_takes language plpgsql set search_path = '' as $$
declare b test.branches; t test.stock_takes; m test.stock_takes := test_private.cur(); sid uuid; mon date := date_trunc('month', d)::date;
        w int; r int; quota int; tgt jsonb := coalesce(test_private.setting('dcc_target'), '{"A":4,"B":2,"C":1}'::jsonb);
        picks text[]; trig text[]; allc text[]; pl jsonb;
begin
  select * into t from test.stock_takes where kind = 'daily' and branch = p_branch and count_date = d;
  if found then return t; end if;
  if coalesce((test_private.setting('dcc_enabled') #>> '{}')::boolean, false) is not true then return null; end if;
  select * into b from test.branches where name = p_branch and active;
  if not found or not (extract(isodow from d)::int = any (b.work_days)) then return null; end if;
  if m.status = 'open' and exists (select 1 from test_private.scoped_sys(m.id) s where s.branch = p_branch) then return null; end if;
  select id into sid from test.snapshots where snap_date <= d order by snap_date desc limit 1;
  if sid is null then return null; end if;
  perform test_private.ensure_abc(p_branch, mon, sid);
  w := greatest(test_private.workdays(b, mon, (mon + interval '1 month - 1 day')::date), 1);
  r := greatest(test_private.workdays(b, d, (mon + interval '1 month - 1 day')::date), 1);

  create temp table if not exists _due (code text, cls text, need int, gap int, since int, val numeric) on commit drop;
  delete from pg_temp._due where true;
  insert into pg_temp._due
  select sc.code, sc.cls,
         greatest(0, coalesce((tgt ->> sc.cls)::int, 1) - (select count(*) from test.count_log l where l.branch = p_branch and l.code = sc.code and l.count_date >= mon and l.count_date < d))::int,
         greatest(1, floor(w::numeric / greatest(coalesce((tgt ->> sc.cls)::int, 1), 1))::int - 1),
         coalesce(d - (select max(l.count_date) from test.count_log l where l.branch = p_branch and l.code = sc.code and l.count_date < d), 9999),
         sc.value
  from test.sku_class sc where sc.branch = p_branch and sc.month = mon;

  quota := ceil((select coalesce(sum(need), 0) from pg_temp._due)::numeric / r)::int;
  select coalesce(array_agg(code), '{}') into picks from (
    select code from pg_temp._due where need > 0 and since >= gap order by cls, since desc, val desc, code limit quota) x;
  if coalesce(array_length(picks, 1), 0) < quota then
    picks := picks || coalesce((select array_agg(code) from (
      select code from pg_temp._due where need > 0 and not (code = any (picks)) order by cls, since desc, val desc, code
      limit quota - coalesce(array_length(picks, 1), 0)) y), '{}');
  end if;
  -- next-day recount: SKUs outside tolerance (or found without system stock) on the previous daily count
  select coalesce(array_agg(l.code), '{}') into trig from test.count_log l
  where l.take_id = (select id from test.stock_takes where kind = 'daily' and branch = p_branch and count_date < d
                     and status = 'closed' and skip_reason is null order by count_date desc limit 1)
    and l.flag in ('OVER', 'NOT IN SYSTEM');
  allc := array(select distinct x from unnest(picks || trig) x order by 1);
  if coalesce(array_length(allc, 1), 0) = 0 then return null; end if;
  select jsonb_object_agg(x, case when x = any (trig) then 'R' else coalesce((select cls from pg_temp._due where code = x), 'C') end) into pl from unnest(allc) x;

  insert into test.stock_takes (name, kind, branch, count_date, scope, skus, mode, status, opened_at, snap_id, plan)
  values ('Daily ' || to_char(d, 'DD Mon YYYY'), 'daily', p_branch, d, 'partial', allc, 'single', 'open', now(), sid, pl)
  on conflict (branch, count_date) where kind = 'daily' do nothing
  returning * into t;
  if t.id is null then
    select * into t from test.stock_takes where kind = 'daily' and branch = p_branch and count_date = d;
    return t;
  end if;
  insert into test.sys_stock (take_id, branch, code, batch, qty, unit_cost, sloc)
  select t.id, s.branch, s.code, s.batch, s.qty, s.unit_cost, s.sloc
  from test.snap_stock s where s.snap_id = sid and s.branch = p_branch and s.stype = 'good' and s.code = any (allc);
  return t;
end $$;

-- Close daily counts from earlier days (once per call, cheap when there is nothing to do).
create or replace function test_private.roll_daily()
returns void language plpgsql set search_path = '' as $$
declare t test.stock_takes;
begin
  for t in select * from test.stock_takes where kind = 'daily' and status = 'open' and count_date < test_private.today() loop
    update test.stock_takes set status = 'closed', closed = true, closed_at = now() where id = t.id;
    perform test_private.log_take(t.id);
  end loop;
end $$;

-- The stock take a counter at this warehouse works on right now.
create or replace function test_private.take_for(p_branch text)
returns test.stock_takes language plpgsql set search_path = '' as $$
declare m test.stock_takes := test_private.cur(); d test.stock_takes;
begin
  if m.status = 'open' and exists (select 1 from test_private.scoped_sys(m.id) s where s.branch = p_branch) then return m; end if;
  if coalesce((test_private.setting('dcc_enabled') #>> '{}')::boolean, false) then
    perform test_private.roll_daily();
    d := test_private.plan_daily(p_branch, test_private.today());
    if d.id is not null then return d; end if;
  end if;
  return m;
end $$;

create or replace function test_private.tok_sup(p_token text, p_branch text)
returns boolean language sql stable set search_path = '' as $$
  select exists (select 1 from test.tokens where token = p_token and expires_at > now()
    and (kind in ('owner', 'finance') or (kind = 'branch' and sup and branch = p_branch)))
$$;
create or replace function test_private.need_sup(p_token text, p_branch text)
returns void language plpgsql stable set search_path = '' as $$
begin
  if not test_private.tok_sup(p_token, p_branch) then raise exception 'AUTH: supervisor login needed' using errcode = '28000'; end if;
end $$;

------------------------------------------------------------------ counters (take per warehouse)
create or replace function test.plant_login(p_code text)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare b test.branches; c text := trim(coalesce(p_code, ''));
begin
  perform test_private.too_many('plant');
  select * into b from test.branches where active and c = any (plants) limit 1;
  if not found then
    insert into test.login_attempts (key, ok) values ('plant', false);
    return jsonb_build_object('ok', false);
  end if;
  return jsonb_build_object('ok', true, 'token', test_private.new_token('branch', b.name, 30), 'branch', b.name, 'plant', c,
    'take', test_private.take_json(test_private.take_for(b.name)));
end $$;

create or replace function test.counter_branch(p_token text, p_branch text)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare t test.stock_takes;
begin
  perform test_private.need_branch(p_token, p_branch);
  t := test_private.take_for(p_branch);
  return jsonb_build_object(
    'branch', p_branch, 'take', test_private.take_json(t),
    'codes', case when t.kind = 'daily' then to_jsonb(t.skus)
             else coalesce((select jsonb_agg(distinct code) from test_private.scoped_sys(t.id) where branch = p_branch), '[]'::jsonb) end,
    'batches', coalesce((select jsonb_object_agg(code, bs) from (
        select code, jsonb_agg(distinct test_private.month_of(batch)) as bs
        from test_private.scoped_sys(t.id) where branch = p_branch group by code) x), '{}'::jsonb),
    'recount', coalesce((select to_jsonb(items) from test.recount where take_id = t.id and branch = p_branch), '[]'::jsonb));
end $$;

-- A phone normally serves one warehouse: its take is the one for the most recently logged-in warehouse.
create or replace function test.counter_sync(p_tokens text[], p_device text)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare adm boolean; br text; t test.stock_takes; brs text[];
begin
  select bool_or(kind in ('owner', 'finance')), coalesce(array_agg(branch) filter (where kind = 'branch'), '{}')
    into adm, brs from test.tokens where token = any (p_tokens) and expires_at > now();
  select branch into br from test.tokens where token = any (p_tokens) and expires_at > now() and kind = 'branch' order by created_at desc limit 1;
  t := case when br is not null then test_private.take_for(br) else test_private.cur() end;
  return jsonb_build_object(
    'take', test_private.take_json(t),
    'sessions', coalesce((select jsonb_agg(test_private.session_json(s)) from test.count_sessions s
        where s.take_id = t.id and s.device_id = p_device and (coalesce(adm, false) or s.branch = any (brs))), '[]'::jsonb),
    'recount', coalesce((select jsonb_object_agg(r.branch, to_jsonb(r.items)) from test.recount r
        where r.take_id = t.id and (coalesce(adm, false) or r.branch = any (brs))), '{}'::jsonb));
end $$;

create or replace function test.counter_start(p_token text, p_device text, p_branch text, p_role text, p_data jsonb)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare k text := test_private.need_branch(p_token, p_branch); tk test.stock_takes; s test.count_sessions;
begin
  tk := test_private.take_for(p_branch);
  if k = 'branch' and tk.kind = 'monthly' and coalesce((test_private.setting('dcc_enabled') #>> '{}')::boolean, false)
     and (tk.status = 'draft' or (tk.status = 'closed' and coalesce(tk.closed_at, '-infinity') < now() - interval '12 hours')) then
    raise exception 'NOT OPEN: Nothing to count at % today.', p_branch;
  end if;
  if tk.status = 'draft' and k = 'branch' then raise exception 'NOT OPEN: Counting hasn''t started yet. Your admin will open it.'; end if;
  if tk.status = 'closed' and k = 'branch' then
    raise exception 'CLOSED: %', case when tk.skip_reason is not null then 'Today''s count was skipped: ' || tk.skip_reason else 'Counting is closed.' end;
  end if;
  if p_role not in ('ops', 'fin') then raise exception 'Bad role'; end if;
  if k <> 'owner' and exists (select 1 from test.count_sessions x where x.take_id = tk.id and x.device_id = p_device
       and x.branch = p_branch and x.role <> p_role and test_private.has_qty(x.data)) then
    raise exception 'NOT ALLOWED: this phone already has a % count for %. Ops and Finance must count on different phones so the two counts stay independent.',
      case when p_role = 'ops' then 'Finance' else 'Ops' end, p_branch;
  end if;
  insert into test.count_sessions (take_id, device_id, branch, role, data)
  values (tk.id, p_device, p_branch, p_role, coalesce(p_data, '{}'::jsonb))
  on conflict (take_id, device_id, branch, role) do update
    set data = test.count_sessions.data || jsonb_build_object('member', excluded.data -> 'member', 'names', excluded.data -> 'names', 'countedBy', excluded.data -> 'countedBy'),
        updated_at = now()
  returning * into s;
  return test_private.session_json(s);
end $$;

create or replace function test.counter_save(p_token text, p_device text, p_id uuid, p_data jsonb)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare s test.count_sessions; k text; st text;
begin
  select * into s from test.count_sessions where id = p_id;
  if not found then raise exception 'GONE: this count was cleared by the owner.'; end if;
  k := test_private.need_branch(p_token, s.branch);
  if s.device_id <> p_device and k = 'branch' then raise exception 'Not your count'; end if;
  perform test_private.roll_daily();
  select t.status into st from test.stock_takes t where t.id = s.take_id;
  if s.status = 'submitted' or (st <> 'open' and k = 'branch') or s.take_id <> (test_private.take_for(s.branch)).id then
    return jsonb_build_object('ok', false, 'session', test_private.session_json(s), 'closed', st <> 'open');
  end if;
  update test.count_sessions set data = p_data, updated_at = now() where id = p_id returning * into s;
  return jsonb_build_object('ok', true, 'session', test_private.session_json(s));
end $$;

------------------------------------------------------------------ supervisor
create or replace function test.sup_login(p_code text, p_pin text)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare b test.branches; c text := trim(coalesce(p_code, '')); t text;
begin
  perform test_private.too_many('sup');
  select * into b from test.branches where active and c = any (plants) limit 1;
  if not found or b.sup_hash is null or b.sup_hash <> extensions.crypt(coalesce(p_pin, ''), b.sup_hash) then
    insert into test.login_attempts (key, ok) values ('sup', false);
    return jsonb_build_object('ok', false);
  end if;
  t := test_private.new_token('branch', b.name, 14);
  update test.tokens set sup = true where token = t;
  return jsonb_build_object('ok', true, 'token', t, 'branch', b.name, 'mustChange', b.sup_must_change);
end $$;

create or replace function test.sup_change_pin(p_token text, p_branch text, p_pin text)
returns void language plpgsql volatile security definer set search_path = '' as $$
begin
  perform test_private.need_sup(p_token, p_branch);
  if coalesce(p_pin, '') !~ '^[0-9]{6,8}$' then raise exception 'Use 6 to 8 digits'; end if;
  update test.branches set sup_hash = extensions.crypt(p_pin, extensions.gen_salt('bf')), sup_must_change = false where name = p_branch;
end $$;

-- HQ creates or resets a supervisor PIN; it is shown once and must be changed at first login.
create or replace function test.admin_sup_pin(p_token text, p_branch text)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare p text := lpad((floor(random() * 1000000))::int::text, 6, '0');
begin
  perform test_private.need_admin(p_token);
  update test.branches set sup_hash = extensions.crypt(p, extensions.gen_salt('bf')), sup_must_change = true where name = p_branch;
  if not found then raise exception 'Unknown warehouse'; end if;
  delete from test.tokens where branch = p_branch and sup;
  return jsonb_build_object('branch', p_branch, 'pin', p);
end $$;

-- One warehouse's daily count for a date (today by default), in the same shape the Master view reads.
create or replace function test.sup_day(p_token text, p_branch text, p_date date default null)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare d date := coalesce(p_date, test_private.today()); t test.stock_takes;
begin
  perform test_private.need_sup(p_token, p_branch);
  perform test_private.roll_daily();
  if d = test_private.today() then t := test_private.plan_daily(p_branch, d);
  else select * into t from test.stock_takes where kind = 'daily' and branch = p_branch and count_date = d; end if;
  return jsonb_build_object(
    'date', d, 'today', test_private.today(), 'branch', p_branch,
    'takeInfo', case when t.id is null then null else test_private.take_json(t) || jsonb_build_object('skus', to_jsonb(t.skus), 'plan', t.plan, 'added', to_jsonb(t.added_skus)) end,
    'settings', (select jsonb_object_agg(key, value) from test.settings where key in ('tolerance', 'photo_min', 'photo_max', 'title')),
    'skus', coalesce((select jsonb_agg(jsonb_build_object('code', code, 'desc', descr, 'per', per, 'perBox', per_box) order by code) from test.skus), '[]'::jsonb),
    'branches', jsonb_build_array(jsonb_build_object('name', p_branch, 'active', true)),
    'sessions', coalesce((select jsonb_agg(test_private.session_json(s) order by s.started_at) from test.count_sessions s where s.take_id = t.id), '[]'::jsonb),
    'sys', coalesce((select jsonb_object_agg(branch, rows) from (
        select branch, jsonb_agg(jsonb_build_array(code, batch, qty, coalesce(unit_cost, 0), coalesce(sloc, '')) order by code, batch) as rows
        from test_private.scoped_sys(t.id) group by branch) x), '{}'::jsonb),
    'recount', coalesce((select jsonb_object_agg(branch, to_jsonb(items)) from test.recount where take_id = t.id), '{}'::jsonb),
    'history', coalesce((select jsonb_agg(h order by h ->> 'date' desc) from (
        select jsonb_build_object('date', x.count_date, 'id', x.id, 'status', x.status, 'skip', x.skip_reason, 'skus', coalesce(array_length(x.skus, 1), 0),
          'counted', case when x.status = 'open' then (select count(distinct e.value ->> 'code') from test.count_sessions s
                       cross join lateral jsonb_each(coalesce(s.data -> 'lines', '{}'::jsonb)) e where s.take_id = x.id and test_private.line_has_qty(e.value))
                     else (select count(*) from test.count_log l where l.take_id = x.id) end,
          'ok', (select count(*) from test.count_log l where l.take_id = x.id and l.flag in ('OK', 'WITHIN')),
          'submittedAt', (select min(s.submitted_at) from test.count_sessions s where s.take_id = x.id and s.status = 'submitted')) as h
        from test.stock_takes x where x.kind = 'daily' and x.branch = p_branch and x.count_date > d - 31 and x.count_date <= test_private.today()) y), '[]'::jsonb),
    'monthlyOpen', (test_private.cur()).status = 'open');
end $$;

create or replace function test.sup_add_sku(p_token text, p_branch text, p_code text)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare t test.stock_takes; c text := trim(coalesce(p_code, ''));
begin
  perform test_private.need_sup(p_token, p_branch);
  t := test_private.plan_daily(p_branch, test_private.today());
  if t.id is null then raise exception 'There is no count planned for today at %.', p_branch; end if;
  if t.status <> 'open' then raise exception 'Today''s count is closed.'; end if;
  if not exists (select 1 from test.skus where code = c) then raise exception 'Unknown SKU %', c; end if;
  if c = any (t.skus) then return test_private.take_json(t); end if;
  update test.stock_takes set skus = skus || c, added_skus = added_skus || c, plan = plan || jsonb_build_object(c, 'S')
    where id = t.id returning * into t;
  insert into test.sys_stock (take_id, branch, code, batch, qty, unit_cost, sloc)
  select t.id, s.branch, s.code, s.batch, s.qty, s.unit_cost, s.sloc
  from test.snap_stock s where s.snap_id = t.snap_id and s.branch = p_branch and s.stype = 'good' and s.code = c;
  return test_private.take_json(t);
end $$;

create or replace function test.sup_skip(p_token text, p_branch text, p_reason text)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare t test.stock_takes;
begin
  perform test_private.need_sup(p_token, p_branch);
  if length(trim(coalesce(p_reason, ''))) < 3 then raise exception 'Give a reason'; end if;
  t := test_private.plan_daily(p_branch, test_private.today());
  if t.id is null then raise exception 'There is no count planned for today at %.', p_branch; end if;
  if exists (select 1 from test.count_sessions s where s.take_id = t.id and test_private.has_qty(s.data)) then
    raise exception 'Counting has already started today; it can''t be skipped.';
  end if;
  update test.stock_takes set status = 'closed', closed = true, closed_at = now(), skip_reason = trim(p_reason)
    where id = t.id returning * into t;
  return test_private.take_json(t);
end $$;

------------------------------------------------------------------ HQ admin
-- Daily stock upload: one file for all plants, dated. Open daily counts pick up the new figures
-- (counters never see system stock, so this is safe while they count).
create or replace function test.admin_load_daily(p_token text, p_date date, p_payload jsonb)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare sid uuid; b text; pl jsonb; n int := 0; t test.stock_takes;
begin
  perform test_private.need_admin(p_token);
  if p_date is null or p_date > test_private.today() then raise exception 'Pick the stock date (today or earlier)'; end if;
  insert into test.snapshots (snap_date, meta) values (p_date, coalesce(p_payload -> 'meta', '{}'::jsonb))
    on conflict (snap_date) do update set meta = excluded.meta, loaded_at = now()
    returning id into sid;
  delete from test.snap_stock where snap_id = sid;
  for b in select jsonb_object_keys(p_payload -> 'byBr') loop
    insert into test.snap_stock (snap_id, branch, code, batch, qty, unit_cost, sloc)
    select sid, b, r ->> 0, coalesce(r ->> 1, ''), (r ->> 2)::numeric, nullif(r ->> 3, '')::numeric, r ->> 4
    from jsonb_array_elements(p_payload -> 'byBr' -> b) r;
    n := n + 1;
  end loop;
  for b, pl in select key, value from jsonb_each(coalesce(p_payload -> 'plants', '{}'::jsonb)) loop
    update test.branches set plants = array(select distinct x from unnest(plants || array(select jsonb_array_elements_text(pl))) x where x <> '')
      where name = b;
  end loop;
  insert into test.skus (code, descr)
  select d.key, d.value #>> '{}' from jsonb_each(coalesce(p_payload -> 'descs', '{}'::jsonb)) d
  on conflict (code) do update set descr = case when test.skus.descr = '' then excluded.descr else test.skus.descr end;
  insert into test.skus (code, descr) select distinct code, '' from test.snap_stock where snap_id = sid on conflict (code) do nothing;
  -- refresh open daily counts that use an older or the same upload
  for t in select x.* from test.stock_takes x join test.snapshots s on s.id = x.snap_id
           where x.kind = 'daily' and x.status = 'open' and x.count_date >= p_date and s.snap_date <= p_date loop
    delete from test.sys_stock where take_id = t.id;
    insert into test.sys_stock (take_id, branch, code, batch, qty, unit_cost, sloc)
    select t.id, s.branch, s.code, s.batch, s.qty, s.unit_cost, s.sloc
    from test.snap_stock s where s.snap_id = sid and s.branch = t.branch and s.stype = 'good' and s.code = any (t.skus);
    update test.stock_takes set snap_id = sid where id = t.id;
  end loop;
  delete from test.snapshots where id in (select id from test.snapshots order by snap_date desc offset 14)
    and id not in (select snap_id from test.stock_takes where snap_id is not null and status = 'open');
  return jsonb_build_object('branches', n, 'date', p_date);
end $$;

create or replace function test.admin_dcc_branch(p_token text, p_branch text, p_days int[], p_from time, p_to time)
returns void language plpgsql volatile security definer set search_path = '' as $$
begin
  perform test_private.need_admin(p_token);
  if p_from >= p_to then raise exception 'Count window: start must be before end'; end if;
  if exists (select 1 from unnest(p_days) x where x < 1 or x > 7) then raise exception 'Bad weekday'; end if;
  update test.branches set work_days = coalesce(p_days, '{}'), count_from = p_from, count_to = p_to where name = p_branch;
end $$;

-- Overview of one day for all warehouses (plans today's lists on the way).
create or replace function test.admin_dcc_day(p_token text, p_date date default null)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare d date := coalesce(p_date, test_private.today()); b test.branches; t test.stock_takes; out jsonb := '[]'::jsonb; m test.stock_takes := test_private.cur();
        why text; sub timestamptz; started boolean; cnt int;
begin
  perform test_private.need_admin(p_token);
  perform test_private.roll_daily();
  for b in select * from test.branches where active order by sort, name loop
    t := null; why := null;
    if d = test_private.today() then t := test_private.plan_daily(b.name, d);
    else select * into t from test.stock_takes where kind = 'daily' and branch = b.name and count_date = d; end if;
    if t.id is null then
      why := case when not (extract(isodow from d)::int = any (b.work_days)) then 'off'
                  when m.status = 'open' and exists (select 1 from test_private.scoped_sys(m.id) s where s.branch = b.name) then 'monthly'
                  when not exists (select 1 from test.snapshots where snap_date <= d) then 'nostock'
                  else 'nothing' end;
    end if;
    select min(s.submitted_at) filter (where s.status = 'submitted'), bool_or(test_private.has_qty(s.data))
      into sub, started from test.count_sessions s where s.take_id = t.id;
    select count(distinct e.value ->> 'code') into cnt from test.count_sessions s cross join lateral jsonb_each(coalesce(s.data -> 'lines', '{}'::jsonb)) e
      where s.take_id = t.id and test_private.line_has_qty(e.value);
    out := out || jsonb_build_object('branch', b.name, 'workDays', to_jsonb(b.work_days), 'from', to_char(b.count_from, 'HH24:MI'), 'to', to_char(b.count_to, 'HH24:MI'),
      'take', case when t.id is null then null else test_private.take_json(t) || jsonb_build_object('plan', t.plan) end,
      'why', why, 'submittedAt', sub, 'started', coalesce(started, false), 'counted', coalesce(cnt, 0),
      'late', sub is not null and ((sub at time zone 'Asia/Kuala_Lumpur')::date > d or (sub at time zone 'Asia/Kuala_Lumpur')::time > b.count_to));
  end loop;
  return jsonb_build_object('date', d, 'today', test_private.today(), 'rows', out,
    'snapshot', (select jsonb_build_object('date', snap_date, 'loadedAt', loaded_at) from test.snapshots order by snap_date desc limit 1));
end $$;

-- ABC list of a warehouse for a month, with progress against the monthly target.
create or replace function test.admin_abc(p_token text, p_branch text, p_month date default null)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare mon date := date_trunc('month', coalesce(p_month, test_private.today()))::date; tgt jsonb := test_private.setting('dcc_target');
begin
  if not test_private.tok_sup(p_token, p_branch) then perform test_private.need_admin(p_token); end if;
  return jsonb_build_object('month', mon, 'target', tgt, 'rows', coalesce((select jsonb_agg(jsonb_build_object(
      'code', sc.code, 'desc', (select descr from test.skus k where k.code = sc.code), 'cls', sc.cls, 'value', round(sc.value, 2), 'share', round(sc.share * 100, 2),
      'counted', (select count(*) from test.count_log l where l.branch = sc.branch and l.code = sc.code and l.count_date >= mon and l.count_date < (mon + interval '1 month')::date),
      'last', (select max(count_date) from test.count_log l where l.branch = sc.branch and l.code = sc.code))
    order by sc.cls, sc.share desc) from test.sku_class sc where sc.branch = p_branch and sc.month = mon), '[]'::jsonb));
end $$;

------------------------------------------------------------------ dashboard
-- Shared numbers for the daily-count dashboard. with_rm = false for the public page.
create or replace function test_private.dcc_stats(p_from date, p_to date, with_rm boolean)
returns jsonb language plpgsql volatile set search_path = '' as $$
declare res jsonb; td date := test_private.today(); mon date := date_trunc('month', p_to)::date;
begin
  perform test_private.roll_daily();
  create temp table if not exists _lg (branch text, code text, count_date date, var_q numeric, var_rm numeric, flag text) on commit drop;
  delete from pg_temp._lg where true;
  insert into pg_temp._lg select branch, code, count_date, var_q, var_rm, flag from test.count_log where kind = 'daily' and count_date between p_from and p_to;
  -- today's open counts that are already submitted count too
  insert into pg_temp._lg
  select v.branch, v.code, t.count_date, sum(v.v), sum(v.vv), max(v.sku_flag)
  from test.stock_takes t cross join lateral test_private.variance(t.id) v
  where t.kind = 'daily' and t.status = 'open' and t.count_date between p_from and p_to
    and exists (select 1 from test.count_sessions s where s.take_id = t.id and s.status = 'submitted')
    and v.sku_flag not in ('PENDING', 'NOT COUNTED')
  group by v.branch, v.code, t.count_date;

  with days as (select g::date as d from generate_series(p_from, p_to, interval '1 day') g),
  br as (select * from test.branches where active),
  cell as (
    select br.name as branch, days.d,
      case
        when t.id is not null and t.skip_reason is not null then 'skip'
        when t.id is not null and sub.s is not null then case when (sub.s at time zone 'Asia/Kuala_Lumpur')::date > days.d or (sub.s at time zone 'Asia/Kuala_Lumpur')::time > br.count_to then 'late' else 'ontime' end
        when t.id is not null and days.d < td then 'missed'
        when t.id is not null and days.d = td then case when sub.started then 'progress' else 'todo' end
        when days.d > td then 'future'
        when not (extract(isodow from days.d)::int = any (br.work_days)) then 'off'
        else 'none' end as st,
      t.skip_reason
    from br cross join days
    left join test.stock_takes t on t.kind = 'daily' and t.branch = br.name and t.count_date = days.d
    left join lateral (select min(s.submitted_at) filter (where s.status = 'submitted') as s, bool_or(test_private.has_qty(s.data)) as started
                       from test.count_sessions s where s.take_id = t.id) sub on true
  ),
  uni as (select branch, count(*) as n from test.sku_class where month = mon group by branch),
  cov as (select l.branch, count(distinct l.code) as n from test.count_log l join test.sku_class sc on sc.branch = l.branch and sc.month = mon and sc.code = l.code
          where l.count_date >= mon and l.count_date <= p_to group by l.branch),
  covt as (select branch, count(distinct code) as n from pg_temp._lg where count_date >= mon group by branch),
  acc as (select branch, count(*) filter (where flag in ('OK', 'WITHIN')) as ok, count(*) as n,
                 sum(var_rm) as net, sum(abs(var_rm)) as ab, sum(var_q) as netq from pg_temp._lg group by branch),
  pace as (select br.name as branch, test_private.workdays(br, mon, least(p_to, td)) as done, test_private.workdays(br, mon, (mon + interval '1 month - 1 day')::date) as tot from br)
  select jsonb_build_object(
    'from', p_from, 'to', p_to, 'today', td, 'withRm', with_rm,
    'branches', (select jsonb_agg(jsonb_build_object(
        'branch', br.name,
        'cells', (select jsonb_agg(jsonb_build_object('d', c.d, 'st', c.st, 'why', c.skip_reason) order by c.d) from cell c where c.branch = br.name),
        'universe', coalesce(uni.n, 0),
        'covered', greatest(coalesce(cov.n, 0), coalesce(covt.n, 0)),
        'pace', case when pace.tot > 0 then round(pace.done::numeric / pace.tot * 100, 1) end,
        'ok', coalesce(acc.ok, 0), 'counted', coalesce(acc.n, 0),
        'net', case when with_rm then round(acc.net, 2) end, 'abs', case when with_rm then round(acc.ab, 2) end, 'netQ', acc.netq
      ) order by br.sort, br.name)
      from br left join uni on uni.branch = br.name left join cov on cov.branch = br.name left join covt on covt.branch = br.name
      left join acc on acc.branch = br.name left join pace on pace.branch = br.name),
    'trend', (select jsonb_agg(jsonb_build_object('d', days.d,
        'ok', (select count(*) from pg_temp._lg where count_date = days.d and flag in ('OK', 'WITHIN')),
        'n', (select count(*) from pg_temp._lg where count_date = days.d),
        'covered', (select count(distinct (branch, code)) from pg_temp._lg where count_date >= greatest(mon, p_from) and count_date <= days.d)
                   + (select count(distinct (branch, code)) from test.count_log l where l.count_date >= mon and l.count_date < greatest(mon, p_from)),
        'net', case when with_rm then (select round(sum(var_rm), 2) from pg_temp._lg where count_date = days.d) end) order by days.d)
      from days where days.d <= td),
    'universe', (select coalesce(sum(n), 0) from uni),
    'top', case when with_rm then (select coalesce(jsonb_agg(jsonb_build_object('branch', y.branch, 'code', y.code, 'desc', (select descr from test.skus k where k.code = y.code),
          'varQ', y.vq, 'varRm', round(y.vr, 2), 'times', y.times) order by abs(coalesce(y.vr, 0)) desc, abs(y.vq) desc), '[]'::jsonb) from (
        select branch, code, sum(var_q) as vq, sum(var_rm) as vr, count(*) filter (where flag in ('OVER', 'NOT IN SYSTEM')) as times
        from pg_temp._lg group by branch, code having coalesce(sum(var_q), 0) <> 0
        order by abs(coalesce(sum(var_rm), 0)) desc, abs(coalesce(sum(var_q), 0)) desc limit 10) y) end
  ) into res;
  return res;
end $$;

create or replace function test.admin_dcc_stats(p_token text, p_from date, p_to date)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
begin
  perform test_private.need_admin(p_token);
  if p_to - p_from > 92 then raise exception 'Pick at most 3 months'; end if;
  return test_private.dcc_stats(p_from, p_to, true);
end $$;

create or replace function test.public_dcc(p_from date default null, p_to date default null)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare t date := coalesce(p_to, test_private.today()); f date := coalesce(p_from, date_trunc('month', coalesce(p_to, test_private.today()))::date);
begin
  if t - f > 92 then raise exception 'Pick at most 3 months'; end if;
  return test_private.dcc_stats(f, t, false) || jsonb_build_object('title', test_private.setting('title'));
end $$;

------------------------------------------------------------------ monthly: log results on close, admin views
create or replace function test.admin_set_status(p_token text, p_status text)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare t test.stock_takes := test_private.cur();
begin
  perform test_private.need_admin(p_token);
  if p_status = 'open' then
    if not exists (select 1 from test_private.scoped_sys(t.id)) then
      raise exception 'Upload the MB52 first%', case when t.scope = 'partial' then ' (and check the picked SKUs are in it)' else '' end;
    end if;
    if t.scope = 'partial' and coalesce(array_length(t.skus, 1), 0) = 0 then raise exception 'Pick at least one SKU'; end if;
    update test.stock_takes set status = 'open', closed = false, opened_at = coalesce(opened_at, now()), closed_at = null where id = t.id returning * into t;
    delete from test.count_log where take_id = t.id;
  elsif p_status = 'closed' then
    if t.status <> 'open' then raise exception 'Only an open stock take can be closed'; end if;
    update test.stock_takes set status = 'closed', closed = true, closed_at = now() where id = t.id returning * into t;
    perform test_private.log_take(t.id);
  else
    raise exception 'Bad status';
  end if;
  return test_private.take_json(t);
end $$;

create or replace function test.admin_load(p_token text, p_take uuid default null)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare k text := test_private.need_admin(p_token); tk uuid := coalesce(p_take, test_private.cur_take());
begin
  return jsonb_build_object(
    'kind', k,
    'settings', (select jsonb_object_agg(key, value) from test.settings),
    'takes', (select jsonb_agg(test_private.take_json(t) order by t.started_at desc) from test.stock_takes t where t.kind = 'monthly'),
    'take', tk, 'current', test_private.cur_take(),
    'takeInfo', (select test_private.take_json(t) || jsonb_build_object('skus', to_jsonb(t.skus), 'plan', t.plan) from test.stock_takes t where t.id = tk),
    'branches', coalesce((select jsonb_agg(jsonb_build_object('name', name, 'pin', coalesce(pin, ''), 'plants', to_jsonb(plants), 'active', active,
        'workDays', to_jsonb(work_days), 'from', to_char(count_from, 'HH24:MI'), 'to', to_char(count_to, 'HH24:MI'),
        'supPin', sup_hash is not null, 'supMustChange', sup_must_change) order by sort, name) from test.branches), '[]'::jsonb),
    'team', coalesce((select jsonb_agg(jsonb_build_object('name', name, 'branch', branch, 'role', role) order by branch, name) from test.team), '[]'::jsonb),
    'skus', coalesce((select jsonb_agg(jsonb_build_object('code', code, 'desc', descr, 'per', per, 'perBox', per_box) order by code) from test.skus), '[]'::jsonb),
    'barcodeCount', (select count(*) from test.barcodes),
    'sessions', coalesce((select jsonb_agg(test_private.session_json(s) order by s.branch, s.role, s.started_at) from test.count_sessions s where s.take_id = tk), '[]'::jsonb),
    'sys', coalesce((select jsonb_object_agg(branch, rows) from (
        select branch, jsonb_agg(jsonb_build_array(code, batch, qty, coalesce(unit_cost, 0), coalesce(sloc, '')) order by code, batch) as rows
        from test_private.scoped_sys(tk) group by branch) x), '{}'::jsonb),
    'sysAllCodes', coalesce((select jsonb_agg(distinct code) from test.sys_stock where take_id = tk), '[]'::jsonb),
    'meta', (select data || jsonb_build_object('loadedAt', loaded_at) from test.mb52_meta where take_id = tk),
    'recount', coalesce((select jsonb_object_agg(branch, to_jsonb(items)) from test.recount where take_id = tk), '{}'::jsonb),
    'snapshot', (select jsonb_build_object('date', snap_date, 'loadedAt', loaded_at) from test.snapshots order by snap_date desc limit 1),
    'financeReady', exists (select 1 from test_private.secrets where key = 'finance_hash'));
end $$;

create or replace function test.admin_settings(p_token text, p_patch jsonb)
returns void language plpgsql volatile security definer set search_path = '' as $$
declare k text; v jsonb;
begin
  perform test_private.need_admin(p_token);
  for k, v in select * from jsonb_each(p_patch) loop
    if k in ('title', 'tolerance', 'photo_min', 'photo_max', 'photo_roles', 'dash_level', 'dcc_enabled', 'dcc_abc', 'dcc_target') or k like 'x_%' then
      if k = 'tolerance' and ((v #>> '{}')::numeric < 0 or (v #>> '{}')::numeric > 100) then raise exception 'Tolerance must be 0-100'; end if;
      if k = 'dash_level' and (v #>> '{}') not in ('progress', 'qty', 'value') then raise exception 'Bad dashboard level'; end if;
      if k = 'dcc_abc' and not ((v ->> 'a')::numeric > 0 and (v ->> 'a')::numeric < (v ->> 'b')::numeric and (v ->> 'b')::numeric < 100) then
        raise exception 'ABC: A must be below B, both between 0 and 100'; end if;
      if k = 'dcc_target' and not ((v ->> 'A')::int between 1 and 31 and (v ->> 'B')::int between 1 and 31 and (v ->> 'C')::int between 1 and 31) then
        raise exception 'Counts per month must be 1-31'; end if;
      insert into test.settings (key, value) values (k, v) on conflict (key) do update set value = excluded.value, updated_at = now();
    else
      raise exception 'Unknown setting %', k;
    end if;
  end loop;
end $$;

------------------------------------------------------------------ grants
revoke execute on function test_private.today(), test_private.workdays(test.branches, date, date), test_private.ensure_abc(text, date, uuid),
  test_private.log_take(uuid), test_private.plan_daily(text, date), test_private.roll_daily(), test_private.take_for(text), test_private.tok_sup(text, text),
  test_private.need_sup(text, text), test_private.dcc_stats(date, date, boolean) from public, anon, authenticated;
revoke execute on function test.sup_login(text, text), test.sup_change_pin(text, text, text), test.admin_sup_pin(text, text),
  test.sup_day(text, text, date), test.sup_add_sku(text, text, text), test.sup_skip(text, text, text),
  test.admin_load_daily(text, date, jsonb), test.admin_dcc_branch(text, text, int[], time, time), test.admin_dcc_day(text, date),
  test.admin_abc(text, text, date), test.admin_dcc_stats(text, date, date), test.public_dcc(date, date) from public;
grant execute on function test.sup_login(text, text), test.sup_change_pin(text, text, text), test.admin_sup_pin(text, text),
  test.sup_day(text, text, date), test.sup_add_sku(text, text, text), test.sup_skip(text, text, text),
  test.admin_load_daily(text, date, jsonb), test.admin_dcc_branch(text, text, int[], time, time), test.admin_dcc_day(text, date),
  test.admin_abc(text, text, date), test.admin_dcc_stats(text, date, date), test.public_dcc(date, date) to anon, authenticated;

-- ===== 008_fixes_delete_take.sql
-- 008: fixes after the first live run of the daily count.
-- 1. Supabase rejects DELETE without WHERE when it comes through the API (pg-safeupdate). plan_daily and dcc_stats
--    emptied their temp tables that way, which broke daily lists, counter login and the dashboard on live.
-- 2. The monthly ABC is redone from the newest stock upload until the warehouse's first count of the month.
-- 3. The owner can delete a closed monthly stock take (counts, results, photos).

create or replace function test_private.plan_daily(p_branch text, d date)
returns test.stock_takes language plpgsql set search_path = '' as $$
declare b test.branches; t test.stock_takes; m test.stock_takes := test_private.cur(); sid uuid; mon date := date_trunc('month', d)::date;
        w int; r int; quota int; tgt jsonb := coalesce(test_private.setting('dcc_target'), '{"A":4,"B":2,"C":1}'::jsonb);
        picks text[]; trig text[]; allc text[]; pl jsonb;
begin
  select * into t from test.stock_takes where kind = 'daily' and branch = p_branch and count_date = d;
  if found then return t; end if;
  if coalesce((test_private.setting('dcc_enabled') #>> '{}')::boolean, false) is not true then return null; end if;
  select * into b from test.branches where name = p_branch and active;
  if not found or not (extract(isodow from d)::int = any (b.work_days)) then return null; end if;
  if m.status = 'open' and exists (select 1 from test_private.scoped_sys(m.id) s where s.branch = p_branch) then return null; end if;
  select id into sid from test.snapshots where snap_date <= d order by snap_date desc limit 1;
  if sid is null then return null; end if;
  perform test_private.ensure_abc(p_branch, mon, sid);
  w := greatest(test_private.workdays(b, mon, (mon + interval '1 month - 1 day')::date), 1);
  r := greatest(test_private.workdays(b, d, (mon + interval '1 month - 1 day')::date), 1);

  create temp table if not exists _due (code text, cls text, need int, gap int, since int, val numeric) on commit drop;
  delete from pg_temp._due where true;  -- Supabase blocks DELETE without WHERE from the API
  insert into pg_temp._due
  select sc.code, sc.cls,
         greatest(0, coalesce((tgt ->> sc.cls)::int, 1) - (select count(*) from test.count_log l where l.branch = p_branch and l.code = sc.code and l.count_date >= mon and l.count_date < d))::int,
         greatest(1, floor(w::numeric / greatest(coalesce((tgt ->> sc.cls)::int, 1), 1))::int - 1),
         coalesce(d - (select max(l.count_date) from test.count_log l where l.branch = p_branch and l.code = sc.code and l.count_date < d), 9999),
         sc.value
  from test.sku_class sc where sc.branch = p_branch and sc.month = mon;

  quota := ceil((select coalesce(sum(need), 0) from pg_temp._due)::numeric / r)::int;
  select coalesce(array_agg(code), '{}') into picks from (
    select code from pg_temp._due where need > 0 and since >= gap order by cls, since desc, val desc, code limit quota) x;
  if coalesce(array_length(picks, 1), 0) < quota then
    picks := picks || coalesce((select array_agg(code) from (
      select code from pg_temp._due where need > 0 and not (code = any (picks)) order by cls, since desc, val desc, code
      limit quota - coalesce(array_length(picks, 1), 0)) y), '{}');
  end if;
  -- next-day recount: SKUs outside tolerance (or found without system stock) on the previous daily count
  select coalesce(array_agg(l.code), '{}') into trig from test.count_log l
  where l.take_id = (select id from test.stock_takes where kind = 'daily' and branch = p_branch and count_date < d
                     and status = 'closed' and skip_reason is null order by count_date desc limit 1)
    and l.flag in ('OVER', 'NOT IN SYSTEM');
  allc := array(select distinct x from unnest(picks || trig) x order by 1);
  if coalesce(array_length(allc, 1), 0) = 0 then return null; end if;
  select jsonb_object_agg(x, case when x = any (trig) then 'R' else coalesce((select cls from pg_temp._due where code = x), 'C') end) into pl from unnest(allc) x;

  insert into test.stock_takes (name, kind, branch, count_date, scope, skus, mode, status, opened_at, snap_id, plan)
  values ('Daily ' || to_char(d, 'DD Mon YYYY'), 'daily', p_branch, d, 'partial', allc, 'single', 'open', now(), sid, pl)
  on conflict (branch, count_date) where kind = 'daily' do nothing
  returning * into t;
  if t.id is null then
    select * into t from test.stock_takes where kind = 'daily' and branch = p_branch and count_date = d;
    return t;
  end if;
  insert into test.sys_stock (take_id, branch, code, batch, qty, unit_cost, sloc)
  select t.id, s.branch, s.code, s.batch, s.qty, s.unit_cost, s.sloc
  from test.snap_stock s where s.snap_id = sid and s.branch = p_branch and s.stype = 'good' and s.code = any (allc);
  return t;
end $$;

create or replace function test_private.dcc_stats(p_from date, p_to date, with_rm boolean)
returns jsonb language plpgsql volatile set search_path = '' as $$
declare res jsonb; td date := test_private.today(); mon date := date_trunc('month', p_to)::date;
begin
  perform test_private.roll_daily();
  create temp table if not exists _lg (branch text, code text, count_date date, var_q numeric, var_rm numeric, flag text) on commit drop;
  delete from pg_temp._lg where true;  -- Supabase blocks DELETE without WHERE from the API
  insert into pg_temp._lg select branch, code, count_date, var_q, var_rm, flag from test.count_log where kind = 'daily' and count_date between p_from and p_to;
  -- today's open counts that are already submitted count too
  insert into pg_temp._lg
  select v.branch, v.code, t.count_date, sum(v.v), sum(v.vv), max(v.sku_flag)
  from test.stock_takes t cross join lateral test_private.variance(t.id) v
  where t.kind = 'daily' and t.status = 'open' and t.count_date between p_from and p_to
    and exists (select 1 from test.count_sessions s where s.take_id = t.id and s.status = 'submitted')
    and v.sku_flag not in ('PENDING', 'NOT COUNTED')
  group by v.branch, v.code, t.count_date;

  with days as (select g::date as d from generate_series(p_from, p_to, interval '1 day') g),
  br as (select * from test.branches where active),
  cell as (
    select br.name as branch, days.d,
      case
        when t.id is not null and t.skip_reason is not null then 'skip'
        when t.id is not null and sub.s is not null then case when (sub.s at time zone 'Asia/Kuala_Lumpur')::date > days.d or (sub.s at time zone 'Asia/Kuala_Lumpur')::time > br.count_to then 'late' else 'ontime' end
        when t.id is not null and days.d < td then 'missed'
        when t.id is not null and days.d = td then case when sub.started then 'progress' else 'todo' end
        when days.d > td then 'future'
        when not (extract(isodow from days.d)::int = any (br.work_days)) then 'off'
        else 'none' end as st,
      t.skip_reason
    from br cross join days
    left join test.stock_takes t on t.kind = 'daily' and t.branch = br.name and t.count_date = days.d
    left join lateral (select min(s.submitted_at) filter (where s.status = 'submitted') as s, bool_or(test_private.has_qty(s.data)) as started
                       from test.count_sessions s where s.take_id = t.id) sub on true
  ),
  uni as (select branch, count(*) as n from test.sku_class where month = mon group by branch),
  cov as (select l.branch, count(distinct l.code) as n from test.count_log l join test.sku_class sc on sc.branch = l.branch and sc.month = mon and sc.code = l.code
          where l.count_date >= mon and l.count_date <= p_to group by l.branch),
  covt as (select branch, count(distinct code) as n from pg_temp._lg where count_date >= mon group by branch),
  acc as (select branch, count(*) filter (where flag in ('OK', 'WITHIN')) as ok, count(*) as n,
                 sum(var_rm) as net, sum(abs(var_rm)) as ab, sum(var_q) as netq from pg_temp._lg group by branch),
  pace as (select br.name as branch, test_private.workdays(br, mon, least(p_to, td)) as done, test_private.workdays(br, mon, (mon + interval '1 month - 1 day')::date) as tot from br)
  select jsonb_build_object(
    'from', p_from, 'to', p_to, 'today', td, 'withRm', with_rm,
    'branches', (select jsonb_agg(jsonb_build_object(
        'branch', br.name,
        'cells', (select jsonb_agg(jsonb_build_object('d', c.d, 'st', c.st, 'why', c.skip_reason) order by c.d) from cell c where c.branch = br.name),
        'universe', coalesce(uni.n, 0),
        'covered', greatest(coalesce(cov.n, 0), coalesce(covt.n, 0)),
        'pace', case when pace.tot > 0 then round(pace.done::numeric / pace.tot * 100, 1) end,
        'ok', coalesce(acc.ok, 0), 'counted', coalesce(acc.n, 0),
        'net', case when with_rm then round(acc.net, 2) end, 'abs', case when with_rm then round(acc.ab, 2) end, 'netQ', acc.netq
      ) order by br.sort, br.name)
      from br left join uni on uni.branch = br.name left join cov on cov.branch = br.name left join covt on covt.branch = br.name
      left join acc on acc.branch = br.name left join pace on pace.branch = br.name),
    'trend', (select jsonb_agg(jsonb_build_object('d', days.d,
        'ok', (select count(*) from pg_temp._lg where count_date = days.d and flag in ('OK', 'WITHIN')),
        'n', (select count(*) from pg_temp._lg where count_date = days.d),
        'covered', (select count(distinct (branch, code)) from pg_temp._lg where count_date >= greatest(mon, p_from) and count_date <= days.d)
                   + (select count(distinct (branch, code)) from test.count_log l where l.count_date >= mon and l.count_date < greatest(mon, p_from)),
        'net', case when with_rm then (select round(sum(var_rm), 2) from pg_temp._lg where count_date = days.d) end) order by days.d)
      from days where days.d <= td),
    'universe', (select coalesce(sum(n), 0) from uni),
    'top', case when with_rm then (select coalesce(jsonb_agg(jsonb_build_object('branch', y.branch, 'code', y.code, 'desc', (select descr from test.skus k where k.code = y.code),
          'varQ', y.vq, 'varRm', round(y.vr, 2), 'times', y.times) order by abs(coalesce(y.vr, 0)) desc, abs(y.vq) desc), '[]'::jsonb) from (
        select branch, code, sum(var_q) as vq, sum(var_rm) as vr, count(*) filter (where flag in ('OVER', 'NOT IN SYSTEM')) as times
        from pg_temp._lg group by branch, code having coalesce(sum(var_q), 0) <> 0
        order by abs(coalesce(sum(var_rm), 0)) desc, abs(coalesce(sum(var_q), 0)) desc limit 10) y) end
  ) into res;
  return res;
end $$;

create or replace function test.admin_load_daily(p_token text, p_date date, p_payload jsonb)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare sid uuid; b text; pl jsonb; n int := 0; t test.stock_takes;
begin
  perform test_private.need_admin(p_token);
  if p_date is null or p_date > test_private.today() then raise exception 'Pick the stock date (today or earlier)'; end if;
  insert into test.snapshots (snap_date, meta) values (p_date, coalesce(p_payload -> 'meta', '{}'::jsonb))
    on conflict (snap_date) do update set meta = excluded.meta, loaded_at = now()
    returning id into sid;
  delete from test.snap_stock where snap_id = sid;
  for b in select jsonb_object_keys(p_payload -> 'byBr') loop
    insert into test.snap_stock (snap_id, branch, code, batch, qty, unit_cost, sloc)
    select sid, b, r ->> 0, coalesce(r ->> 1, ''), (r ->> 2)::numeric, nullif(r ->> 3, '')::numeric, r ->> 4
    from jsonb_array_elements(p_payload -> 'byBr' -> b) r;
    n := n + 1;
  end loop;
  for b, pl in select key, value from jsonb_each(coalesce(p_payload -> 'plants', '{}'::jsonb)) loop
    update test.branches set plants = array(select distinct x from unnest(plants || array(select jsonb_array_elements_text(pl))) x where x <> '')
      where name = b;
  end loop;
  insert into test.skus (code, descr)
  select d.key, d.value #>> '{}' from jsonb_each(coalesce(p_payload -> 'descs', '{}'::jsonb)) d
  on conflict (code) do update set descr = case when test.skus.descr = '' then excluded.descr else test.skus.descr end;
  insert into test.skus (code, descr) select distinct code, '' from test.snap_stock where snap_id = sid on conflict (code) do nothing;
  -- ABC of this month is redone from the newest upload until the warehouse's first count of the month is logged
  -- (so a wrong first file doesn't fix the classes for the whole month)
  delete from test.sku_class sc where sc.month = date_trunc('month', p_date)::date and not sc.override
    and sc.branch in (select jsonb_object_keys(p_payload -> 'byBr'))
    and not exists (select 1 from test.count_log l where l.branch = sc.branch and l.count_date >= date_trunc('month', p_date)::date);
  -- refresh open daily counts that use an older or the same upload
  for t in select x.* from test.stock_takes x join test.snapshots s on s.id = x.snap_id
           where x.kind = 'daily' and x.status = 'open' and x.count_date >= p_date and s.snap_date <= p_date loop
    delete from test.sys_stock where take_id = t.id;
    insert into test.sys_stock (take_id, branch, code, batch, qty, unit_cost, sloc)
    select t.id, s.branch, s.code, s.batch, s.qty, s.unit_cost, s.sloc
    from test.snap_stock s where s.snap_id = sid and s.branch = t.branch and s.stype = 'good' and s.code = any (t.skus);
    update test.stock_takes set snap_id = sid where id = t.id;
  end loop;
  delete from test.snapshots where id in (select id from test.snapshots order by snap_date desc offset 14)
    and id not in (select snap_id from test.stock_takes where snap_id is not null and status = 'open');
  return jsonb_build_object('branches', n, 'date', p_date);
end $$;

-- Owner deletes a closed (or never opened) monthly stock take with everything that belongs to it.
-- Returns the photo file paths so the app can remove them from storage.
create or replace function test.owner_delete_take(p_token text, p_take uuid)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare t test.stock_takes; paths jsonb; n int; nxt uuid;
begin
  perform test_private.need_owner(p_token);
  select * into t from test.stock_takes where id = p_take;
  if not found then raise exception 'Stock take not found'; end if;
  if t.kind <> 'monthly' then raise exception 'Only monthly stock takes can be deleted here'; end if;
  if t.status = 'open' then raise exception 'Close counting first - an open stock take can''t be deleted'; end if;
  select coalesce(jsonb_agg(p.path), '[]'::jsonb) into paths
    from test.session_photos p join test.count_sessions s on s.id = p.session_id where s.take_id = p_take;
  delete from test.session_photos where session_id in (select id from test.count_sessions where take_id = p_take);
  delete from test.count_sessions where take_id = p_take;
  get diagnostics n = row_count;
  delete from test.recount where take_id = p_take;
  delete from test.sys_stock where take_id = p_take;
  delete from test.mb52_meta where take_id = p_take;
  delete from test.count_log where take_id = p_take;
  delete from test.stock_takes where id = p_take;
  if test_private.cur_take() = p_take or test_private.cur_take() is null then
    select id into nxt from test.stock_takes where kind = 'monthly' order by started_at desc limit 1;
    if nxt is null then insert into test.stock_takes (name) values ('New stock take') returning id into nxt; end if;
    update test.settings set value = to_jsonb(nxt::text), updated_at = now() where key = 'current_take';
  end if;
  return jsonb_build_object('sessions', n, 'paths', paths, 'name', t.name);
end $$;

revoke execute on function test.owner_delete_take(text, uuid) from public;
grant execute on function test.owner_delete_take(text, uuid) to anon, authenticated;

-- ===== 009_sup_day_window.sql
-- 009: the supervisor screen also gets the count window, working days and plant code (for its "what to do today" card).

create or replace function test.sup_day(p_token text, p_branch text, p_date date default null)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare d date := coalesce(p_date, test_private.today()); t test.stock_takes;
begin
  perform test_private.need_sup(p_token, p_branch);
  perform test_private.roll_daily();
  if d = test_private.today() then t := test_private.plan_daily(p_branch, d);
  else select * into t from test.stock_takes where kind = 'daily' and branch = p_branch and count_date = d; end if;
  return jsonb_build_object(
    'date', d, 'today', test_private.today(), 'branch', p_branch,
    'takeInfo', case when t.id is null then null else test_private.take_json(t) || jsonb_build_object('skus', to_jsonb(t.skus), 'plan', t.plan, 'added', to_jsonb(t.added_skus)) end,
    'settings', (select jsonb_object_agg(key, value) from test.settings where key in ('tolerance', 'photo_min', 'photo_max', 'title')),
    'skus', coalesce((select jsonb_agg(jsonb_build_object('code', code, 'desc', descr, 'per', per, 'perBox', per_box) order by code) from test.skus), '[]'::jsonb),
    'branches', jsonb_build_array(jsonb_build_object('name', p_branch, 'active', true)),
    'sessions', coalesce((select jsonb_agg(test_private.session_json(s) order by s.started_at) from test.count_sessions s where s.take_id = t.id), '[]'::jsonb),
    'sys', coalesce((select jsonb_object_agg(branch, rows) from (
        select branch, jsonb_agg(jsonb_build_array(code, batch, qty, coalesce(unit_cost, 0), coalesce(sloc, '')) order by code, batch) as rows
        from test_private.scoped_sys(t.id) group by branch) x), '{}'::jsonb),
    'recount', coalesce((select jsonb_object_agg(branch, to_jsonb(items)) from test.recount where take_id = t.id), '{}'::jsonb),
    'history', coalesce((select jsonb_agg(h order by h ->> 'date' desc) from (
        select jsonb_build_object('date', x.count_date, 'id', x.id, 'status', x.status, 'skip', x.skip_reason, 'skus', coalesce(array_length(x.skus, 1), 0),
          'counted', case when x.status = 'open' then (select count(distinct e.value ->> 'code') from test.count_sessions s
                       cross join lateral jsonb_each(coalesce(s.data -> 'lines', '{}'::jsonb)) e where s.take_id = x.id and test_private.line_has_qty(e.value))
                     else (select count(*) from test.count_log l where l.take_id = x.id) end,
          'ok', (select count(*) from test.count_log l where l.take_id = x.id and l.flag in ('OK', 'WITHIN')),
          'submittedAt', (select min(s.submitted_at) from test.count_sessions s where s.take_id = x.id and s.status = 'submitted')) as h
        from test.stock_takes x where x.kind = 'daily' and x.branch = p_branch and x.count_date > d - 31 and x.count_date <= test_private.today()) y), '[]'::jsonb),
    'monthlyOpen', (test_private.cur()).status = 'open',
    'window', (select jsonb_build_object('from', to_char(count_from, 'HH24:MI'), 'to', to_char(count_to, 'HH24:MI'), 'workDays', to_jsonb(work_days), 'plant', plants[1])
               from test.branches where name = p_branch));
end $$;

-- ===== 010_take_count_to.sql
-- 010: daily takes carry their warehouse's count window end, so the counter screen can say
-- "finish by 10:00". Adds one field; every existing caller keeps working.
create or replace function test_private.take_json(t test.stock_takes)
returns jsonb language sql stable set search_path = '' as $$
  select jsonb_build_object('id', t.id, 'name', t.name, 'status', t.status, 'closed', t.status = 'closed',
    'scope', t.scope, 'mode', t.mode, 'skuCount', coalesce(array_length(t.skus, 1), 0), 'resetId', t.reset_id,
    'startedAt', t.started_at, 'openedAt', t.opened_at, 'closedAt', t.closed_at,
    'kind', t.kind, 'branch', t.branch, 'countDate', t.count_date, 'skipReason', t.skip_reason,
    'countTo', case when t.kind = 'daily' then (select to_char(b.count_to, 'HH24:MI') from test.branches b where b.name = t.branch) end)
$$;

-- ===== 011_dashboard.sql
-- 011: richer DCC dashboard.
--   * branches.region / branches.nom (national operation manager), set by HQ in Settings, used as dashboard filters
--   * admin_branch_meta:  read / set region + NOM per warehouse
--   * admin_dcc_today:    one row per warehouse for a day: status, window, MB52 used, start/submit time, duration,
--                         who counted, result per SKU (ok / within / over / not in system / not counted)
--   * admin_dcc_insights: counters (PIC) performance, ABC coverage per warehouse and class, result mix per warehouse,
--                         SKUs out of tolerance again and again
-- Server flags are OK / WITHIN / OVER / NOT IN SYSTEM / PENDING / NOT COUNTED (no percent sign).

alter table test.branches add column if not exists region text not null default '';
alter table test.branches add column if not exists nom text not null default '';

create or replace function test.admin_branch_meta(p_token text, p_branch text default null, p_region text default null, p_nom text default null)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
begin
  perform test_private.need_admin(p_token);
  if p_branch is not null then
    update test.branches set region = btrim(coalesce(p_region, region)), nom = btrim(coalesce(p_nom, nom)) where name = p_branch;
    if not found then raise exception 'Unknown warehouse: %', p_branch; end if;
  end if;
  return coalesce((select jsonb_agg(jsonb_build_object('branch', name, 'region', region, 'nom', nom) order by sort, name)
                   from test.branches where active), '[]'::jsonb);
end $$;

-- Names on a count session: the people who counted together on that phone.
create or replace function test_private.sess_names(p_data jsonb)
returns setof text language sql immutable set search_path = '' as $$
  select distinct btrim(n) from jsonb_array_elements_text(
    case when jsonb_typeof(p_data -> 'names') = 'array' and jsonb_array_length(p_data -> 'names') > 0 then p_data -> 'names'
         else jsonb_build_array(coalesce(p_data ->> 'member', '')) end) n
  where btrim(n) <> ''
$$;

create or replace function test.admin_dcc_today(p_token text, p_date date default null)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare d date := coalesce(p_date, test_private.today()); td date := test_private.today(); b test.branches; t test.stock_takes;
        m test.stock_takes := test_private.cur(); out jsonb := '[]'::jsonb; why text; sub timestamptz; st0 timestamptz;
        started boolean; cnt int; who text; res jsonb; sd date; stt text;
begin
  perform test_private.need_admin(p_token);
  perform test_private.roll_daily();
  for b in select * from test.branches where active order by sort, name loop
    t := null; why := null; res := null; sd := null;
    if d = td then t := test_private.plan_daily(b.name, d);
    else select * into t from test.stock_takes where kind = 'daily' and branch = b.name and count_date = d; end if;
    if t.id is null then
      why := case when not (extract(isodow from d)::int = any (b.work_days)) then 'off'
                  when m.status = 'open' and exists (select 1 from test_private.scoped_sys(m.id) s where s.branch = b.name) then 'monthly'
                  when not exists (select 1 from test.snapshots x join test.snap_stock k on k.snap_id = x.id
                                   where x.snap_date <= d and k.branch = b.name) then 'nostock'
                  else 'nothing' end;
    end if;
    select min(s.submitted_at) filter (where s.status = 'submitted'), bool_or(test_private.has_qty(s.data)),
           min(s.started_at) filter (where test_private.has_qty(s.data))
      into sub, started, st0 from test.count_sessions s where s.take_id = t.id;
    select count(distinct e.value ->> 'code') into cnt from test.count_sessions s
      cross join lateral jsonb_each(coalesce(s.data -> 'lines', '{}'::jsonb)) e
      where s.take_id = t.id and test_private.line_has_qty(e.value);
    select string_agg(distinct n, ', ') into who from test.count_sessions s cross join lateral test_private.sess_names(s.data) n
      where s.take_id = t.id and test_private.has_qty(s.data);
    if sub is not null then
      select jsonb_build_object('ok', count(*) filter (where f = 'OK'), 'within', count(*) filter (where f = 'WITHIN'),
                                'over', count(*) filter (where f = 'OVER'), 'nis', count(*) filter (where f = 'NOT IN SYSTEM'),
                                'notCounted', count(*) filter (where f in ('NOT COUNTED', 'PENDING')))
        into res from (select v.code, max(v.sku_flag) as f from test_private.variance(t.id) v where v.branch = b.name group by v.code) x;
    end if;
    if t.snap_id is not null then select snap_date into sd from test.snapshots where id = t.snap_id; end if;
    stt := case when t.id is null then coalesce(why, 'nothing')
                when t.skip_reason is not null then 'skip'
                when sub is not null then case when (sub at time zone 'Asia/Kuala_Lumpur')::date > d
                                                 or (sub at time zone 'Asia/Kuala_Lumpur')::time > b.count_to then 'late' else 'ontime' end
                when d < td then 'missed'
                when coalesce(started, false) then 'progress' else 'todo' end;
    out := out || jsonb_build_object('branch', b.name, 'region', b.region, 'nom', b.nom,
      'from', to_char(b.count_from, 'HH24:MI'), 'to', to_char(b.count_to, 'HH24:MI'), 'status', stt, 'skipReason', t.skip_reason,
      'listed', coalesce(array_length(t.skus, 1), 0), 'counted', coalesce(cnt, 0), 'startedAt', st0, 'submittedAt', sub,
      'minutes', case when sub is not null and st0 is not null then round(extract(epoch from sub - st0) / 60) end,
      'who', who, 'result', res, 'snapDate', sd);
  end loop;
  return jsonb_build_object('date', d, 'today', td, 'now', now(), 'rows', out,
    'snapshot', (select jsonb_build_object('date', snap_date, 'loadedAt', loaded_at) from test.snapshots where snap_date <= d order by snap_date desc limit 1));
end $$;

create or replace function test.admin_dcc_insights(p_token text, p_from date, p_to date)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare mon date := date_trunc('month', p_to)::date; td date := test_private.today(); res jsonb;
begin
  perform test_private.need_admin(p_token);
  perform test_private.roll_daily();
  -- results per daily take: closed days from the log, today's submitted counts live
  create temp table if not exists _rs (take_id uuid, branch text, code text, count_date date, var_q numeric, var_rm numeric, flag text) on commit drop;
  delete from pg_temp._rs where true;  -- Supabase blocks DELETE without WHERE from the API
  insert into pg_temp._rs select take_id, branch, code, count_date, var_q, var_rm, flag from test.count_log
    where kind = 'daily' and count_date between p_from and p_to;
  insert into pg_temp._rs
  select t.id, v.branch, v.code, t.count_date, sum(v.v), sum(v.vv), max(v.sku_flag)
  from test.stock_takes t cross join lateral test_private.variance(t.id) v
  where t.kind = 'daily' and t.status = 'open' and t.count_date between p_from and p_to
    and exists (select 1 from test.count_sessions s where s.take_id = t.id and s.status = 'submitted')
    and v.sku_flag not in ('PENDING', 'NOT COUNTED')
  group by t.id, v.branch, v.code, t.count_date;

  with ses as (
    select t.id as take_id, t.branch, s.started_at, s.submitted_at, s.data,
           (select count(distinct e.value ->> 'code') from jsonb_each(coalesce(s.data -> 'lines', '{}'::jsonb)) e where test_private.line_has_qty(e.value)) as skus
    from test.stock_takes t join test.count_sessions s on s.take_id = t.id
    where t.kind = 'daily' and t.count_date between p_from and p_to and s.status = 'submitted' and test_private.has_qty(s.data)),
  acc as (select take_id, count(*) as n, count(*) filter (where flag in ('OK', 'WITHIN')) as ok from pg_temp._rs group by take_id),
  per as (select n.n as name, ses.* from ses cross join lateral test_private.sess_names(ses.data) n(n)),
  cnt as (
    select per.name, string_agg(distinct per.branch, ', ') as branches, count(distinct per.take_id) as days, sum(per.skus) as skus,
           round(sum(greatest(extract(epoch from per.submitted_at - per.started_at), 0)) / 60) as minutes,
           sum(coalesce(acc.ok, 0)) as ok, sum(coalesce(acc.n, 0)) as n
    from per left join acc using (take_id) group by per.name),
  cls as (select branch, code, cls from test.sku_class where month = mon),
  tgt as (select (test_private.setting('dcc_target') ->> 'A')::int as a, (test_private.setting('dcc_target') ->> 'B')::int as b, (test_private.setting('dcc_target') ->> 'C')::int as c),
  times as (select l.branch, l.code, count(*) as n from test.count_log l where l.count_date >= mon and l.count_date <= p_to group by l.branch, l.code),
  times2 as (  -- today's submitted counts are not in the log yet
    select r.branch, r.code, count(*) as n from pg_temp._rs r
    where r.count_date >= mon and not exists (select 1 from test.count_log l where l.take_id = r.take_id and l.code = r.code) group by r.branch, r.code),
  abc as (
    select c.branch, c.cls, count(*) as skus,
           max(case c.cls when 'A' then tgt.a when 'B' then tgt.b else tgt.c end) as target,
           sum(coalesce(x.n, 0) + coalesce(y.n, 0)) as times,
           count(*) filter (where coalesce(x.n, 0) + coalesce(y.n, 0) > 0) as once
    from cls c cross join tgt left join times x on x.branch = c.branch and x.code = c.code left join times2 y on y.branch = c.branch and y.code = c.code
    group by c.branch, c.cls),
  pace as (select name as branch, case when test_private.workdays(b, mon, (mon + interval '1 month - 1 day')::date) > 0
             then round(test_private.workdays(b, mon, least(p_to, td))::numeric / test_private.workdays(b, mon, (mon + interval '1 month - 1 day')::date) * 100, 1) end as pace
           from test.branches b where active),
  mix as (select branch, count(*) filter (where flag = 'OK') as ok, count(*) filter (where flag = 'WITHIN') as within,
                 count(*) filter (where flag = 'OVER') as over, count(*) filter (where flag = 'NOT IN SYSTEM') as nis
          from pg_temp._rs group by branch),
  rep as (select branch, code, count(*) filter (where flag in ('OVER', 'NOT IN SYSTEM')) as times, sum(var_q) as net_q, sum(abs(coalesce(var_rm, 0))) as abs_rm,
                 max(count_date) filter (where flag in ('OVER', 'NOT IN SYSTEM')) as last
          from pg_temp._rs group by branch, code having count(*) filter (where flag in ('OVER', 'NOT IN SYSTEM')) >= 2)
  select jsonb_build_object('from', p_from, 'to', p_to, 'month', mon,
    'counters', coalesce((select jsonb_agg(jsonb_build_object('name', name, 'branches', branches, 'days', days, 'skus', skus, 'minutes', minutes, 'ok', ok, 'n', n)
                          order by skus desc, name) from cnt), '[]'::jsonb),
    'abc', coalesce((select jsonb_agg(jsonb_build_object('branch', abc.branch, 'cls', abc.cls, 'skus', abc.skus, 'target', abc.target, 'times', abc.times, 'once', abc.once, 'pace', pace.pace)
                     order by abc.branch, abc.cls) from abc left join pace using (branch)), '[]'::jsonb),
    'mix', coalesce((select jsonb_agg(jsonb_build_object('branch', branch, 'ok', ok, 'within', within, 'over', over, 'nis', nis)) from mix), '[]'::jsonb),
    'repeat', coalesce((select jsonb_agg(jsonb_build_object('branch', r.branch, 'code', r.code, 'desc', (select descr from test.skus k where k.code = r.code),
                          'times', r.times, 'netQ', r.net_q, 'absRm', round(r.abs_rm, 2), 'last', r.last) order by r.times desc, r.abs_rm desc) from rep r), '[]'::jsonb)
  ) into res;
  return res;
end $$;

revoke all on function test.admin_branch_meta(text, text, text, text), test.admin_dcc_today(text, date),
  test.admin_dcc_insights(text, date, date) from public;
grant execute on function test.admin_branch_meta(text, text, text, text), test.admin_dcc_today(text, date),
  test.admin_dcc_insights(text, date, date) to anon, authenticated;

-- ===== 012_abc_rebuild.sql
-- 012: uploading the daily MB52 again on the same day emptied this month's ABC (it was deleted to be redone, but only
-- rebuilt when the next daily list is planned). Now it is rebuilt during the upload.
create or replace function test.admin_load_daily(p_token text, p_date date, p_payload jsonb)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare sid uuid; b text; pl jsonb; n int := 0; t test.stock_takes;
begin
  perform test_private.need_admin(p_token);
  if p_date is null or p_date > test_private.today() then raise exception 'Pick the stock date (today or earlier)'; end if;
  insert into test.snapshots (snap_date, meta) values (p_date, coalesce(p_payload -> 'meta', '{}'::jsonb))
    on conflict (snap_date) do update set meta = excluded.meta, loaded_at = now()
    returning id into sid;
  delete from test.snap_stock where snap_id = sid;
  for b in select jsonb_object_keys(p_payload -> 'byBr') loop
    insert into test.snap_stock (snap_id, branch, code, batch, qty, unit_cost, sloc)
    select sid, b, r ->> 0, coalesce(r ->> 1, ''), (r ->> 2)::numeric, nullif(r ->> 3, '')::numeric, r ->> 4
    from jsonb_array_elements(p_payload -> 'byBr' -> b) r;
    n := n + 1;
  end loop;
  for b, pl in select key, value from jsonb_each(coalesce(p_payload -> 'plants', '{}'::jsonb)) loop
    update test.branches set plants = array(select distinct x from unnest(plants || array(select jsonb_array_elements_text(pl))) x where x <> '')
      where name = b;
  end loop;
  insert into test.skus (code, descr)
  select d.key, d.value #>> '{}' from jsonb_each(coalesce(p_payload -> 'descs', '{}'::jsonb)) d
  on conflict (code) do update set descr = case when test.skus.descr = '' then excluded.descr else test.skus.descr end;
  insert into test.skus (code, descr) select distinct code, '' from test.snap_stock where snap_id = sid on conflict (code) do nothing;
  -- ABC of this month is redone from the newest upload until the warehouse's first count of the month is logged
  -- (so a wrong first file doesn't fix the classes for the whole month)
  delete from test.sku_class sc where sc.month = date_trunc('month', p_date)::date and not sc.override
    and sc.branch in (select jsonb_object_keys(p_payload -> 'byBr'))
    and not exists (select 1 from test.count_log l where l.branch = sc.branch and l.count_date >= date_trunc('month', p_date)::date);
  -- ...and rebuilt right away from this upload. Before 012 it was only rebuilt when the next daily list was planned,
  -- so a second upload on the same day left the ABC, the supervisor's plan and the dashboard empty until tomorrow.
  perform test_private.ensure_abc(x, date_trunc('month', p_date)::date, sid) from jsonb_object_keys(p_payload -> 'byBr') x;
  -- refresh open daily counts that use an older or the same upload
  for t in select x.* from test.stock_takes x join test.snapshots s on s.id = x.snap_id
           where x.kind = 'daily' and x.status = 'open' and x.count_date >= p_date and s.snap_date <= p_date loop
    delete from test.sys_stock where take_id = t.id;
    insert into test.sys_stock (take_id, branch, code, batch, qty, unit_cost, sloc)
    select t.id, s.branch, s.code, s.batch, s.qty, s.unit_cost, s.sloc
    from test.snap_stock s where s.snap_id = sid and s.branch = t.branch and s.stype = 'good' and s.code = any (t.skus);
    update test.stock_takes set snap_id = sid where id = t.id;
  end loop;
  delete from test.snapshots where id in (select id from test.snapshots order by snap_date desc offset 14)
    and id not in (select snap_id from test.stock_takes where snap_id is not null and status = 'open');
  return jsonb_build_object('branches', n, 'date', p_date);
end $$;

-- ===== 013_daily_report.sql
-- 013: daily cycle count report: every daily count in a period (or one warehouse), with its SKU/batch results.
-- Used by the Excel export (Daily tab / Dashboard) and the daily sign-off PDF. Admin only, includes RM.
create or replace function test.admin_dcc_report(p_token text, p_from date, p_to date, p_branch text default null)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare res jsonb;
begin
  perform test_private.need_admin(p_token);
  if p_from is null or p_to is null or p_to < p_from then raise exception 'Pick a valid period'; end if;
  if p_to - p_from > 62 then raise exception 'Pick a period of at most 2 months'; end if;
  perform test_private.roll_daily();
  select jsonb_build_object('from', p_from, 'to', p_to, 'tolerance', test_private.setting('tolerance'),
           'takes', coalesce(jsonb_agg(x.j order by x.d, x.sort, x.branch), '[]'::jsonb))
    into res
  from (
    select t.count_date as d, b.sort, b.name as branch, jsonb_build_object(
      'id', t.id, 'branch', b.name, 'region', b.region, 'nom', b.nom, 'date', t.count_date, 'takeStatus', t.status,
      'skipReason', t.skip_reason, 'from', to_char(b.count_from, 'HH24:MI'), 'to', to_char(b.count_to, 'HH24:MI'),
      'plan', coalesce(t.plan, '{}'::jsonb), 'listed', coalesce(array_length(t.skus, 1), 0),
      'snapDate', (select snap_date from test.snapshots where id = t.snap_id),
      'startedAt', ss.st0, 'submittedAt', ss.sub,
      'late', case when ss.sub is not null then (ss.sub at time zone 'Asia/Kuala_Lumpur')::date > t.count_date
                                               or (ss.sub at time zone 'Asia/Kuala_Lumpur')::time > b.count_to end,
      'who', (select string_agg(distinct n, ', ') from test.count_sessions s2 cross join lateral test_private.sess_names(s2.data) n
              where s2.take_id = t.id and test_private.has_qty(s2.data)),
      'photos', (select count(*) from test.session_photos p join test.count_sessions s3 on s3.id = p.session_id where s3.take_id = t.id),
      'lines', (select coalesce(jsonb_agg(jsonb_build_object('code', v.code, 'desc', (select k.descr from test.skus k where k.code = v.code),
                  'batch', v.batch, 'sys', v.sys, 'cost', v.cost, 'phys', v.phys, 'status', v.status, 'v', v.v, 'vv', v.vv,
                  'flag', v.sku_flag, 'pct', v.sku_pct) order by v.code, v.batch), '[]'::jsonb)
                from test_private.variance(t.id) v where v.branch = b.name)
    ) as j
    from test.stock_takes t join test.branches b on b.name = t.branch
    cross join lateral (select min(s.started_at) filter (where test_private.has_qty(s.data)) as st0,
                               min(s.submitted_at) filter (where s.status = 'submitted') as sub
                        from test.count_sessions s where s.take_id = t.id) ss
    where t.kind = 'daily' and t.count_date between p_from and p_to and (p_branch is null or t.branch = p_branch)
  ) x;
  return res;
end $$;

revoke all on function test.admin_dcc_report(text, date, date, text) from public;
grant execute on function test.admin_dcc_report(text, date, date, text) to anon, authenticated;

-- ===== 014_sku_variance.sql
-- 014: SKU variance = total counted minus total system, for every SKU that was counted.
-- Before, the daily log and the dashboard added up only the batches that were counted, so a batch the counter did not
-- find was left out: SKU A1 with 356 counted against 360 in the system showed +116 instead of -4, while its result
-- (WITHIN, from the totals) was right. The daily sign-off PDF and report use the same totals.
create or replace function test_private.sku_var(p_take uuid)
returns table (branch text, code text, sys_q numeric, phys_q numeric, var_q numeric, var_rm numeric, flag text)
language sql stable set search_path = '' as $$
  select v.branch, v.code, sum(coalesce(v.sys, 0)), sum(coalesce(v.phys, 0)),
         sum(coalesce(v.phys, 0)) - sum(coalesce(v.sys, 0)),
         sum((coalesce(v.phys, 0) - coalesce(v.sys, 0)) * v.cost),
         max(v.sku_flag)
  from test_private.variance(p_take) v
  where v.sku_flag not in ('PENDING', 'NOT COUNTED')
  group by v.branch, v.code
$$;

create or replace function test_private.log_take(p_take uuid)
returns void language plpgsql set search_path = '' as $$
declare t test.stock_takes;
begin
  select * into t from test.stock_takes where id = p_take;
  delete from test.count_log where take_id = p_take;
  insert into test.count_log (take_id, branch, code, count_date, kind, sys_q, phys_q, var_q, var_rm, flag)
  select p_take, v.branch, v.code,
         coalesce(t.count_date, (coalesce(t.closed_at, now()) at time zone 'Asia/Kuala_Lumpur')::date), t.kind,
         v.sys_q, v.phys_q, v.var_q, v.var_rm, v.flag
  from test_private.sku_var(p_take) v;
end $$;

create or replace function test_private.dcc_stats(p_from date, p_to date, with_rm boolean)
returns jsonb language plpgsql volatile set search_path = '' as $$
declare res jsonb; td date := test_private.today(); mon date := date_trunc('month', p_to)::date;
begin
  perform test_private.roll_daily();
  create temp table if not exists _lg (branch text, code text, count_date date, var_q numeric, var_rm numeric, flag text) on commit drop;
  delete from pg_temp._lg where true;  -- Supabase blocks DELETE without WHERE from the API
  insert into pg_temp._lg select branch, code, count_date, var_q, var_rm, flag from test.count_log where kind = 'daily' and count_date between p_from and p_to;
  -- today's open counts that are already submitted count too
  insert into pg_temp._lg
  select v.branch, v.code, t.count_date, v.var_q, v.var_rm, v.flag
  from test.stock_takes t cross join lateral test_private.sku_var(t.id) v
  where t.kind = 'daily' and t.status = 'open' and t.count_date between p_from and p_to
    and exists (select 1 from test.count_sessions s where s.take_id = t.id and s.status = 'submitted');

  with days as (select g::date as d from generate_series(p_from, p_to, interval '1 day') g),
  br as (select * from test.branches where active),
  cell as (
    select br.name as branch, days.d,
      case
        when t.id is not null and t.skip_reason is not null then 'skip'
        when t.id is not null and sub.s is not null then case when (sub.s at time zone 'Asia/Kuala_Lumpur')::date > days.d or (sub.s at time zone 'Asia/Kuala_Lumpur')::time > br.count_to then 'late' else 'ontime' end
        when t.id is not null and days.d < td then 'missed'
        when t.id is not null and days.d = td then case when sub.started then 'progress' else 'todo' end
        when days.d > td then 'future'
        when not (extract(isodow from days.d)::int = any (br.work_days)) then 'off'
        else 'none' end as st,
      t.skip_reason
    from br cross join days
    left join test.stock_takes t on t.kind = 'daily' and t.branch = br.name and t.count_date = days.d
    left join lateral (select min(s.submitted_at) filter (where s.status = 'submitted') as s, bool_or(test_private.has_qty(s.data)) as started
                       from test.count_sessions s where s.take_id = t.id) sub on true
  ),
  uni as (select branch, count(*) as n from test.sku_class where month = mon group by branch),
  cov as (select l.branch, count(distinct l.code) as n from test.count_log l join test.sku_class sc on sc.branch = l.branch and sc.month = mon and sc.code = l.code
          where l.count_date >= mon and l.count_date <= p_to group by l.branch),
  covt as (select branch, count(distinct code) as n from pg_temp._lg where count_date >= mon group by branch),
  acc as (select branch, count(*) filter (where flag in ('OK', 'WITHIN')) as ok, count(*) as n,
                 sum(var_rm) as net, sum(abs(var_rm)) as ab, sum(var_q) as netq from pg_temp._lg group by branch),
  pace as (select br.name as branch, test_private.workdays(br, mon, least(p_to, td)) as done, test_private.workdays(br, mon, (mon + interval '1 month - 1 day')::date) as tot from br)
  select jsonb_build_object(
    'from', p_from, 'to', p_to, 'today', td, 'withRm', with_rm,
    'branches', (select jsonb_agg(jsonb_build_object(
        'branch', br.name,
        'cells', (select jsonb_agg(jsonb_build_object('d', c.d, 'st', c.st, 'why', c.skip_reason) order by c.d) from cell c where c.branch = br.name),
        'universe', coalesce(uni.n, 0),
        'covered', greatest(coalesce(cov.n, 0), coalesce(covt.n, 0)),
        'pace', case when pace.tot > 0 then round(pace.done::numeric / pace.tot * 100, 1) end,
        'ok', coalesce(acc.ok, 0), 'counted', coalesce(acc.n, 0),
        'net', case when with_rm then round(acc.net, 2) end, 'abs', case when with_rm then round(acc.ab, 2) end, 'netQ', acc.netq
      ) order by br.sort, br.name)
      from br left join uni on uni.branch = br.name left join cov on cov.branch = br.name left join covt on covt.branch = br.name
      left join acc on acc.branch = br.name left join pace on pace.branch = br.name),
    'trend', (select jsonb_agg(jsonb_build_object('d', days.d,
        'ok', (select count(*) from pg_temp._lg where count_date = days.d and flag in ('OK', 'WITHIN')),
        'n', (select count(*) from pg_temp._lg where count_date = days.d),
        'covered', (select count(distinct (branch, code)) from pg_temp._lg where count_date >= greatest(mon, p_from) and count_date <= days.d)
                   + (select count(distinct (branch, code)) from test.count_log l where l.count_date >= mon and l.count_date < greatest(mon, p_from)),
        'net', case when with_rm then (select round(sum(var_rm), 2) from pg_temp._lg where count_date = days.d) end) order by days.d)
      from days where days.d <= td),
    'universe', (select coalesce(sum(n), 0) from uni),
    'top', case when with_rm then (select coalesce(jsonb_agg(jsonb_build_object('branch', y.branch, 'code', y.code, 'desc', (select descr from test.skus k where k.code = y.code),
          'varQ', y.vq, 'varRm', round(y.vr, 2), 'times', y.times) order by abs(coalesce(y.vr, 0)) desc, abs(y.vq) desc), '[]'::jsonb) from (
        select branch, code, sum(var_q) as vq, sum(var_rm) as vr, count(*) filter (where flag in ('OVER', 'NOT IN SYSTEM')) as times
        from pg_temp._lg group by branch, code having coalesce(sum(var_q), 0) <> 0
        order by abs(coalesce(sum(var_rm), 0)) desc, abs(coalesce(sum(var_q), 0)) desc limit 10) y) end
  ) into res;
  return res;
end $$;

create or replace function test.admin_dcc_insights(p_token text, p_from date, p_to date)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare mon date := date_trunc('month', p_to)::date; td date := test_private.today(); res jsonb;
begin
  perform test_private.need_admin(p_token);
  perform test_private.roll_daily();
  -- results per daily take: closed days from the log, today's submitted counts live
  create temp table if not exists _rs (take_id uuid, branch text, code text, count_date date, var_q numeric, var_rm numeric, flag text) on commit drop;
  delete from pg_temp._rs where true;  -- Supabase blocks DELETE without WHERE from the API
  insert into pg_temp._rs select take_id, branch, code, count_date, var_q, var_rm, flag from test.count_log
    where kind = 'daily' and count_date between p_from and p_to;
  insert into pg_temp._rs
  select t.id, v.branch, v.code, t.count_date, v.var_q, v.var_rm, v.flag
  from test.stock_takes t cross join lateral test_private.sku_var(t.id) v
  where t.kind = 'daily' and t.status = 'open' and t.count_date between p_from and p_to
    and exists (select 1 from test.count_sessions s where s.take_id = t.id and s.status = 'submitted');

  with ses as (
    select t.id as take_id, t.branch, s.started_at, s.submitted_at, s.data,
           (select count(distinct e.value ->> 'code') from jsonb_each(coalesce(s.data -> 'lines', '{}'::jsonb)) e where test_private.line_has_qty(e.value)) as skus
    from test.stock_takes t join test.count_sessions s on s.take_id = t.id
    where t.kind = 'daily' and t.count_date between p_from and p_to and s.status = 'submitted' and test_private.has_qty(s.data)),
  acc as (select take_id, count(*) as n, count(*) filter (where flag in ('OK', 'WITHIN')) as ok from pg_temp._rs group by take_id),
  per as (select n.n as name, ses.* from ses cross join lateral test_private.sess_names(ses.data) n(n)),
  cnt as (
    select per.name, string_agg(distinct per.branch, ', ') as branches, count(distinct per.take_id) as days, sum(per.skus) as skus,
           round(sum(greatest(extract(epoch from per.submitted_at - per.started_at), 0)) / 60) as minutes,
           sum(coalesce(acc.ok, 0)) as ok, sum(coalesce(acc.n, 0)) as n
    from per left join acc using (take_id) group by per.name),
  cls as (select branch, code, cls from test.sku_class where month = mon),
  tgt as (select (test_private.setting('dcc_target') ->> 'A')::int as a, (test_private.setting('dcc_target') ->> 'B')::int as b, (test_private.setting('dcc_target') ->> 'C')::int as c),
  times as (select l.branch, l.code, count(*) as n from test.count_log l where l.count_date >= mon and l.count_date <= p_to group by l.branch, l.code),
  times2 as (  -- today's submitted counts are not in the log yet
    select r.branch, r.code, count(*) as n from pg_temp._rs r
    where r.count_date >= mon and not exists (select 1 from test.count_log l where l.take_id = r.take_id and l.code = r.code) group by r.branch, r.code),
  abc as (
    select c.branch, c.cls, count(*) as skus,
           max(case c.cls when 'A' then tgt.a when 'B' then tgt.b else tgt.c end) as target,
           sum(coalesce(x.n, 0) + coalesce(y.n, 0)) as times,
           count(*) filter (where coalesce(x.n, 0) + coalesce(y.n, 0) > 0) as once
    from cls c cross join tgt left join times x on x.branch = c.branch and x.code = c.code left join times2 y on y.branch = c.branch and y.code = c.code
    group by c.branch, c.cls),
  pace as (select name as branch, case when test_private.workdays(b, mon, (mon + interval '1 month - 1 day')::date) > 0
             then round(test_private.workdays(b, mon, least(p_to, td))::numeric / test_private.workdays(b, mon, (mon + interval '1 month - 1 day')::date) * 100, 1) end as pace
           from test.branches b where active),
  mix as (select branch, count(*) filter (where flag = 'OK') as ok, count(*) filter (where flag = 'WITHIN') as within,
                 count(*) filter (where flag = 'OVER') as over, count(*) filter (where flag = 'NOT IN SYSTEM') as nis
          from pg_temp._rs group by branch),
  rep as (select branch, code, count(*) filter (where flag in ('OVER', 'NOT IN SYSTEM')) as times, sum(var_q) as net_q, sum(abs(coalesce(var_rm, 0))) as abs_rm,
                 max(count_date) filter (where flag in ('OVER', 'NOT IN SYSTEM')) as last
          from pg_temp._rs group by branch, code having count(*) filter (where flag in ('OVER', 'NOT IN SYSTEM')) >= 2)
  select jsonb_build_object('from', p_from, 'to', p_to, 'month', mon,
    'counters', coalesce((select jsonb_agg(jsonb_build_object('name', name, 'branches', branches, 'days', days, 'skus', skus, 'minutes', minutes, 'ok', ok, 'n', n)
                          order by skus desc, name) from cnt), '[]'::jsonb),
    'abc', coalesce((select jsonb_agg(jsonb_build_object('branch', abc.branch, 'cls', abc.cls, 'skus', abc.skus, 'target', abc.target, 'times', abc.times, 'once', abc.once, 'pace', pace.pace)
                     order by abc.branch, abc.cls) from abc left join pace using (branch)), '[]'::jsonb),
    'mix', coalesce((select jsonb_agg(jsonb_build_object('branch', branch, 'ok', ok, 'within', within, 'over', over, 'nis', nis)) from mix), '[]'::jsonb),
    'repeat', coalesce((select jsonb_agg(jsonb_build_object('branch', r.branch, 'code', r.code, 'desc', (select descr from test.skus k where k.code = r.code),
                          'times', r.times, 'netQ', r.net_q, 'absRm', round(r.abs_rm, 2), 'last', r.last) order by r.times desc, r.abs_rm desc) from rep r), '[]'::jsonb)
  ) into res;
  return res;
end $$;

-- results already logged with the old rule are logged again
select test_private.log_take(id) from test.stock_takes where id in (select distinct take_id from test.count_log);

-- ===== 015_stock_type.sql
-- 015: good or bad stock. A monthly stock take counts ONE kind (chosen in the wizard; good by default, so nothing changes
-- unless HQ picks bad). The MB52 upload keeps the bad-stock locations (BS00, BS01, SH00) apart instead of dropping them.
alter table test.stock_takes add column if not exists stock_type text not null default 'good';
do $$ begin
  if not exists (select 1 from pg_constraint where conname = 'stock_takes_stock_type_chk') then
    alter table test.stock_takes add constraint stock_takes_stock_type_chk check (stock_type in ('good', 'bad'));
  end if;
end $$;

create or replace function test_private.take_json(t test.stock_takes)
returns jsonb language sql stable set search_path = '' as $$
  select jsonb_build_object('id', t.id, 'name', t.name, 'status', t.status, 'closed', t.status = 'closed',
    'scope', t.scope, 'mode', t.mode, 'skuCount', coalesce(array_length(t.skus, 1), 0), 'resetId', t.reset_id,
    'startedAt', t.started_at, 'openedAt', t.opened_at, 'closedAt', t.closed_at,
    'kind', t.kind, 'branch', t.branch, 'countDate', t.count_date, 'skipReason', t.skip_reason, 'stockType', t.stock_type,
    'countTo', case when t.kind = 'daily' then (select to_char(b.count_to, 'HH24:MI') from test.branches b where b.name = t.branch) end)
$$;

-- Draft only. Changing the kind removes an MB52 already loaded for the other kind, so it has to be uploaded again.
create or replace function test.admin_set_stock_type(p_token text, p_type text)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare t test.stock_takes;
begin
  perform test_private.need_admin(p_token);
  if p_type not in ('good', 'bad') then raise exception 'Pick good or bad stock'; end if;
  t := test_private.cur();
  if t.status <> 'draft' then raise exception 'OPEN: good or bad stock can only be changed before counting opens.'; end if;
  if t.stock_type <> p_type then
    delete from test.sys_stock where take_id = t.id;
    delete from test.mb52_meta where take_id = t.id;
    update test.stock_takes set stock_type = p_type where id = t.id returning * into t;
  end if;
  return test_private.take_json(t);
end $$;
revoke execute on function test.admin_set_stock_type(text, text) from public;
grant execute on function test.admin_set_stock_type(text, text) to anon, authenticated;

create or replace function test.admin_load_daily(p_token text, p_date date, p_payload jsonb)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare sid uuid; b text; pl jsonb; n int := 0; t test.stock_takes;
begin
  perform test_private.need_admin(p_token);
  if p_date is null or p_date > test_private.today() then raise exception 'Pick the stock date (today or earlier)'; end if;
  insert into test.snapshots (snap_date, meta) values (p_date, coalesce(p_payload -> 'meta', '{}'::jsonb))
    on conflict (snap_date) do update set meta = excluded.meta, loaded_at = now()
    returning id into sid;
  delete from test.snap_stock where snap_id = sid;
  for b in select jsonb_object_keys(p_payload -> 'byBr') loop
    insert into test.snap_stock (snap_id, branch, code, batch, qty, unit_cost, sloc)
    select sid, b, r ->> 0, coalesce(r ->> 1, ''), (r ->> 2)::numeric, nullif(r ->> 3, '')::numeric, r ->> 4
    from jsonb_array_elements(p_payload -> 'byBr' -> b) r;
    n := n + 1;
  end loop;
  -- bad stock (BS00, BS01, SH00) is kept apart: daily lists, ABC and good-stock counts never use it
  for b in select jsonb_object_keys(coalesce(p_payload -> 'byBrBad', '{}'::jsonb)) loop
    insert into test.snap_stock (snap_id, branch, code, batch, qty, unit_cost, sloc, stype)
    select sid, b, r ->> 0, coalesce(r ->> 1, ''), (r ->> 2)::numeric, nullif(r ->> 3, '')::numeric, r ->> 4, 'bad'
    from jsonb_array_elements(p_payload -> 'byBrBad' -> b) r;
  end loop;
  for b, pl in select key, value from jsonb_each(coalesce(p_payload -> 'plants', '{}'::jsonb)) loop
    update test.branches set plants = array(select distinct x from unnest(plants || array(select jsonb_array_elements_text(pl))) x where x <> '')
      where name = b;
  end loop;
  insert into test.skus (code, descr)
  select d.key, d.value #>> '{}' from jsonb_each(coalesce(p_payload -> 'descs', '{}'::jsonb)) d
  on conflict (code) do update set descr = case when test.skus.descr = '' then excluded.descr else test.skus.descr end;
  insert into test.skus (code, descr) select distinct code, '' from test.snap_stock where snap_id = sid on conflict (code) do nothing;
  -- ABC of this month is redone from the newest upload until the warehouse's first count of the month is logged
  -- (so a wrong first file doesn't fix the classes for the whole month)
  delete from test.sku_class sc where sc.month = date_trunc('month', p_date)::date and not sc.override
    and sc.branch in (select jsonb_object_keys(p_payload -> 'byBr'))
    and not exists (select 1 from test.count_log l where l.branch = sc.branch and l.count_date >= date_trunc('month', p_date)::date);
  -- ...and rebuilt right away from this upload. Before 012 it was only rebuilt when the next daily list was planned,
  -- so a second upload on the same day left the ABC, the supervisor's plan and the dashboard empty until tomorrow.
  perform test_private.ensure_abc(x, date_trunc('month', p_date)::date, sid) from jsonb_object_keys(p_payload -> 'byBr') x;
  -- refresh open daily counts that use an older or the same upload
  for t in select x.* from test.stock_takes x join test.snapshots s on s.id = x.snap_id
           where x.kind = 'daily' and x.status = 'open' and x.count_date >= p_date and s.snap_date <= p_date loop
    delete from test.sys_stock where take_id = t.id;
    insert into test.sys_stock (take_id, branch, code, batch, qty, unit_cost, sloc)
    select t.id, s.branch, s.code, s.batch, s.qty, s.unit_cost, s.sloc
    from test.snap_stock s where s.snap_id = sid and s.branch = t.branch and s.stype = 'good' and s.code = any (t.skus);
    update test.stock_takes set snap_id = sid where id = t.id;
  end loop;
  delete from test.snapshots where id in (select id from test.snapshots order by snap_date desc offset 14)
    and id not in (select snap_id from test.stock_takes where snap_id is not null and status = 'open');
  return jsonb_build_object('branches', n, 'date', p_date);
end $$;

-- ===== 016_kpi.sql
-- 016: KPI dashboard.
--   KPI001 Daily Cycle Count = days passed / HKE. A day passes when the daily count is submitted the same day with at least
--   dcc_min_skus (10) SKUs counted. HKE = the warehouse's working days, less holidays, less days a monthly stock take was open
--   at the warehouse, less days without a daily list (no MB52 uploaded: HQ's side). A day the supervisor skipped fails.
--   KPI002 Stock Take = IRA by value from the month-end stock take (stock_takes.kpi_month): 1 - sum |SKU variance RM| / system RM.
insert into test.settings (key, value) values ('dcc_min_skus', '10'::jsonb) on conflict (key) do nothing;

create table if not exists test.holidays (
  id bigserial primary key,
  day date not null,
  name text not null default '',
  branches text[] not null default '{}',   -- empty = every warehouse (national holiday)
  created_at timestamptz not null default now()
);
alter table test.holidays enable row level security;
alter table test.stock_takes add column if not exists kpi_month date;

create or replace function test_private.plan_daily(p_branch text, d date)
returns test.stock_takes language plpgsql set search_path = '' as $$
declare b test.branches; t test.stock_takes; m test.stock_takes := test_private.cur(); sid uuid; mon date := date_trunc('month', d)::date;
        w int; r int; quota int; tgt jsonb := coalesce(test_private.setting('dcc_target'), '{"A":4,"B":2,"C":1}'::jsonb);
        picks text[]; trig text[]; allc text[]; pl jsonb; mn int := coalesce((test_private.setting('dcc_min_skus') #>> '{}')::int, 10);
begin
  select * into t from test.stock_takes where kind = 'daily' and branch = p_branch and count_date = d;
  if found then return t; end if;
  if coalesce((test_private.setting('dcc_enabled') #>> '{}')::boolean, false) is not true then return null; end if;
  select * into b from test.branches where name = p_branch and active;
  if not found or not (extract(isodow from d)::int = any (b.work_days)) then return null; end if;
  if m.status = 'open' and exists (select 1 from test_private.scoped_sys(m.id) s where s.branch = p_branch) then return null; end if;
  select id into sid from test.snapshots where snap_date <= d order by snap_date desc limit 1;
  if sid is null then return null; end if;
  perform test_private.ensure_abc(p_branch, mon, sid);
  w := greatest(test_private.workdays(b, mon, (mon + interval '1 month - 1 day')::date), 1);
  r := greatest(test_private.workdays(b, d, (mon + interval '1 month - 1 day')::date), 1);

  create temp table if not exists _due (code text, cls text, need int, gap int, since int, val numeric) on commit drop;
  delete from pg_temp._due where true;  -- Supabase blocks DELETE without WHERE from the API
  insert into pg_temp._due
  select sc.code, sc.cls,
         greatest(0, coalesce((tgt ->> sc.cls)::int, 1) - (select count(*) from test.count_log l where l.branch = p_branch and l.code = sc.code and l.count_date >= mon and l.count_date < d))::int,
         greatest(1, floor(w::numeric / greatest(coalesce((tgt ->> sc.cls)::int, 1), 1))::int - 1),
         coalesce(d - (select max(l.count_date) from test.count_log l where l.branch = p_branch and l.code = sc.code and l.count_date < d), 9999),
         sc.value
  from test.sku_class sc where sc.branch = p_branch and sc.month = mon;

  quota := ceil((select coalesce(sum(need), 0) from pg_temp._due)::numeric / r)::int;
  select coalesce(array_agg(code), '{}') into picks from (
    select code from pg_temp._due where need > 0 and since >= gap order by cls, since desc, val desc, code limit quota) x;
  if coalesce(array_length(picks, 1), 0) < quota then
    picks := picks || coalesce((select array_agg(code) from (
      select code from pg_temp._due where need > 0 and not (code = any (picks)) order by cls, since desc, val desc, code
      limit quota - coalesce(array_length(picks, 1), 0)) y), '{}');
  end if;
  -- next-day recount: SKUs outside tolerance (or found without system stock) on the previous daily count
  select coalesce(array_agg(l.code), '{}') into trig from test.count_log l
  where l.take_id = (select id from test.stock_takes where kind = 'daily' and branch = p_branch and count_date < d
                     and status = 'closed' and skip_reason is null order by count_date desc limit 1)
    and l.flag in ('OVER', 'NOT IN SYSTEM');
  allc := array(select distinct x from unnest(picks || trig) x order by 1);
  -- KPI001 needs at least dcc_min_skus SKUs a day: top up with the next SKUs in the ABC queue (or every SKU if fewer)
  if coalesce(array_length(allc, 1), 0) < mn then
    allc := array(select distinct x from unnest(allc || coalesce((select array_agg(code) from (
      select code from pg_temp._due where not (code = any (allc)) order by (need > 0) desc, cls, since desc, val desc, code
      limit mn - coalesce(array_length(allc, 1), 0)) z), '{}')) x order by 1);
  end if;
  if coalesce(array_length(allc, 1), 0) = 0 then return null; end if;
  select jsonb_object_agg(x, case when x = any (trig) then 'R' else coalesce((select cls from pg_temp._due where code = x), 'C') end) into pl from unnest(allc) x;

  insert into test.stock_takes (name, kind, branch, count_date, scope, skus, mode, status, opened_at, snap_id, plan)
  values ('Daily ' || to_char(d, 'DD Mon YYYY'), 'daily', p_branch, d, 'partial', allc, 'single', 'open', now(), sid, pl)
  on conflict (branch, count_date) where kind = 'daily' do nothing
  returning * into t;
  if t.id is null then
    select * into t from test.stock_takes where kind = 'daily' and branch = p_branch and count_date = d;
    return t;
  end if;
  insert into test.sys_stock (take_id, branch, code, batch, qty, unit_cost, sloc)
  select t.id, s.branch, s.code, s.batch, s.qty, s.unit_cost, s.sloc
  from test.snap_stock s where s.snap_id = sid and s.branch = p_branch and s.stype = 'good' and s.code = any (allc);
  return t;
end $$;

create or replace function test.admin_settings(p_token text, p_patch jsonb)
returns void language plpgsql volatile security definer set search_path = '' as $$
declare k text; v jsonb;
begin
  perform test_private.need_admin(p_token);
  for k, v in select * from jsonb_each(p_patch) loop
    if k in ('title', 'tolerance', 'photo_min', 'photo_max', 'photo_roles', 'dash_level', 'dcc_enabled', 'dcc_abc', 'dcc_target', 'dcc_min_skus') or k like 'x_%' then
      if k = 'tolerance' and ((v #>> '{}')::numeric < 0 or (v #>> '{}')::numeric > 100) then raise exception 'Tolerance must be 0-100'; end if;
      if k = 'dash_level' and (v #>> '{}') not in ('progress', 'qty', 'value') then raise exception 'Bad dashboard level'; end if;
      if k = 'dcc_abc' and not ((v ->> 'a')::numeric > 0 and (v ->> 'a')::numeric < (v ->> 'b')::numeric and (v ->> 'b')::numeric < 100) then
        raise exception 'ABC: A must be below B, both between 0 and 100'; end if;
      if k = 'dcc_target' and not ((v ->> 'A')::int between 1 and 31 and (v ->> 'B')::int between 1 and 31 and (v ->> 'C')::int between 1 and 31) then
        raise exception 'Counts per month must be 1-31'; end if;
      if k = 'dcc_min_skus' and not ((v #>> '{}')::int between 1 and 50) then raise exception 'Minimum SKUs a day must be 1-50'; end if;
      insert into test.settings (key, value) values (k, v) on conflict (key) do update set value = excluded.value, updated_at = now();
    else
      raise exception 'Unknown setting %', k;
    end if;
  end loop;
end $$;

create or replace function test.admin_holidays(p_token text, p_add jsonb default null, p_delete bigint default null)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
begin
  perform test_private.need_admin(p_token);
  if p_delete is not null then delete from test.holidays where id = p_delete; end if;
  if p_add is not null then
    if (p_add ->> 'day') is null then raise exception 'Pick the date'; end if;
    insert into test.holidays (day, name, branches)
    values ((p_add ->> 'day')::date, btrim(coalesce(p_add ->> 'name', '')),
            coalesce(array(select jsonb_array_elements_text(coalesce(p_add -> 'branches', '[]'::jsonb))), '{}'));
  end if;
  return coalesce((select jsonb_agg(jsonb_build_object('id', id, 'day', day, 'name', name, 'branches', branches) order by day, name)
                   from test.holidays where day >= date_trunc('year', test_private.today()) - interval '1 year'), '[]'::jsonb);
end $$;

-- mark a monthly good-stock take as the month-end stock take of a month (null = not a KPI stock take)
create or replace function test.admin_set_kpi_month(p_token text, p_take uuid, p_month date)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare t test.stock_takes;
begin
  perform test_private.need_admin(p_token);
  select * into t from test.stock_takes where id = p_take;
  if not found or t.kind <> 'monthly' then raise exception 'Pick a monthly stock take'; end if;
  if p_month is not null and t.stock_type <> 'good' then raise exception 'Only a good-stock stock take counts for KPI002'; end if;
  update test.stock_takes set kpi_month = case when p_month is null then null else date_trunc('month', p_month)::date end
   where id = p_take returning * into t;
  return jsonb_build_object('id', t.id, 'kpiMonth', t.kpi_month);
end $$;

-- KPI001 cells of one warehouse for one month: st = pass / late / under / skip / missed / pending / future / off / holiday / monthly / nolist
create or replace function test_private.kpi1_cells(b test.branches, mon date)
returns table (d date, st text, skus int, sub timestamptz, why text)
language sql stable set search_path = '' as $$
  with days as (select g::date as d from generate_series(mon, (mon + interval '1 month - 1 day')::date, interval '1 day') g),
  mn as (select coalesce((test_private.setting('dcc_min_skus') #>> '{}')::int, 10) as v),
  td as (select test_private.today() as v),
  x as (
    select days.d, t.id as tid, t.skip_reason,
      (select min(s.submitted_at) from test.count_sessions s where s.take_id = t.id and s.status = 'submitted') as sub,
      (select count(distinct e.value ->> 'code') from test.count_sessions s cross join lateral jsonb_each(coalesce(s.data -> 'lines', '{}'::jsonb)) e
        where s.take_id = t.id and s.status = 'submitted' and test_private.line_has_qty(e.value))::int as skus,
      exists (select 1 from test.holidays h where h.day = days.d and (cardinality(h.branches) = 0 or b.name = any (h.branches))) as hol,
      (select h.name from test.holidays h where h.day = days.d and (cardinality(h.branches) = 0 or b.name = any (h.branches)) limit 1) as holname,
      exists (select 1 from test.stock_takes m where m.kind = 'monthly' and m.opened_at is not null
              and (m.opened_at at time zone 'Asia/Kuala_Lumpur')::date <= days.d
              and (coalesce(m.closed_at, now()) at time zone 'Asia/Kuala_Lumpur')::date >= days.d
              and exists (select 1 from test.sys_stock y where y.take_id = m.id and y.branch = b.name)) as mopen
    from days left join test.stock_takes t on t.kind = 'daily' and t.branch = b.name and t.count_date = days.d
  )
  select x.d,
    case when not (extract(isodow from x.d)::int = any (b.work_days)) then 'off'
         when x.hol then 'holiday'
         when x.tid is null and x.mopen then 'monthly'
         when x.d > (select v from td) then 'future'
         when x.tid is null and x.d = (select v from td) then 'pending'
         when x.tid is null then 'nolist'
         when x.skip_reason is not null then 'skip'
         when x.sub is null and x.d < (select v from td) then 'missed'
         when x.sub is null then 'pending'
         when (x.sub at time zone 'Asia/Kuala_Lumpur')::date > x.d then 'late'
         when x.skus < (select v from mn) then 'under'
         else 'pass' end,
    x.skus, x.sub, coalesce(x.skip_reason, x.holname)
  from x order by x.d
$$;

create or replace function test_private.kpi2(p_take uuid)
returns table (branch text, sys_rm numeric, abs_rm numeric, skus int)
language sql stable set search_path = '' as $$
  -- a SKU nobody counted (or Ops/Finance never agreed on) counts as not found: its whole system value is the variance
  select s.branch, s.sys_rm, coalesce(v.abs_rm, 0) + coalesce(s.miss_rm, 0), s.skus from
    (select l.branch, sum(coalesce(l.sys, 0) * coalesce(l.cost, 0)) as sys_rm, count(distinct l.code)::int as skus,
            sum(coalesce(l.sys, 0) * coalesce(l.cost, 0)) filter (where l.sku_flag in ('NOT COUNTED', 'PENDING')) as miss_rm
       from test_private.variance(p_take) l group by l.branch) s
  left join (select branch, sum(abs(coalesce(var_rm, 0))) as abs_rm from test_private.sku_var(p_take) group by branch) v using (branch)
$$;

-- full = admin (RM, top SKUs). Public view: no RM and no SKUs; the stock take IRA % only when the public dashboard level is "value".
create or replace function test_private.kpi_json(mon date, p_full boolean)
returns jsonb language plpgsql volatile set search_path = '' as $$
declare res jsonb; tk test.stock_takes; trend jsonb := '[]'::jsonb; m date; t2 test.stock_takes; p int; h int;
        show2 boolean := p_full or coalesce(test_private.setting('dash_level') #>> '{}', 'progress') = 'value';
begin
  perform test_private.roll_daily();
  select * into tk from test.stock_takes where kind = 'monthly' and kpi_month = mon and status = 'closed' and stock_type = 'good' order by closed_at desc limit 1;
  for i in reverse 5..0 loop
    m := (mon - make_interval(months => i))::date;
    select count(*) filter (where c.st = 'pass'), count(*) filter (where c.st in ('pass', 'late', 'under', 'skip', 'missed'))
      into p, h from test.branches b cross join lateral test_private.kpi1_cells(b, m) c where b.active;
    t2 := null;
    select * into t2 from test.stock_takes where kind = 'monthly' and kpi_month = m and status = 'closed' and stock_type = 'good' order by closed_at desc limit 1;
    trend := trend || jsonb_build_object('month', m, 'pass', p, 'hke', h,
      'ira', case when show2 and t2.id is not null then (select case when sum(sys_rm) > 0 then round(1 - sum(abs_rm) / sum(sys_rm), 6) end from test_private.kpi2(t2.id)) end);
  end loop;
  select jsonb_build_object('month', mon, 'today', test_private.today(), 'minSkus', coalesce((test_private.setting('dcc_min_skus') #>> '{}')::int, 10), 'full', p_full, 'kpi2Hidden', not show2,
    'kpi2Ira', case when show2 and tk.id is not null then (select round(1 - sum(k.abs_rm) / nullif(sum(k.sys_rm), 0), 6) from test_private.kpi2(tk.id) k join test.branches b on b.name = k.branch and b.active) end,
    'kpi2Take', case when tk.id is not null and show2 then jsonb_build_object('id', case when p_full then tk.id end, 'name', tk.name, 'closedAt', tk.closed_at) end,
    'trend', trend,
    'branches', (select jsonb_agg(jsonb_build_object('branch', b.name, 'region', b.region, 'nom', b.nom,
        'cells', (select jsonb_agg(jsonb_build_object('d', c.d, 'st', c.st, 'skus', c.skus, 'sub', c.sub, 'why', c.why) order by c.d) from test_private.kpi1_cells(b, mon) c),
        'kpi2', case when show2 then (select jsonb_build_object('sysRm', case when p_full then round(k.sys_rm, 2) end, 'absRm', case when p_full then round(k.abs_rm, 2) end, 'skus', k.skus,
                   'ira', case when k.sys_rm > 0 then round(1 - k.abs_rm / k.sys_rm, 6) end) from test_private.kpi2(tk.id) k where k.branch = b.name) end,
        'top', case when not p_full then '[]'::jsonb else (select coalesce(jsonb_agg(jsonb_build_object('code', v.code, 'desc', (select descr from test.skus s where s.code = v.code), 'varQ', v.var_q, 'varRm', round(v.var_rm, 2)) order by abs(coalesce(v.var_rm, 0)) desc), '[]'::jsonb)
                from (select * from test_private.sku_var(tk.id) v where v.branch = b.name and coalesce(v.var_rm, 0) <> 0 order by abs(v.var_rm) desc limit 5) v) end
      ) order by b.sort, b.name) from test.branches b where b.active)
  ) into res;
  return res;
end $$;

create or replace function test.admin_kpi(p_token text, p_month date default null)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
begin
  perform test_private.need_admin(p_token);
  return test_private.kpi_json(date_trunc('month', coalesce(p_month, test_private.today()))::date, true);
end $$;

-- public dashboard (no login): the last 6 months only
create or replace function test.public_kpi(p_month date default null)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare mon date := date_trunc('month', coalesce(p_month, test_private.today()))::date;
begin
  if mon > date_trunc('month', test_private.today()) or mon < (date_trunc('month', test_private.today()) - interval '5 months') then raise exception 'Pick one of the last 6 months'; end if;
  return test_private.kpi_json(mon, false);
end $$;

revoke all on function test.admin_holidays(text, jsonb, bigint), test.admin_set_kpi_month(text, uuid, date), test.admin_kpi(text, date), test.public_kpi(date), test_private.kpi_json(date, boolean) from public;
grant execute on function test.admin_holidays(text, jsonb, bigint), test.admin_set_kpi_month(text, uuid, date), test.admin_kpi(text, date), test.public_kpi(date) to anon, authenticated;

create or replace function test_private.take_json(t test.stock_takes)
returns jsonb language sql stable set search_path = '' as $$
  select jsonb_build_object('id', t.id, 'name', t.name, 'status', t.status, 'closed', t.status = 'closed',
    'scope', t.scope, 'mode', t.mode, 'skuCount', coalesce(array_length(t.skus, 1), 0), 'resetId', t.reset_id,
    'startedAt', t.started_at, 'openedAt', t.opened_at, 'closedAt', t.closed_at,
    'kind', t.kind, 'branch', t.branch, 'countDate', t.count_date, 'skipReason', t.skip_reason, 'stockType', t.stock_type, 'kpiMonth', t.kpi_month,
    'countTo', case when t.kind = 'daily' then (select to_char(b.count_to, 'HH24:MI') from test.branches b where b.name = t.branch) end)
$$;

-- ===== 017_release_stop.sql
-- 017: daily counts are released by HQ's MB52 of the day (no more lists from old stock), HQ can stop / resume a
-- warehouse's daily count, delete one count, and stop & reset a monthly stock take. Late release moves the deadline.

-- a daily count HQ stopped for one warehouse and day (no list is made while this row exists)
create table if not exists test.daily_stop (branch text not null, day date not null, at timestamptz not null default now(), primary key (branch, day));
alter table test.daily_stop enable row level security;
-- deadline of a daily count when HQ released it late (window length counted from the release)
alter table test.stock_takes add column if not exists due_to time;

-- why a warehouse can't count today yet: 'stopped' (HQ stopped it), 'release' (HQ hasn't uploaded today's MB52), else null
create or replace function test_private.daily_wait(p_branch text, d date)
returns text language plpgsql stable set search_path = '' as $$
declare b test.branches; m test.stock_takes := test_private.cur();
begin
  if coalesce((test_private.setting('dcc_enabled') #>> '{}')::boolean, false) is not true then return null; end if;
  select * into b from test.branches where name = p_branch and active;
  if not found or not (extract(isodow from d)::int = any (b.work_days)) then return null; end if;
  if m.status = 'open' and exists (select 1 from test_private.scoped_sys(m.id) s where s.branch = p_branch) then return null; end if;
  if exists (select 1 from test.stock_takes where kind = 'daily' and branch = p_branch and count_date = d) then return null; end if;
  if exists (select 1 from test.daily_stop where branch = p_branch and day = d) then return 'stopped'; end if;
  if not exists (select 1 from test.snapshots where snap_date = d) then return 'release'; end if;
  return null;
end $$;


create or replace function test_private.plan_daily(p_branch text, d date)
returns test.stock_takes language plpgsql set search_path = '' as $$
declare b test.branches; t test.stock_takes; m test.stock_takes := test_private.cur(); sid uuid; rel timestamptz; due time; mon date := date_trunc('month', d)::date;
        w int; r int; quota int; tgt jsonb := coalesce(test_private.setting('dcc_target'), '{"A":4,"B":2,"C":1}'::jsonb);
        picks text[]; trig text[]; allc text[]; pl jsonb; mn int := coalesce((test_private.setting('dcc_min_skus') #>> '{}')::int, 10);
begin
  select * into t from test.stock_takes where kind = 'daily' and branch = p_branch and count_date = d;
  if found then return t; end if;
  if coalesce((test_private.setting('dcc_enabled') #>> '{}')::boolean, false) is not true then return null; end if;
  select * into b from test.branches where name = p_branch and active;
  if not found or not (extract(isodow from d)::int = any (b.work_days)) then return null; end if;
  if m.status = 'open' and exists (select 1 from test_private.scoped_sys(m.id) s where s.branch = p_branch) then return null; end if;
  if exists (select 1 from test.daily_stop where branch = p_branch and day = d) then return null; end if;
  -- released only by HQ's MB52 of that very day
  select id, loaded_at into sid, rel from test.snapshots where snap_date = d;
  if sid is null then return null; end if;
  -- released after the window opened: the warehouse still gets the full window length, from the release
  if (rel at time zone 'Asia/Kuala_Lumpur')::date = d and (rel at time zone 'Asia/Kuala_Lumpur')::time > b.count_from then
    due := least(time '23:59', greatest(b.count_to, (rel at time zone 'Asia/Kuala_Lumpur')::time + (b.count_to - b.count_from)));
    if due = b.count_to then due := null; end if;
  end if;
  perform test_private.ensure_abc(p_branch, mon, sid);
  w := greatest(test_private.workdays(b, mon, (mon + interval '1 month - 1 day')::date), 1);
  r := greatest(test_private.workdays(b, d, (mon + interval '1 month - 1 day')::date), 1);

  create temp table if not exists _due (code text, cls text, need int, gap int, since int, val numeric) on commit drop;
  delete from pg_temp._due where true;  -- Supabase blocks DELETE without WHERE from the API
  insert into pg_temp._due
  select sc.code, sc.cls,
         greatest(0, coalesce((tgt ->> sc.cls)::int, 1) - (select count(*) from test.count_log l where l.branch = p_branch and l.code = sc.code and l.count_date >= mon and l.count_date < d))::int,
         greatest(1, floor(w::numeric / greatest(coalesce((tgt ->> sc.cls)::int, 1), 1))::int - 1),
         coalesce(d - (select max(l.count_date) from test.count_log l where l.branch = p_branch and l.code = sc.code and l.count_date < d), 9999),
         sc.value
  from test.sku_class sc where sc.branch = p_branch and sc.month = mon;

  quota := ceil((select coalesce(sum(need), 0) from pg_temp._due)::numeric / r)::int;
  select coalesce(array_agg(code), '{}') into picks from (
    select code from pg_temp._due where need > 0 and since >= gap order by cls, since desc, val desc, code limit quota) x;
  if coalesce(array_length(picks, 1), 0) < quota then
    picks := picks || coalesce((select array_agg(code) from (
      select code from pg_temp._due where need > 0 and not (code = any (picks)) order by cls, since desc, val desc, code
      limit quota - coalesce(array_length(picks, 1), 0)) y), '{}');
  end if;
  -- next-day recount: SKUs outside tolerance (or found without system stock) on the previous daily count
  select coalesce(array_agg(l.code), '{}') into trig from test.count_log l
  where l.take_id = (select id from test.stock_takes where kind = 'daily' and branch = p_branch and count_date < d
                     and status = 'closed' and skip_reason is null order by count_date desc limit 1)
    and l.flag in ('OVER', 'NOT IN SYSTEM');
  allc := array(select distinct x from unnest(picks || trig) x order by 1);
  -- KPI001 needs at least dcc_min_skus SKUs a day: top up with the next SKUs in the ABC queue (or every SKU if fewer)
  if coalesce(array_length(allc, 1), 0) < mn then
    allc := array(select distinct x from unnest(allc || coalesce((select array_agg(code) from (
      select code from pg_temp._due where not (code = any (allc)) order by (need > 0) desc, cls, since desc, val desc, code
      limit mn - coalesce(array_length(allc, 1), 0)) z), '{}')) x order by 1);
  end if;
  if coalesce(array_length(allc, 1), 0) = 0 then return null; end if;
  select jsonb_object_agg(x, case when x = any (trig) then 'R' else coalesce((select cls from pg_temp._due where code = x), 'C') end) into pl from unnest(allc) x;

  insert into test.stock_takes (name, kind, branch, count_date, scope, skus, mode, status, opened_at, snap_id, plan, due_to)
  values ('Daily ' || to_char(d, 'DD Mon YYYY'), 'daily', p_branch, d, 'partial', allc, 'single', 'open', now(), sid, pl, due)
  on conflict (branch, count_date) where kind = 'daily' do nothing
  returning * into t;
  if t.id is null then
    select * into t from test.stock_takes where kind = 'daily' and branch = p_branch and count_date = d;
    return t;
  end if;
  insert into test.sys_stock (take_id, branch, code, batch, qty, unit_cost, sloc)
  select t.id, s.branch, s.code, s.batch, s.qty, s.unit_cost, s.sloc
  from test.snap_stock s where s.snap_id = sid and s.branch = p_branch and s.stype = 'good' and s.code = any (allc);
  return t;
end $$;

create or replace function test_private.take_json(t test.stock_takes)
returns jsonb language sql stable set search_path = '' as $$
  select jsonb_build_object('id', t.id, 'name', t.name, 'status', t.status, 'closed', t.status = 'closed',
    'scope', t.scope, 'mode', t.mode, 'skuCount', coalesce(array_length(t.skus, 1), 0), 'resetId', t.reset_id,
    'startedAt', t.started_at, 'openedAt', t.opened_at, 'closedAt', t.closed_at,
    'kind', t.kind, 'branch', t.branch, 'countDate', t.count_date, 'skipReason', t.skip_reason, 'stockType', t.stock_type, 'kpiMonth', t.kpi_month,
    'countTo', case when t.kind = 'daily' then coalesce(to_char(t.due_to, 'HH24:MI'), (select to_char(b.count_to, 'HH24:MI') from test.branches b where b.name = t.branch)) end)
$$;

create or replace function test_private.dcc_stats(p_from date, p_to date, with_rm boolean)
returns jsonb language plpgsql volatile set search_path = '' as $$
declare res jsonb; td date := test_private.today(); mon date := date_trunc('month', p_to)::date;
begin
  perform test_private.roll_daily();
  create temp table if not exists _lg (branch text, code text, count_date date, var_q numeric, var_rm numeric, flag text) on commit drop;
  delete from pg_temp._lg where true;  -- Supabase blocks DELETE without WHERE from the API
  insert into pg_temp._lg select branch, code, count_date, var_q, var_rm, flag from test.count_log where kind = 'daily' and count_date between p_from and p_to;
  -- today's open counts that are already submitted count too
  insert into pg_temp._lg
  select v.branch, v.code, t.count_date, v.var_q, v.var_rm, v.flag
  from test.stock_takes t cross join lateral test_private.sku_var(t.id) v
  where t.kind = 'daily' and t.status = 'open' and t.count_date between p_from and p_to
    and exists (select 1 from test.count_sessions s where s.take_id = t.id and s.status = 'submitted');

  with days as (select g::date as d from generate_series(p_from, p_to, interval '1 day') g),
  br as (select * from test.branches where active),
  cell as (
    select br.name as branch, days.d,
      case
        when t.id is not null and t.skip_reason is not null then 'skip'
        when t.id is not null and sub.s is not null then case when (sub.s at time zone 'Asia/Kuala_Lumpur')::date > days.d or (sub.s at time zone 'Asia/Kuala_Lumpur')::time > coalesce(t.due_to, br.count_to) then 'late' else 'ontime' end
        when t.id is not null and days.d < td then 'missed'
        when t.id is not null and days.d = td then case when sub.started then 'progress' else 'todo' end
        when days.d > td then 'future'
        when not (extract(isodow from days.d)::int = any (br.work_days)) then 'off'
        else 'none' end as st,
      t.skip_reason
    from br cross join days
    left join test.stock_takes t on t.kind = 'daily' and t.branch = br.name and t.count_date = days.d
    left join lateral (select min(s.submitted_at) filter (where s.status = 'submitted') as s, bool_or(test_private.has_qty(s.data)) as started
                       from test.count_sessions s where s.take_id = t.id) sub on true
  ),
  uni as (select branch, count(*) as n from test.sku_class where month = mon group by branch),
  cov as (select l.branch, count(distinct l.code) as n from test.count_log l join test.sku_class sc on sc.branch = l.branch and sc.month = mon and sc.code = l.code
          where l.count_date >= mon and l.count_date <= p_to group by l.branch),
  covt as (select branch, count(distinct code) as n from pg_temp._lg where count_date >= mon group by branch),
  acc as (select branch, count(*) filter (where flag in ('OK', 'WITHIN')) as ok, count(*) as n,
                 sum(var_rm) as net, sum(abs(var_rm)) as ab, sum(var_q) as netq from pg_temp._lg group by branch),
  pace as (select br.name as branch, test_private.workdays(br, mon, least(p_to, td)) as done, test_private.workdays(br, mon, (mon + interval '1 month - 1 day')::date) as tot from br)
  select jsonb_build_object(
    'from', p_from, 'to', p_to, 'today', td, 'withRm', with_rm,
    'branches', (select jsonb_agg(jsonb_build_object(
        'branch', br.name,
        'cells', (select jsonb_agg(jsonb_build_object('d', c.d, 'st', c.st, 'why', c.skip_reason) order by c.d) from cell c where c.branch = br.name),
        'universe', coalesce(uni.n, 0),
        'covered', greatest(coalesce(cov.n, 0), coalesce(covt.n, 0)),
        'pace', case when pace.tot > 0 then round(pace.done::numeric / pace.tot * 100, 1) end,
        'ok', coalesce(acc.ok, 0), 'counted', coalesce(acc.n, 0),
        'net', case when with_rm then round(acc.net, 2) end, 'abs', case when with_rm then round(acc.ab, 2) end, 'netQ', acc.netq
      ) order by br.sort, br.name)
      from br left join uni on uni.branch = br.name left join cov on cov.branch = br.name left join covt on covt.branch = br.name
      left join acc on acc.branch = br.name left join pace on pace.branch = br.name),
    'trend', (select jsonb_agg(jsonb_build_object('d', days.d,
        'ok', (select count(*) from pg_temp._lg where count_date = days.d and flag in ('OK', 'WITHIN')),
        'n', (select count(*) from pg_temp._lg where count_date = days.d),
        'covered', (select count(distinct (branch, code)) from pg_temp._lg where count_date >= greatest(mon, p_from) and count_date <= days.d)
                   + (select count(distinct (branch, code)) from test.count_log l where l.count_date >= mon and l.count_date < greatest(mon, p_from)),
        'net', case when with_rm then (select round(sum(var_rm), 2) from pg_temp._lg where count_date = days.d) end) order by days.d)
      from days where days.d <= td),
    'universe', (select coalesce(sum(n), 0) from uni),
    'top', case when with_rm then (select coalesce(jsonb_agg(jsonb_build_object('branch', y.branch, 'code', y.code, 'desc', (select descr from test.skus k where k.code = y.code),
          'varQ', y.vq, 'varRm', round(y.vr, 2), 'times', y.times) order by abs(coalesce(y.vr, 0)) desc, abs(y.vq) desc), '[]'::jsonb) from (
        select branch, code, sum(var_q) as vq, sum(var_rm) as vr, count(*) filter (where flag in ('OVER', 'NOT IN SYSTEM')) as times
        from pg_temp._lg group by branch, code having coalesce(sum(var_q), 0) <> 0
        order by abs(coalesce(sum(var_rm), 0)) desc, abs(coalesce(sum(var_q), 0)) desc limit 10) y) end
  ) into res;
  return res;
end $$;

create or replace function test.admin_dcc_report(p_token text, p_from date, p_to date, p_branch text default null)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare res jsonb;
begin
  perform test_private.need_admin(p_token);
  if p_from is null or p_to is null or p_to < p_from then raise exception 'Pick a valid period'; end if;
  if p_to - p_from > 62 then raise exception 'Pick a period of at most 2 months'; end if;
  perform test_private.roll_daily();
  select jsonb_build_object('from', p_from, 'to', p_to, 'tolerance', test_private.setting('tolerance'),
           'takes', coalesce(jsonb_agg(x.j order by x.d, x.sort, x.branch), '[]'::jsonb))
    into res
  from (
    select t.count_date as d, b.sort, b.name as branch, jsonb_build_object(
      'id', t.id, 'branch', b.name, 'region', b.region, 'nom', b.nom, 'date', t.count_date, 'takeStatus', t.status,
      'skipReason', t.skip_reason, 'from', to_char(b.count_from, 'HH24:MI'), 'to', to_char(coalesce(t.due_to, b.count_to), 'HH24:MI'),
      'plan', coalesce(t.plan, '{}'::jsonb), 'listed', coalesce(array_length(t.skus, 1), 0),
      'snapDate', (select snap_date from test.snapshots where id = t.snap_id),
      'startedAt', ss.st0, 'submittedAt', ss.sub,
      'late', case when ss.sub is not null then (ss.sub at time zone 'Asia/Kuala_Lumpur')::date > t.count_date
                                               or (ss.sub at time zone 'Asia/Kuala_Lumpur')::time > coalesce(t.due_to, b.count_to) end,
      'who', (select string_agg(distinct n, ', ') from test.count_sessions s2 cross join lateral test_private.sess_names(s2.data) n
              where s2.take_id = t.id and test_private.has_qty(s2.data)),
      'photos', (select count(*) from test.session_photos p join test.count_sessions s3 on s3.id = p.session_id where s3.take_id = t.id),
      'lines', (select coalesce(jsonb_agg(jsonb_build_object('code', v.code, 'desc', (select k.descr from test.skus k where k.code = v.code),
                  'batch', v.batch, 'sys', v.sys, 'cost', v.cost, 'phys', v.phys, 'status', v.status, 'v', v.v, 'vv', v.vv,
                  'flag', v.sku_flag, 'pct', v.sku_pct) order by v.code, v.batch), '[]'::jsonb)
                from test_private.variance(t.id) v where v.branch = b.name)
    ) as j
    from test.stock_takes t join test.branches b on b.name = t.branch
    cross join lateral (select min(s.started_at) filter (where test_private.has_qty(s.data)) as st0,
                               min(s.submitted_at) filter (where s.status = 'submitted') as sub
                        from test.count_sessions s where s.take_id = t.id) ss
    where t.kind = 'daily' and t.count_date between p_from and p_to and (p_branch is null or t.branch = p_branch)
  ) x;
  return res;
end $$;

create or replace function test.admin_dcc_day(p_token text, p_date date default null)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare d date := coalesce(p_date, test_private.today()); b test.branches; t test.stock_takes; out jsonb := '[]'::jsonb; m test.stock_takes := test_private.cur();
        why text; sub timestamptz; started boolean; cnt int;
begin
  perform test_private.need_admin(p_token);
  perform test_private.roll_daily();
  for b in select * from test.branches where active order by sort, name loop
    t := null; why := null;
    if d = test_private.today() then t := test_private.plan_daily(b.name, d);
    else select * into t from test.stock_takes where kind = 'daily' and branch = b.name and count_date = d; end if;
    if t.id is null then
      why := case when not (extract(isodow from d)::int = any (b.work_days)) then 'off'
                  when m.status = 'open' and exists (select 1 from test_private.scoped_sys(m.id) s where s.branch = b.name) then 'monthly'
                  when exists (select 1 from test.daily_stop x where x.branch = b.name and x.day = d) then 'stopped'
                  when not exists (select 1 from test.snapshots x where x.snap_date = d) then case when d = test_private.today() then 'waiting' else 'norelease' end
                  when not exists (select 1 from test.snapshots x join test.snap_stock k on k.snap_id = x.id where x.snap_date = d and k.branch = b.name) then 'nostock'
                  else 'nothing' end;
    end if;
    select min(s.submitted_at) filter (where s.status = 'submitted'), bool_or(test_private.has_qty(s.data))
      into sub, started from test.count_sessions s where s.take_id = t.id;
    select count(distinct e.value ->> 'code') into cnt from test.count_sessions s cross join lateral jsonb_each(coalesce(s.data -> 'lines', '{}'::jsonb)) e
      where s.take_id = t.id and test_private.line_has_qty(e.value);
    out := out || jsonb_build_object('branch', b.name, 'workDays', to_jsonb(b.work_days), 'from', to_char(b.count_from, 'HH24:MI'), 'to', to_char(coalesce(t.due_to, b.count_to), 'HH24:MI'),
      'take', case when t.id is null then null else test_private.take_json(t) || jsonb_build_object('plan', t.plan) end,
      'why', why, 'submittedAt', sub, 'started', coalesce(started, false), 'counted', coalesce(cnt, 0),
      'late', sub is not null and ((sub at time zone 'Asia/Kuala_Lumpur')::date > d or (sub at time zone 'Asia/Kuala_Lumpur')::time > coalesce(t.due_to, b.count_to)));
  end loop;
  return jsonb_build_object('date', d, 'today', test_private.today(), 'rows', out,
    'snapshot', (select jsonb_build_object('date', snap_date, 'loadedAt', loaded_at) from test.snapshots order by snap_date desc limit 1));
end $$;

create or replace function test.admin_dcc_today(p_token text, p_date date default null)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare d date := coalesce(p_date, test_private.today()); td date := test_private.today(); b test.branches; t test.stock_takes;
        m test.stock_takes := test_private.cur(); out jsonb := '[]'::jsonb; why text; sub timestamptz; st0 timestamptz;
        started boolean; cnt int; who text; res jsonb; sd date; stt text;
begin
  perform test_private.need_admin(p_token);
  perform test_private.roll_daily();
  for b in select * from test.branches where active order by sort, name loop
    t := null; why := null; res := null; sd := null;
    if d = td then t := test_private.plan_daily(b.name, d);
    else select * into t from test.stock_takes where kind = 'daily' and branch = b.name and count_date = d; end if;
    if t.id is null then
      why := case when not (extract(isodow from d)::int = any (b.work_days)) then 'off'
                  when m.status = 'open' and exists (select 1 from test_private.scoped_sys(m.id) s where s.branch = b.name) then 'monthly'
                  when exists (select 1 from test.daily_stop x where x.branch = b.name and x.day = d) then 'stopped'
                  when not exists (select 1 from test.snapshots x where x.snap_date = d) then case when d = test_private.today() then 'waiting' else 'norelease' end
                  when not exists (select 1 from test.snapshots x join test.snap_stock k on k.snap_id = x.id
                                   where x.snap_date = d and k.branch = b.name) then 'nostock'
                  else 'nothing' end;
    end if;
    select min(s.submitted_at) filter (where s.status = 'submitted'), bool_or(test_private.has_qty(s.data)),
           min(s.started_at) filter (where test_private.has_qty(s.data))
      into sub, started, st0 from test.count_sessions s where s.take_id = t.id;
    select count(distinct e.value ->> 'code') into cnt from test.count_sessions s
      cross join lateral jsonb_each(coalesce(s.data -> 'lines', '{}'::jsonb)) e
      where s.take_id = t.id and test_private.line_has_qty(e.value);
    select string_agg(distinct n, ', ') into who from test.count_sessions s cross join lateral test_private.sess_names(s.data) n
      where s.take_id = t.id and test_private.has_qty(s.data);
    if sub is not null then
      select jsonb_build_object('ok', count(*) filter (where f = 'OK'), 'within', count(*) filter (where f = 'WITHIN'),
                                'over', count(*) filter (where f = 'OVER'), 'nis', count(*) filter (where f = 'NOT IN SYSTEM'),
                                'notCounted', count(*) filter (where f in ('NOT COUNTED', 'PENDING')))
        into res from (select v.code, max(v.sku_flag) as f from test_private.variance(t.id) v where v.branch = b.name group by v.code) x;
    end if;
    if t.snap_id is not null then select snap_date into sd from test.snapshots where id = t.snap_id; end if;
    stt := case when t.id is null then coalesce(why, 'nothing')
                when t.skip_reason is not null then 'skip'
                when sub is not null then case when (sub at time zone 'Asia/Kuala_Lumpur')::date > d
                                                 or (sub at time zone 'Asia/Kuala_Lumpur')::time > coalesce(t.due_to, b.count_to) then 'late' else 'ontime' end
                when d < td then 'missed'
                when coalesce(started, false) then 'progress' else 'todo' end;
    out := out || jsonb_build_object('branch', b.name, 'region', b.region, 'nom', b.nom,
      'from', to_char(b.count_from, 'HH24:MI'), 'to', to_char(coalesce(t.due_to, b.count_to), 'HH24:MI'), 'status', stt, 'skipReason', t.skip_reason,
      'listed', coalesce(array_length(t.skus, 1), 0), 'counted', coalesce(cnt, 0), 'startedAt', st0, 'submittedAt', sub,
      'minutes', case when sub is not null and st0 is not null then round(extract(epoch from sub - st0) / 60) end,
      'who', who, 'result', res, 'snapDate', sd);
  end loop;
  return jsonb_build_object('date', d, 'today', td, 'now', now(), 'rows', out,
    'snapshot', (select jsonb_build_object('date', snap_date, 'loadedAt', loaded_at) from test.snapshots where snap_date <= d order by snap_date desc limit 1));
end $$;

create or replace function test.admin_load_daily(p_token text, p_date date, p_payload jsonb)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare sid uuid; b text; pl jsonb; n int := 0; t test.stock_takes;
begin
  perform test_private.need_admin(p_token);
  if p_date is null or p_date <> test_private.today() then raise exception 'Daily stock must be today''s MB52 (stock date %). It releases today''s daily counts.', to_char(test_private.today(), 'DD Mon YYYY'); end if;
  insert into test.snapshots (snap_date, meta) values (p_date, coalesce(p_payload -> 'meta', '{}'::jsonb))
    on conflict (snap_date) do update set meta = excluded.meta, loaded_at = now()
    returning id into sid;
  delete from test.snap_stock where snap_id = sid;
  for b in select jsonb_object_keys(p_payload -> 'byBr') loop
    insert into test.snap_stock (snap_id, branch, code, batch, qty, unit_cost, sloc)
    select sid, b, r ->> 0, coalesce(r ->> 1, ''), (r ->> 2)::numeric, nullif(r ->> 3, '')::numeric, r ->> 4
    from jsonb_array_elements(p_payload -> 'byBr' -> b) r;
    n := n + 1;
  end loop;
  -- bad stock (BS00, BS01, SH00) is kept apart: daily lists, ABC and good-stock counts never use it
  for b in select jsonb_object_keys(coalesce(p_payload -> 'byBrBad', '{}'::jsonb)) loop
    insert into test.snap_stock (snap_id, branch, code, batch, qty, unit_cost, sloc, stype)
    select sid, b, r ->> 0, coalesce(r ->> 1, ''), (r ->> 2)::numeric, nullif(r ->> 3, '')::numeric, r ->> 4, 'bad'
    from jsonb_array_elements(p_payload -> 'byBrBad' -> b) r;
  end loop;
  for b, pl in select key, value from jsonb_each(coalesce(p_payload -> 'plants', '{}'::jsonb)) loop
    update test.branches set plants = array(select distinct x from unnest(plants || array(select jsonb_array_elements_text(pl))) x where x <> '')
      where name = b;
  end loop;
  insert into test.skus (code, descr)
  select d.key, d.value #>> '{}' from jsonb_each(coalesce(p_payload -> 'descs', '{}'::jsonb)) d
  on conflict (code) do update set descr = case when test.skus.descr = '' then excluded.descr else test.skus.descr end;
  insert into test.skus (code, descr) select distinct code, '' from test.snap_stock where snap_id = sid on conflict (code) do nothing;
  -- ABC of this month is redone from the newest upload until the warehouse's first count of the month is logged
  -- (so a wrong first file doesn't fix the classes for the whole month)
  delete from test.sku_class sc where sc.month = date_trunc('month', p_date)::date and not sc.override
    and sc.branch in (select jsonb_object_keys(p_payload -> 'byBr'))
    and not exists (select 1 from test.count_log l where l.branch = sc.branch and l.count_date >= date_trunc('month', p_date)::date);
  -- ...and rebuilt right away from this upload. Before 012 it was only rebuilt when the next daily list was planned,
  -- so a second upload on the same day left the ABC, the supervisor's plan and the dashboard empty until tomorrow.
  perform test_private.ensure_abc(x, date_trunc('month', p_date)::date, sid) from jsonb_object_keys(p_payload -> 'byBr') x;
  -- refresh open daily counts that use an older or the same upload
  for t in select x.* from test.stock_takes x join test.snapshots s on s.id = x.snap_id
           where x.kind = 'daily' and x.status = 'open' and x.count_date >= p_date and s.snap_date <= p_date loop
    delete from test.sys_stock where take_id = t.id;
    insert into test.sys_stock (take_id, branch, code, batch, qty, unit_cost, sloc)
    select t.id, s.branch, s.code, s.batch, s.qty, s.unit_cost, s.sloc
    from test.snap_stock s where s.snap_id = sid and s.branch = t.branch and s.stype = 'good' and s.code = any (t.skus);
    update test.stock_takes set snap_id = sid where id = t.id;
  end loop;
  delete from test.snapshots where id in (select id from test.snapshots order by snap_date desc offset 14)
    and id not in (select snap_id from test.stock_takes where snap_id is not null and status = 'open');
  return jsonb_build_object('branches', n, 'date', p_date);
end $$;

create or replace function test.plant_login(p_code text)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare b test.branches; c text := trim(coalesce(p_code, ''));
begin
  perform test_private.too_many('plant');
  select * into b from test.branches where active and c = any (plants) limit 1;
  if not found then
    insert into test.login_attempts (key, ok) values ('plant', false);
    return jsonb_build_object('ok', false);
  end if;
  return jsonb_build_object('ok', true, 'token', test_private.new_token('branch', b.name, 30), 'branch', b.name, 'plant', c,
    'take', test_private.take_json(test_private.take_for(b.name)), 'wait', test_private.daily_wait(b.name, test_private.today()));
end $$;

create or replace function test.counter_branch(p_token text, p_branch text)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare t test.stock_takes;
begin
  perform test_private.need_branch(p_token, p_branch);
  t := test_private.take_for(p_branch);
  return jsonb_build_object(
    'branch', p_branch, 'take', test_private.take_json(t), 'wait', test_private.daily_wait(p_branch, test_private.today()),
    'codes', case when t.kind = 'daily' then to_jsonb(t.skus)
             else coalesce((select jsonb_agg(distinct code) from test_private.scoped_sys(t.id) where branch = p_branch), '[]'::jsonb) end,
    'batches', coalesce((select jsonb_object_agg(code, bs) from (
        select code, jsonb_agg(distinct test_private.month_of(batch)) as bs
        from test_private.scoped_sys(t.id) where branch = p_branch group by code) x), '{}'::jsonb),
    'recount', coalesce((select to_jsonb(items) from test.recount where take_id = t.id and branch = p_branch), '[]'::jsonb));
end $$;

create or replace function test.sup_day(p_token text, p_branch text, p_date date default null)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare d date := coalesce(p_date, test_private.today()); t test.stock_takes;
begin
  perform test_private.need_sup(p_token, p_branch);
  perform test_private.roll_daily();
  if d = test_private.today() then t := test_private.plan_daily(p_branch, d);
  else select * into t from test.stock_takes where kind = 'daily' and branch = p_branch and count_date = d; end if;
  return jsonb_build_object(
    'date', d, 'today', test_private.today(), 'branch', p_branch, 'wait', case when d = test_private.today() then test_private.daily_wait(p_branch, d) end,
    'takeInfo', case when t.id is null then null else test_private.take_json(t) || jsonb_build_object('skus', to_jsonb(t.skus), 'plan', t.plan, 'added', to_jsonb(t.added_skus)) end,
    'settings', (select jsonb_object_agg(key, value) from test.settings where key in ('tolerance', 'photo_min', 'photo_max', 'title')),
    'skus', coalesce((select jsonb_agg(jsonb_build_object('code', code, 'desc', descr, 'per', per, 'perBox', per_box) order by code) from test.skus), '[]'::jsonb),
    'branches', jsonb_build_array(jsonb_build_object('name', p_branch, 'active', true)),
    'sessions', coalesce((select jsonb_agg(test_private.session_json(s) order by s.started_at) from test.count_sessions s where s.take_id = t.id), '[]'::jsonb),
    'sys', coalesce((select jsonb_object_agg(branch, rows) from (
        select branch, jsonb_agg(jsonb_build_array(code, batch, qty, coalesce(unit_cost, 0), coalesce(sloc, '')) order by code, batch) as rows
        from test_private.scoped_sys(t.id) group by branch) x), '{}'::jsonb),
    'recount', coalesce((select jsonb_object_agg(branch, to_jsonb(items)) from test.recount where take_id = t.id), '{}'::jsonb),
    'history', coalesce((select jsonb_agg(h order by h ->> 'date' desc) from (
        select jsonb_build_object('date', x.count_date, 'id', x.id, 'status', x.status, 'skip', x.skip_reason, 'skus', coalesce(array_length(x.skus, 1), 0),
          'counted', case when x.status = 'open' then (select count(distinct e.value ->> 'code') from test.count_sessions s
                       cross join lateral jsonb_each(coalesce(s.data -> 'lines', '{}'::jsonb)) e where s.take_id = x.id and test_private.line_has_qty(e.value))
                     else (select count(*) from test.count_log l where l.take_id = x.id) end,
          'ok', (select count(*) from test.count_log l where l.take_id = x.id and l.flag in ('OK', 'WITHIN')),
          'submittedAt', (select min(s.submitted_at) from test.count_sessions s where s.take_id = x.id and s.status = 'submitted')) as h
        from test.stock_takes x where x.kind = 'daily' and x.branch = p_branch and x.count_date > d - 31 and x.count_date <= test_private.today()) y), '[]'::jsonb),
    'monthlyOpen', (test_private.cur()).status = 'open',
    'window', (select jsonb_build_object('from', to_char(count_from, 'HH24:MI'), 'to', to_char(count_to, 'HH24:MI'), 'workDays', to_jsonb(work_days), 'plant', plants[1])
               from test.branches where name = p_branch));
end $$;

create or replace function test.admin_set_status(p_token text, p_status text)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare t test.stock_takes := test_private.cur(); bad text;
begin
  perform test_private.need_admin(p_token);
  if p_status = 'open' then
    if not exists (select 1 from test_private.scoped_sys(t.id)) then
      raise exception 'Upload the MB52 first%', case when t.scope = 'partial' then ' (and check the picked SKUs are in it)' else '' end;
    end if;
    if t.scope = 'partial' and coalesce(array_length(t.skus, 1), 0) = 0 then raise exception 'Pick at least one SKU'; end if;
    -- one count per warehouse per day: a warehouse that is counting today's daily list must be stopped first
    select string_agg(distinct d.branch, ', ') into bad from test.stock_takes d
      where d.kind = 'daily' and d.count_date = test_private.today()
        and d.branch in (select distinct s.branch from test_private.scoped_sys(t.id) s)
        and exists (select 1 from test.count_sessions s where s.take_id = d.id);
    if bad is not null then raise exception '% started today''s daily count. Stop it first (Daily → the warehouse → Stop count), then open the stock take.', bad; end if;
    delete from test.sys_stock where take_id in (select d.id from test.stock_takes d where d.kind = 'daily' and d.count_date = test_private.today()
      and d.branch in (select distinct s.branch from test_private.scoped_sys(t.id) s));
    delete from test.stock_takes d where d.kind = 'daily' and d.count_date = test_private.today()
      and d.branch in (select distinct s.branch from test_private.scoped_sys(t.id) s);
    update test.stock_takes set status = 'open', closed = false, opened_at = coalesce(opened_at, now()), closed_at = null where id = t.id returning * into t;
    delete from test.count_log where take_id = t.id;
  elsif p_status = 'closed' then
    if t.status <> 'open' then raise exception 'Only an open stock take can be closed'; end if;
    update test.stock_takes set status = 'closed', closed = true, closed_at = now() where id = t.id returning * into t;
    perform test_private.log_take(t.id);
  else
    raise exception 'Bad status';
  end if;
  return test_private.take_json(t);
end $$;

-- HQ: delete one count (in progress or submitted) so the team can start again. Returns photo paths to remove.
create or replace function test.admin_delete_session(p_token text, p_session uuid)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare s test.count_sessions; t test.stock_takes; paths jsonb;
begin
  perform test_private.need_admin(p_token);
  select * into s from test.count_sessions where id = p_session;
  if not found then raise exception 'This count is already gone'; end if;
  select * into t from test.stock_takes where id = s.take_id;
  if t.kind = 'daily' and t.count_date <> test_private.today() then raise exception 'Only today''s daily counts can be deleted'; end if;
  if t.kind = 'monthly' and t.status = 'closed' then raise exception 'Reopen counting first - a closed stock take is kept as it is'; end if;
  select coalesce(jsonb_agg(p.path), '[]'::jsonb) into paths from test.session_photos p where p.session_id = s.id;
  delete from test.session_photos where session_id = s.id;
  delete from test.count_sessions where id = s.id;
  if t.kind = 'daily' then delete from test.count_log where take_id = t.id; end if;
  return jsonb_build_object('ok', true, 'paths', paths, 'branch', s.branch);
end $$;

-- HQ: stop (p_stop true) or resume today's daily count of one warehouse. Stopping removes the list and every count on it;
-- the day then doesn't count in KPI001. Resume makes a fresh list.
create or replace function test.admin_stop_daily(p_token text, p_branch text, p_stop boolean)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare d date := test_private.today(); paths jsonb := '[]'::jsonb; tid uuid;
begin
  perform test_private.need_admin(p_token);
  if not exists (select 1 from test.branches where name = p_branch) then raise exception 'Unknown warehouse'; end if;
  if p_stop then
    select id into tid from test.stock_takes where kind = 'daily' and branch = p_branch and count_date = d;
    if tid is not null then
      select coalesce(jsonb_agg(p.path), '[]'::jsonb) into paths from test.session_photos p join test.count_sessions s on s.id = p.session_id where s.take_id = tid;
      delete from test.session_photos where session_id in (select id from test.count_sessions where take_id = tid);
      delete from test.count_sessions where take_id = tid;
      delete from test.count_log where take_id = tid;
      delete from test.recount where take_id = tid;
      delete from test.sys_stock where take_id = tid;
      delete from test.stock_takes where id = tid;
    end if;
    insert into test.daily_stop (branch, day) values (p_branch, d) on conflict (branch, day) do update set at = now();
  else
    delete from test.daily_stop where branch = p_branch and day = d;
  end if;
  return jsonb_build_object('ok', true, 'paths', paths);
end $$;

-- HQ: stop the open monthly stock take and delete every count in it; it goes back to Draft (MB52 and SKUs stay).
-- p_confirm must be the stock take's name.
create or replace function test.admin_reset_take(p_token text, p_confirm text)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare t test.stock_takes := test_private.cur(); paths jsonb; n int;
begin
  perform test_private.need_admin(p_token);
  if t.id is null or t.kind <> 'monthly' then raise exception 'No stock take to reset'; end if;
  if t.status = 'closed' then raise exception 'This stock take is closed and kept as history'; end if;
  if btrim(coalesce(p_confirm, '')) <> btrim(t.name) then raise exception 'Type the stock take name exactly to confirm'; end if;
  select coalesce(jsonb_agg(p.path), '[]'::jsonb) into paths from test.session_photos p join test.count_sessions s on s.id = p.session_id where s.take_id = t.id;
  delete from test.session_photos where session_id in (select id from test.count_sessions where take_id = t.id);
  delete from test.count_sessions where take_id = t.id;
  get diagnostics n = row_count;
  delete from test.recount where take_id = t.id;
  delete from test.count_log where take_id = t.id;
  update test.stock_takes set status = 'draft', closed = false, opened_at = null, closed_at = null,
    reset_id = encode(extensions.gen_random_bytes(6), 'hex') where id = t.id returning * into t;
  return jsonb_build_object('ok', true, 'sessions', n, 'paths', paths, 'take', test_private.take_json(t));
end $$;

revoke all on function test.admin_delete_session(text, uuid), test.admin_stop_daily(text, text, boolean), test.admin_reset_take(text, text), test_private.daily_wait(text, date) from public;
grant execute on function test.admin_delete_session(text, uuid), test.admin_stop_daily(text, text, boolean), test.admin_reset_take(text, text) to anon, authenticated;


-- ===== 018_late_saves_barcodes.sql
-- 018: QA fixes before the month-end stock take.
-- 1. Counts that reach the server after counting closed (phone was offline) are no longer thrown away:
--    they are parked in late_saves for HQ to take in or ignore.
-- 2. A barcode printed on several SKUs keeps the whole list (alts), so the phone asks which SKU instead of guessing.

------------------------------------------------------------------ late saves
create table if not exists test.late_saves (
  session_id uuid primary key references test.count_sessions (id) on delete cascade,
  data jsonb not null,
  device_id text,
  at timestamptz not null default now()
);
alter table test.late_saves enable row level security;

create or replace function test.counter_save(p_token text, p_device text, p_id uuid, p_data jsonb)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare s test.count_sessions; k text; st text; late boolean := false;
begin
  select * into s from test.count_sessions where id = p_id;
  if not found then raise exception 'GONE: this count was cleared by the owner.'; end if;
  k := test_private.need_branch(p_token, s.branch);
  if s.device_id <> p_device and k = 'branch' then raise exception 'Not your count'; end if;
  perform test_private.roll_daily();
  select t.status into st from test.stock_takes t where t.id = s.take_id;
  if s.status = 'submitted' or (st <> 'open' and k = 'branch') or s.take_id <> (test_private.take_for(s.branch)).id then
    -- counting closed while this phone still had changes: keep them for HQ instead of dropping them
    if s.status = 'counting' and k = 'branch' and (s.data -> 'lines') is distinct from (p_data -> 'lines') then
      insert into test.late_saves (session_id, data, device_id, at) values (s.id, p_data, p_device, now())
        on conflict (session_id) do update set data = excluded.data, device_id = excluded.device_id, at = now();
      late := true;
    end if;
    return jsonb_build_object('ok', false, 'session', test_private.session_json(s), 'closed', st <> 'open', 'late', late);
  end if;
  update test.count_sessions set data = p_data, updated_at = now() where id = p_id returning * into s;
  delete from test.late_saves where session_id = p_id;
  return jsonb_build_object('ok', true, 'session', test_private.session_json(s));
end $$;

-- Late counts for the stock take HQ is looking at: which phone, how many lines differ from what is in the result.
create or replace function test.admin_late(p_token text, p_take uuid default null)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare tk uuid;
begin
  perform test_private.need_admin(p_token);
  tk := coalesce(p_take, test_private.cur_take());
  return coalesce((
    select jsonb_agg(jsonb_build_object('session', s.id, 'branch', s.branch, 'role', s.role, 'member', coalesce(s.data ->> 'member', ''),
      'at', l.at,
      'lines', (select count(*) from jsonb_each(coalesce(l.data -> 'lines', '{}'::jsonb)) e
                where (s.data -> 'lines' -> e.key) is distinct from e.value),
      'removed', (select count(*) from jsonb_each(coalesce(s.data -> 'lines', '{}'::jsonb)) e
                where not (coalesce(l.data -> 'lines', '{}'::jsonb) ? e.key)))
      order by s.branch, s.role)
    from test.late_saves l join test.count_sessions s on s.id = l.session_id
    where s.take_id = tk), '[]'::jsonb);
end $$;

-- HQ decides: take the late counts into the result (p_take = true) or drop them.
create or replace function test.admin_late_resolve(p_token text, p_session uuid, p_take boolean)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare l test.late_saves;
begin
  perform test_private.need_admin(p_token);
  select * into l from test.late_saves where session_id = p_session;
  if not found then raise exception 'Nothing waiting for this count.'; end if;
  if p_take then
    update test.count_sessions set data = l.data, updated_at = now() where id = p_session;
  end if;
  delete from test.late_saves where session_id = p_session;
  return jsonb_build_object('ok', true);
end $$;

revoke all on function test.admin_late(text, uuid), test.admin_late_resolve(text, uuid, boolean) from public;
grant execute on function test.admin_late(text, uuid), test.admin_late_resolve(text, uuid, boolean) to anon, authenticated;

------------------------------------------------------------------ barcodes on several SKUs
alter table test.barcodes add column if not exists alts text[] not null default '{}';

create or replace function test.admin_save_barcodes(p_token text, p_rows jsonb, p_replace boolean default false)
returns int language plpgsql volatile security definer set search_path = '' as $$
declare n int;
begin
  perform test_private.need_admin(p_token);
  if p_replace then delete from test.barcodes where true; end if;
  with r as (
    select trim(x ->> 'barcode') bc, trim(x ->> 'code') code, upper(coalesce(nullif(trim(x ->> 'uom'), ''), 'PCS')) uom
    from jsonb_array_elements(p_rows) x
    where coalesce(trim(x ->> 'barcode'), '') <> '' and coalesce(trim(x ->> 'code'), '') <> ''
      and upper(coalesce(nullif(trim(x ->> 'uom'), ''), 'PCS')) in ('PCS', 'BOX', 'CTN')
  ), g as (
    select bc, min(code) code, mode() within group (order by uom) uom, array_agg(distinct code order by code) codes from r group by bc
  )
  insert into test.barcodes (barcode, code, uom, alts)
  select bc, code, uom, case when cardinality(codes) > 1 then codes else '{}'::text[] end from g
  on conflict (barcode) do update set code = excluded.code, uom = excluded.uom, alts = excluded.alts, updated_at = now();
  get diagnostics n = row_count;
  return n;
end $$;

create or replace function test.counter_master(p_token text)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
begin
  if test_private.tok_kind(p_token) is null then raise exception 'AUTH: enter the branch PIN again' using errcode = '28000'; end if;
  return jsonb_build_object(
    'skus', coalesce((select jsonb_agg(jsonb_build_object('code', code, 'desc', descr, 'per', per, 'perBox', per_box) order by code) from test.skus), '[]'::jsonb),
    'barcodes', coalesce((select jsonb_object_agg(barcode, jsonb_build_object('code', code, 'uom', uom)
        || case when cardinality(alts) > 1 then jsonb_build_object('alts', to_jsonb(alts)) else '{}'::jsonb end) from test.barcodes), '{}'::jsonb),
    'team', coalesce((select jsonb_agg(jsonb_build_object('name', name, 'branch', branch, 'role', role) order by name) from test.team), '[]'::jsonb));
end $$;

-- ===== 019_import_take.sql
-- 019: import a result Excel from the previous (artifact) app as a CLOSED monthly stock take.
-- The browser reads the Excel (sheets Counts, Variance, Summary) and sends p_payload:
--   {name, opened, closed, loaded, source, meta{goodV,blockedV,badLocV,transitV,skippedV,imported:true,source},
--    skus[{code,desc,per,box}], sys[{b,c,bt,q,u}], sessions[{branch,member,device,start,end,lines{key:{code,batch,ctn,box,pcs,per,perBox,total,remark,t}}}]}
-- Creates the stock take (closed, total, single count, good stock, no KPI month), its system stock, MB52 tie-out and one
-- submitted Ops count per warehouse + person. Warehouses not in the app are skipped. Only unknown SKUs are added.
-- Cartons/boxes are kept only when the app's pack size equals the file's; otherwise the line's total pieces are stored.
create or replace function test.admin_import_take(p_token text, p_payload jsonb)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare p jsonb := p_payload; tk uuid; s jsonb; skipped text[];
begin
  perform test_private.need_admin(p_token);
  if jsonb_array_length(coalesce(p -> 'sessions', '[]')) = 0 or jsonb_array_length(coalesce(p -> 'sys', '[]')) = 0 then raise exception 'Nothing to import: no counts or no system stock in the file.'; end if;
  if exists (select 1 from test.stock_takes where name = p ->> 'name') then raise exception 'Already imported: %', p ->> 'name'; end if;
  insert into test.skus (code, descr, per, per_box)
    select x ->> 'code', x ->> 'desc', (x ->> 'per')::numeric, (x ->> 'box')::numeric from jsonb_array_elements(p -> 'skus') x
    on conflict (code) do nothing;
  insert into test.stock_takes (name, started_at, closed, status, scope, mode, kind, stock_type, opened_at, closed_at)
    values (p ->> 'name', (p ->> 'opened')::timestamptz, true, 'closed', 'total', 'single', 'monthly', 'good', (p ->> 'opened')::timestamptz, (p ->> 'closed')::timestamptz)
    returning id into tk;
  insert into test.sys_stock (take_id, branch, code, batch, qty, unit_cost)
    select tk, x ->> 'b', x ->> 'c', x ->> 'bt', (x ->> 'q')::numeric, (x ->> 'u')::numeric
    from jsonb_array_elements(p -> 'sys') x where exists (select 1 from test.branches br where br.name = x ->> 'b');
  insert into test.mb52_meta (take_id, data, loaded_at) values (tk, p -> 'meta', (p ->> 'loaded')::timestamptz);
  for s in select * from jsonb_array_elements(p -> 'sessions') loop
    if not exists (select 1 from test.branches br where br.name = s ->> 'branch') then skipped := array_append(skipped, s ->> 'branch'); continue; end if;
    insert into test.count_sessions (take_id, device_id, branch, role, data, status, started_at, updated_at, submitted_at)
    values (tk, s ->> 'device', s ->> 'branch', 'ops',
      jsonb_build_object('member', s ->> 'member', 'names', jsonb_build_array(s ->> 'member'), 'imported', true, 'lines',
        (select coalesce(jsonb_object_agg(e.key,
           case when coalesce((e.value ->> 'ctn')::numeric, 0) = 0 and coalesce((e.value ->> 'box')::numeric, 0) = 0
                  or (((sk.per = (e.value ->> 'per')::numeric) or coalesce((e.value ->> 'ctn')::numeric, 0) = 0)
                      and ((sk.per_box = (e.value ->> 'perBox')::numeric) or coalesce((e.value ->> 'box')::numeric, 0) = 0))
                then jsonb_build_object('code', e.value ->> 'code', 'batch', e.value ->> 'batch', 'ctn', e.value -> 'ctn', 'box', e.value -> 'box', 'pcs', e.value -> 'pcs', 'remark', e.value ->> 'remark', 't', e.value ->> 't')
                else jsonb_build_object('code', e.value ->> 'code', 'batch', e.value ->> 'batch', 'ctn', null, 'box', null, 'pcs', e.value -> 'total',
                       'remark', trim(coalesce(e.value ->> 'remark', '') || ' [keyed ' || coalesce(e.value ->> 'ctn', '0') || ' ctn ' || coalesce(e.value ->> 'box', '0') || ' box ' || coalesce(e.value ->> 'pcs', '0') || ' pcs]'), 't', e.value ->> 't') end), '{}'::jsonb)
         from jsonb_each(s -> 'lines') e left join test.skus sk on sk.code = e.value ->> 'code')),
      'submitted', (s ->> 'start')::timestamptz, (s ->> 'end')::timestamptz, (s ->> 'end')::timestamptz);
  end loop;
  return jsonb_build_object('ok', true, 'take', tk, 'skipped', to_jsonb(coalesce(skipped, '{}'::text[])));
end $$;
revoke all on function test.admin_import_take(text, jsonb) from public;
grant execute on function test.admin_import_take(text, jsonb) to anon, authenticated;

-- ===== 020_signed_results.sql
-- 020: signed sign-off copies per warehouse, and saved final results for the public dashboard.

-- 1) Signed copies: the scanned, signed sign-off PDF of a warehouse for a stock take.
--    Files live in the private "signoffs" bucket; only the photos edge function (service role) writes them.
-- (bucket exists already)

create table if not exists test.signed_copies (
  take_id uuid not null references test.stock_takes(id) on delete cascade,
  branch text not null,
  path text not null,
  file_name text not null,
  size bigint not null default 0,
  uploaded_at timestamptz not null default now(),
  uploaded_by text,
  primary key (take_id, branch)
);
alter table test.signed_copies enable row level security;

create or replace function test.admin_signed_list(p_token text, p_take uuid)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
begin
  perform test_private.need_admin(p_token);
  return coalesce((select jsonb_agg(jsonb_build_object('branch', branch, 'name', file_name, 'size', size, 'at', uploaded_at, 'by', uploaded_by) order by branch)
    from test.signed_copies where take_id = p_take), '[]'::jsonb);
end $$;

-- 2) Final results, saved by the admin app when it shows a closed stock take (same numbers as its final view).
--    data = {v, take{...}, wh[{b, ira, final, res{...}, nSku, rm{sys,counted,net,abs}}], nat{ira, onTarget}, rm{sys,counted,net,abs,top[...]}}
--    Everything under "rm" is money and is only returned to someone with the admin password.
create table if not exists test.take_results (
  take_id uuid primary key references test.stock_takes(id) on delete cascade,
  data jsonb not null,
  saved_at timestamptz not null default now()
);
alter table test.take_results enable row level security;

create or replace function test.admin_save_results(p_token text, p_take uuid, p_data jsonb)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare st text;
begin
  perform test_private.need_admin(p_token);
  select status into st from test.stock_takes where id = p_take and kind = 'monthly';
  if st is null then raise exception 'Stock take not found'; end if;
  if st <> 'closed' then
    delete from test.take_results where take_id = p_take;   -- reopened: no final results any more
    return jsonb_build_object('ok', false, 'reason', 'not closed');
  end if;
  if jsonb_typeof(p_data -> 'wh') is distinct from 'array' then raise exception 'Bad results'; end if;
  insert into test.take_results (take_id, data, saved_at) values (p_take, p_data, now())
  on conflict (take_id) do update set data = excluded.data, saved_at = now();
  return jsonb_build_object('ok', true);
end $$;

-- closed monthly stock takes that have results, newest first (no money)
create or replace function test.public_results_list()
returns jsonb language sql stable security definer set search_path = '' as $$
  select coalesce(jsonb_agg(jsonb_build_object('id', t.id, 'name', t.name, 'closedAt', t.closed_at, 'openedAt', t.opened_at,
      'kpiMonth', t.kpi_month, 'imported', coalesce((r.data -> 'take' ->> 'imported')::boolean, false))
    order by coalesce(t.closed_at, t.started_at) desc), '[]'::jsonb)
  from test.take_results r join test.stock_takes t on t.id = r.take_id
  where t.status = 'closed' and t.kind = 'monthly';
$$;

-- one stock take's results. RM only with the owner/Finance password (or an admin token from the app on this device).
create or replace function test.public_results(p_take uuid, p_password text default null, p_token text default null)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare d jsonb; ok boolean := false; oh text; fh text;
begin
  select r.data into d from test.take_results r join test.stock_takes t on t.id = r.take_id
   where r.take_id = p_take and t.status = 'closed';
  if d is null then raise exception 'These results are not available.'; end if;
  if p_token is not null and test_private.tok_kind(p_token) in ('owner', 'finance') then ok := true;
  elsif coalesce(p_password, '') <> '' then
    perform test_private.too_many('admin');
    select value into oh from test_private.secrets where key = 'owner_hash';
    select value into fh from test_private.secrets where key = 'finance_hash';
    ok := (oh is not null and extensions.crypt(p_password, oh) = oh) or (fh is not null and extensions.crypt(p_password, fh) = fh);
    if not ok then
      insert into test.login_attempts (key, ok) values ('admin', false);   -- kept (no exception), so too_many() counts it
      return jsonb_build_object('wrongPassword', true);
    end if;
  end if;
  if not ok then
    d := d - 'rm';
    d := jsonb_set(d, '{wh}', coalesce((select jsonb_agg(e - 'rm' order by o) from jsonb_array_elements(d -> 'wh') with ordinality x(e, o)), '[]'::jsonb));
  end if;
  return d || jsonb_build_object('withRM', ok, 'savedAt', (select saved_at from test.take_results where take_id = p_take));
end $$;

revoke all on function test.admin_signed_list(text, uuid) from public;
revoke all on function test.admin_save_results(text, uuid, jsonb) from public;
revoke all on function test.public_results_list() from public;
revoke all on function test.public_results(uuid, text, text) from public;
grant execute on function test.admin_signed_list(text, uuid) to anon, authenticated;
grant execute on function test.admin_save_results(text, uuid, jsonb) to anon, authenticated;
grant execute on function test.public_results_list() to anon, authenticated;
grant execute on function test.public_results(uuid, text, text) to anon, authenticated;

-- ===== 021_public_results_level.sql
-- 021: public results show RM when Finance publishes values (Setup → Public dashboard = value), no password.
--      An admin login on the same device (p_token) also sees RM. p_password is kept in the signature but no longer used.
create or replace function test.public_results(p_take uuid, p_password text default null, p_token text default null)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare d jsonb; ok boolean; lvl text := coalesce(test_private.setting('dash_level') #>> '{}', 'progress');
begin
  select r.data into d from test.take_results r join test.stock_takes t on t.id = r.take_id
   where r.take_id = p_take and t.status = 'closed';
  if d is null then raise exception 'These results are not available.'; end if;
  ok := lvl = 'value' or (p_token is not null and test_private.tok_kind(p_token) in ('owner', 'finance'));
  if not ok then
    d := d - 'rm';
    d := jsonb_set(d, '{wh}', coalesce((select jsonb_agg(e - 'rm' order by o) from jsonb_array_elements(d -> 'wh') with ordinality x(e, o)), '[]'::jsonb));
  end if;
  return d || jsonb_build_object('withRM', ok, 'level', lvl, 'savedAt', (select saved_at from test.take_results where take_id = p_take));
end $$;
revoke all on function test.public_results(uuid, text, text) from public;
grant execute on function test.public_results(uuid, text, text) to anon, authenticated;

-- ===== 022_people_devices.sql
-- 022: My Warehouse login. A warehouse device is set up once for one NDD; each person signs in on it with their
-- own name and PIN (roles: lo = Logistic Officer, admin = Warehouse Admin, sup = Supervisor, om = Ops Manager).
-- HQ signs in with named accounts (superadmin, admin, finance) instead of the shared passwords.
-- NDDs keep the plant-code login until HQ switches them to login_mode 'people'.

------------------------------------------------------------------ schema
create table if not exists test.people (
  id uuid primary key default gen_random_uuid(),
  branch text not null references test.branches(name) on update cascade on delete cascade,
  name text not null,
  roles text[] not null default '{}',
  pin_hash text,
  must_change boolean not null default true,
  fails int not null default 0,
  locked_until timestamptz,
  acting_om_until date,                 -- HQ can make someone acting Ops Manager until this date
  lang text not null default 'en' check (lang in ('en', 'ms')),
  active boolean not null default true,
  created_at timestamptz not null default now()
);
create index if not exists people_branch on test.people (branch);

create table if not exists test.devices (
  id uuid primary key default gen_random_uuid(),
  branch text not null references test.branches(name) on update cascade on delete cascade,
  label text not null default '',
  key_hash text not null unique,
  set_up_by uuid references test.people(id) on delete set null,
  created_at timestamptz not null default now(),
  last_seen timestamptz,
  revoked_at timestamptz
);

create table if not exists test.hq_users (
  id uuid primary key default gen_random_uuid(),
  email text not null unique,
  name text not null,
  role text not null check (role in ('superadmin', 'admin', 'finance')),
  pw_hash text not null,
  must_change boolean not null default true,
  active boolean not null default true,
  created_at timestamptz not null default now(),
  last_login timestamptz
);

alter table test.tokens add column if not exists person_id uuid;
alter table test.tokens add column if not exists device_id uuid;
alter table test.tokens add column if not exists hq_user uuid;
alter table test.branches add column if not exists login_mode text not null default 'plant';
do $$ begin
  if not exists (select 1 from pg_constraint where conname = 'branches_login_mode_chk') then
    alter table test.branches add constraint branches_login_mode_chk check (login_mode in ('plant', 'people'));
  end if;
end $$;

do $$ declare t text; begin
  foreach t in array array['people', 'devices', 'hq_users'] loop
    execute format('alter table test.%I enable row level security', t);
    execute format('revoke all on test.%I from anon, authenticated', t);
  end loop;
end $$;

------------------------------------------------------------------ helpers
-- clock that tests can set (settings.test_now); everything time-of-day uses it
create or replace function test_private.mw_now()
returns timestamptz language sql stable set search_path = '' as $$
  select coalesce((select (value #>> '{}')::timestamptz from test.settings where key = 'test_now'), now())
$$;

create or replace function test_private.new_tok(p_kind text, p_branch text, p_life interval, p_person uuid, p_device uuid, p_hq uuid)
returns text language plpgsql set search_path = '' as $$
declare t text := encode(extensions.gen_random_bytes(24), 'hex');
begin
  delete from test.tokens where expires_at < now();
  insert into test.tokens (token, kind, branch, expires_at, person_id, device_id, hq_user)
  values (t, p_kind, p_branch, now() + p_life, p_person, p_device, p_hq);
  return t;
end $$;

create or replace function test_private.key_hash(p_key text)
returns text language sql immutable set search_path = '' as $$
  select encode(extensions.digest(coalesce(p_key, ''), 'sha256'), 'hex')
$$;

create or replace function test_private.eff_roles(p test.people)
returns text[] language sql stable set search_path = '' as $$
  select case when p.acting_om_until is not null and p.acting_om_until >= test_private.today() and not ('om' = any (p.roles))
              then p.roles || array['om'] else p.roles end
$$;

create or replace function test_private.person_json(p test.people)
returns jsonb language sql stable set search_path = '' as $$
  select jsonb_build_object('id', p.id, 'name', p.name, 'roles', to_jsonb(test_private.eff_roles(p)), 'lang', p.lang,
    'locked', p.locked_until is not null and p.locked_until > now(), 'lockedUntil', p.locked_until,
    'actingOmUntil', p.acting_om_until, 'active', p.active, 'pinSet', p.pin_hash is not null and not p.must_change)
$$;

-- the person behind a token (null when the token is not a person's)
create or replace function test_private.tok_person(p_token text)
returns test.people language sql stable set search_path = '' as $$
  select p.* from test.tokens t join test.people p on p.id = t.person_id
  where t.token = p_token and t.expires_at > now() and p.active
$$;

create or replace function test_private.need_person(p_token text, p_roles text[] default null)
returns test.people language plpgsql stable set search_path = '' as $$
declare p test.people := test_private.tok_person(p_token);
begin
  if p.id is null then raise exception 'AUTH: sign in again' using errcode = '28000'; end if;
  if p_roles is not null and not (test_private.eff_roles(p) && p_roles) then raise exception 'NOT ALLOWED: your role can''t do this'; end if;
  return p;
end $$;

-- HQ (owner token) or the branch's Ops Manager
create or replace function test_private.need_om_or_hq(p_token text, p_branch text)
returns uuid language plpgsql stable set search_path = '' as $$
declare k text := test_private.tok_kind(p_token); p test.people;
begin
  if k = 'owner' then return null; end if;
  p := test_private.tok_person(p_token);
  if p.id is null or p.branch is distinct from p_branch or not ('om' = any (test_private.eff_roles(p))) then
    raise exception 'AUTH: Ops Manager or HQ login needed' using errcode = '28000';
  end if;
  return p.id;
end $$;

create or replace function test_private.device_of(p_key text)
returns test.devices language plpgsql set search_path = '' as $$
declare d test.devices;
begin
  select * into d from test.devices where key_hash = test_private.key_hash(p_key);
  if d.id is null or d.revoked_at is not null then raise exception 'AUTH: this device was removed by HQ. Set it up again.' using errcode = '28000'; end if;
  update test.devices set last_seen = now() where id = d.id;
  return d;
end $$;

create or replace function test_private.temp_pin(p_len int)
returns text language sql volatile set search_path = '' as $$
  select string_agg((floor(random() * 10))::int::text, '') from generate_series(1, p_len)
$$;

create or replace function test_private.pin_ok(p_pin text, p_len int)
returns boolean language sql immutable set search_path = '' as $$
  select p_pin ~ ('^[0-9]{' || p_len || '}$')
     and p_pin !~ '^(.)\1+$'
     and position(p_pin in '0123456789012345') = 0
     and position(p_pin in '9876543210987654') = 0
$$;

------------------------------------------------------------------ device set-up and person sign-in
-- step 1 of setting up a device: the plant code shows the NDD and its Ops Managers
create or replace function test.device_setup_start(p_plant text)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare b test.branches; c text := trim(coalesce(p_plant, ''));
begin
  perform test_private.too_many('devsetup');
  select * into b from test.branches where active and c = any (plants) limit 1;
  if b.name is null then
    insert into test.login_attempts (key, ok) values ('devsetup', false);
    return jsonb_build_object('ok', false);
  end if;
  if b.login_mode <> 'people' then return jsonb_build_object('ok', false, 'notYet', true, 'branch', b.name); end if;
  return jsonb_build_object('ok', true, 'branch', b.name,
    'oms', coalesce((select jsonb_agg(jsonb_build_object('id', p.id, 'name', p.name) order by p.name) from test.people p
                     where p.branch = b.name and p.active and 'om' = any (test_private.eff_roles(p))), '[]'::jsonb));
end $$;

-- step 2: the Ops Manager's PIN sets the device up; the device keeps the returned key
create or replace function test.device_setup(p_plant text, p_person uuid, p_pin text, p_label text default '')
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare b test.branches; p test.people; k text; d uuid; c text := trim(coalesce(p_plant, ''));
begin
  perform test_private.too_many('devsetup');
  select * into b from test.branches where active and login_mode = 'people' and c = any (plants) limit 1;
  select * into p from test.people where id = p_person and active;
  if b.name is null or p.id is null or p.branch <> b.name or not ('om' = any (test_private.eff_roles(p)))
     or p.pin_hash is null or p.pin_hash <> extensions.crypt(coalesce(p_pin, ''), p.pin_hash)
     or (p.locked_until is not null and p.locked_until > now()) then
    insert into test.login_attempts (key, ok) values ('devsetup', false);
    return jsonb_build_object('ok', false);
  end if;
  insert into test.login_attempts (key, ok) values ('devsetup', true);
  k := encode(extensions.gen_random_bytes(32), 'hex');
  insert into test.devices (branch, label, key_hash, set_up_by) values (b.name, left(coalesce(nullif(trim(p_label), ''), 'Device'), 40), test_private.key_hash(k), p.id)
    returning id into d;
  return jsonb_build_object('ok', true, 'key', k, 'deviceId', d, 'branch', b.name);
end $$;

-- what the people screen needs; also tells the device when it has been removed
create or replace function test.device_info(p_key text)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare d test.devices := test_private.device_of(p_key); b test.branches; t test.stock_takes := test_private.cur();
begin
  select * into b from test.branches where name = d.branch;
  return jsonb_build_object('deviceId', d.id, 'label', d.label, 'branch', d.branch, 'loginMode', b.login_mode,
    'plant', b.plants[1],
    'people', coalesce((select jsonb_agg(test_private.person_json(p) order by p.name) from test.people p where p.branch = d.branch and p.active), '[]'::jsonb),
    'stockTake', case when t.kind = 'monthly' and t.status = 'open' and exists (select 1 from test_private.scoped_sys(t.id) s where s.branch = d.branch)
                      then jsonb_build_object('id', t.id, 'name', t.name) end);
end $$;

create or replace function test.person_login(p_key text, p_person uuid, p_pin text)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare d test.devices := test_private.device_of(p_key); p test.people; t text; r text[];
begin
  select * into p from test.people where id = p_person and active and branch = d.branch;
  if p.id is null then return jsonb_build_object('ok', false, 'gone', true); end if;
  if p.locked_until is not null and p.locked_until > now() then return jsonb_build_object('ok', false, 'lockedUntil', p.locked_until); end if;
  if p.pin_hash is null or p.pin_hash <> extensions.crypt(coalesce(p_pin, ''), p.pin_hash) then
    -- 5 wrong in a row: locked 15 minutes, then 5 more tries
    update test.people set
      locked_until = case when fails + 1 >= 5 then now() + interval '15 minutes' else locked_until end,
      fails = case when fails + 1 >= 5 then 0 else fails + 1 end
      where id = p.id;
    select * into p from test.people where id = p.id;
    return jsonb_build_object('ok', false, 'lockedUntil', case when p.locked_until > now() then p.locked_until end,
      'left', case when p.locked_until > now() then 0 else 5 - p.fails end);
  end if;
  update test.people set fails = 0, locked_until = null where id = p.id;
  r := test_private.eff_roles(p);
  t := test_private.new_tok('branch', p.branch, interval '12 hours', p.id, d.id, null);
  update test.tokens set sup = (r && array['sup', 'om']) where token = t;
  return jsonb_build_object('ok', true, 'token', t, 'branch', p.branch, 'mustChange', p.must_change, 'person', test_private.person_json(p));
end $$;

create or replace function test.person_set_pin(p_token text, p_pin text)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare p test.people := test_private.need_person(p_token); n int;
begin
  n := case when 'om' = any (test_private.eff_roles(p)) then 6 else 4 end;
  if not test_private.pin_ok(coalesce(p_pin, ''), n) then
    raise exception 'Use % digits, not all the same and not in a row like 1234', n;
  end if;
  update test.people set pin_hash = extensions.crypt(p_pin, extensions.gen_salt('bf')), must_change = false where id = p.id;
  return jsonb_build_object('ok', true);
end $$;

create or replace function test.person_set_lang(p_token text, p_lang text)
returns void language plpgsql volatile security definer set search_path = '' as $$
declare p test.people := test_private.need_person(p_token);
begin
  if p_lang not in ('en', 'ms') then raise exception 'Unknown language'; end if;
  update test.people set lang = p_lang where id = p.id;
end $$;

-- the monthly stock take keeps its own join: a counting token for the device's NDD while a stock take is open there
create or replace function test.device_join_take(p_key text)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare d test.devices := test_private.device_of(p_key); t test.stock_takes := test_private.cur();
begin
  if not (t.kind = 'monthly' and t.status = 'open' and exists (select 1 from test_private.scoped_sys(t.id) s where s.branch = d.branch)) then
    raise exception 'NOT OPEN: there is no stock take open at this warehouse';
  end if;
  return jsonb_build_object('ok', true, 'branch', d.branch,
    'token', test_private.new_tok('branch', d.branch, interval '1 day', null, d.id, null),
    'take', test_private.take_json(t));
end $$;

------------------------------------------------------------------ people (Ops Manager for their NDD, HQ for all)
create or replace function test.wh_people(p_token text, p_branch text)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
begin
  perform test_private.need_om_or_hq(p_token, p_branch);
  return coalesce((select jsonb_agg(test_private.person_json(p) order by p.active desc, p.name) from test.people p where p.branch = p_branch), '[]'::jsonb);
end $$;

create or replace function test.wh_person_save(p_token text, p_branch text, p_id uuid, p_name text, p_roles text[], p_active boolean default true, p_acting_om_until date default null)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare me uuid := test_private.need_om_or_hq(p_token, p_branch); hq boolean := me is null; p test.people; pin text; rs text[];
begin
  rs := array(select distinct x from unnest(coalesce(p_roles, '{}')) x where x in ('lo', 'admin', 'sup', 'om'));
  if trim(coalesce(p_name, '')) = '' then raise exception 'Enter a name'; end if;
  if not exists (select 1 from test.branches where name = p_branch) then raise exception 'Unknown warehouse'; end if;
  if array_length(rs, 1) is null then raise exception 'Pick at least one role'; end if;
  if p_id is not null then select * into p from test.people where id = p_id and branch = p_branch; if p.id is null then raise exception 'Person not found'; end if; end if;
  -- only HQ gives or takes the Ops Manager role, sets acting OM, or edits an Ops Manager
  if not hq and (('om' = any (rs)) is distinct from (p.id is not null and 'om' = any (p.roles))
                 or (p.id is not null and 'om' = any (p.roles) and p.id <> me)
                 or p_acting_om_until is distinct from p.acting_om_until) then
    raise exception 'NOT ALLOWED: only HQ can change an Ops Manager';
  end if;
  if not hq and p.id = me and not coalesce(p_active, true) then raise exception 'NOT ALLOWED: you can''t switch yourself off'; end if;
  if exists (select 1 from test.people x where x.branch = p_branch and x.active and lower(x.name) = lower(trim(p_name)) and x.id is distinct from p.id) then
    raise exception 'Someone at this warehouse already has that name. Add a surname or initial.';
  end if;
  if p.id is null then
    pin := test_private.temp_pin(case when 'om' = any (rs) then 6 else 4 end);
    insert into test.people (branch, name, roles, pin_hash, must_change, acting_om_until)
    values (p_branch, trim(p_name), rs, extensions.crypt(pin, extensions.gen_salt('bf')), true, p_acting_om_until) returning * into p;
  else
    update test.people set name = trim(p_name), roles = rs, active = coalesce(p_active, true), acting_om_until = p_acting_om_until
    where id = p.id returning * into p;
    if not p.active then delete from test.tokens where person_id = p.id; end if;
  end if;
  return test_private.person_json(p) || jsonb_build_object('tempPin', pin);
end $$;

create or replace function test.wh_person_reset(p_token text, p_id uuid)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare p test.people; me uuid; pin text;
begin
  select * into p from test.people where id = p_id;
  if p.id is null then raise exception 'Person not found'; end if;
  me := test_private.need_om_or_hq(p_token, p.branch);
  if me is not null and 'om' = any (p.roles) then raise exception 'NOT ALLOWED: HQ resets an Ops Manager''s PIN'; end if;
  pin := test_private.temp_pin(case when 'om' = any (test_private.eff_roles(p)) then 6 else 4 end);
  update test.people set pin_hash = extensions.crypt(pin, extensions.gen_salt('bf')), must_change = true, fails = 0, locked_until = null where id = p.id;
  delete from test.tokens where person_id = p.id;
  return jsonb_build_object('ok', true, 'tempPin', pin, 'name', p.name);
end $$;

create or replace function test.wh_person_unlock(p_token text, p_id uuid)
returns void language plpgsql volatile security definer set search_path = '' as $$
declare p test.people;
begin
  select * into p from test.people where id = p_id;
  if p.id is null then raise exception 'Person not found'; end if;
  perform test_private.need_om_or_hq(p_token, p.branch);
  update test.people set fails = 0, locked_until = null where id = p.id;
end $$;

------------------------------------------------------------------ devices (HQ)
create or replace function test.admin_devices(p_token text)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
begin
  perform test_private.need_owner(p_token);
  return coalesce((select jsonb_agg(jsonb_build_object('id', d.id, 'branch', d.branch, 'label', d.label, 'createdAt', d.created_at,
      'lastSeen', d.last_seen, 'setUpBy', (select name from test.people where id = d.set_up_by)) order by d.branch, d.created_at)
    from test.devices d where d.revoked_at is null), '[]'::jsonb);
end $$;

create or replace function test.admin_device_revoke(p_token text, p_id uuid)
returns void language plpgsql volatile security definer set search_path = '' as $$
begin
  perform test_private.need_owner(p_token);
  update test.devices set revoked_at = now() where id = p_id and revoked_at is null;
  delete from test.tokens where device_id = p_id;
end $$;

------------------------------------------------------------------ HQ named accounts
create or replace function test_private.hq_of(p_token text)
returns test.hq_users language sql stable set search_path = '' as $$
  select u.* from test.tokens t join test.hq_users u on u.id = t.hq_user
  where t.token = p_token and t.expires_at > now() and u.active
$$;

-- superadmin; or, while no superadmin exists yet, the shared owner password (to make the first one)
create or replace function test_private.need_super(p_token text)
returns void language plpgsql stable set search_path = '' as $$
declare u test.hq_users := test_private.hq_of(p_token);
begin
  if u.role = 'superadmin' then return; end if;
  if u.id is null and test_private.tok_kind(p_token) = 'owner'
     and not exists (select 1 from test.hq_users where role = 'superadmin' and active) then return; end if;
  raise exception 'AUTH: superadmin login needed' using errcode = '28000';
end $$;

create or replace function test.hq_login(p_email text, p_password text)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare u test.hq_users; e text := lower(trim(coalesce(p_email, ''))); k text;
begin
  perform test_private.too_many('hq:' || e);
  select * into u from test.hq_users where email = e and active;
  if u.id is null or u.pw_hash <> extensions.crypt(coalesce(p_password, ''), u.pw_hash) then
    insert into test.login_attempts (key, ok) values ('hq:' || e, false);
    return jsonb_build_object('ok', false);
  end if;
  insert into test.login_attempts (key, ok) values ('hq:' || e, true);
  update test.hq_users set last_login = now() where id = u.id;
  k := case when u.role = 'finance' then 'finance' else 'owner' end;
  return jsonb_build_object('ok', true, 'kind', k, 'token', test_private.new_tok(k, null, interval '14 days', null, null, u.id),
    'user', jsonb_build_object('id', u.id, 'name', u.name, 'email', u.email, 'role', u.role), 'mustChange', u.must_change);
end $$;

create or replace function test.hq_me(p_token text)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare u test.hq_users := test_private.hq_of(p_token); k text := test_private.tok_kind(p_token);
begin
  if k is null or k = 'branch' then raise exception 'AUTH: sign in again' using errcode = '28000'; end if;
  return jsonb_build_object('kind', k, 'shared', u.id is null,
    'user', case when u.id is not null then jsonb_build_object('id', u.id, 'name', u.name, 'email', u.email, 'role', u.role) end,
    'mustChange', coalesce(u.must_change, false),
    'sharedLogin', coalesce((test_private.setting('shared_login') #>> '{}')::boolean, true),
    'superExists', exists (select 1 from test.hq_users where role = 'superadmin' and active));
end $$;

create or replace function test.hq_set_password(p_token text, p_old text, p_new text)
returns void language plpgsql volatile security definer set search_path = '' as $$
declare u test.hq_users := test_private.hq_of(p_token);
begin
  if u.id is null then raise exception 'AUTH: sign in with your own account' using errcode = '28000'; end if;
  if u.pw_hash <> extensions.crypt(coalesce(p_old, ''), u.pw_hash) then raise exception 'Current password is wrong'; end if;
  if length(coalesce(p_new, '')) < 8 then raise exception 'Use at least 8 characters'; end if;
  update test.hq_users set pw_hash = extensions.crypt(p_new, extensions.gen_salt('bf')), must_change = false where id = u.id;
end $$;

create or replace function test.hq_users_list(p_token text)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
begin
  perform test_private.need_super(p_token);
  return coalesce((select jsonb_agg(jsonb_build_object('id', id, 'email', email, 'name', name, 'role', role, 'active', active, 'lastLogin', last_login)
    order by active desc, role, name) from test.hq_users), '[]'::jsonb);
end $$;

create or replace function test.hq_user_save(p_token text, p_id uuid, p_email text, p_name text, p_role text, p_active boolean default true)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare me test.hq_users := test_private.hq_of(p_token); u test.hq_users; pw text; e text := lower(trim(coalesce(p_email, '')));
begin
  perform test_private.need_super(p_token);
  if e !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' then raise exception 'Enter a valid email'; end if;
  if trim(coalesce(p_name, '')) = '' then raise exception 'Enter a name'; end if;
  if p_role not in ('superadmin', 'admin', 'finance') then raise exception 'Pick a role'; end if;
  -- the shared owner password can only make the first superadmin
  if me.id is null and (p_id is not null or p_role <> 'superadmin') then raise exception 'NOT ALLOWED: make the first superadmin account first'; end if;
  if p_id is not null and p_id = me.id and (p_role <> 'superadmin' or not coalesce(p_active, true)) then raise exception 'NOT ALLOWED: you can''t remove your own superadmin'; end if;
  if exists (select 1 from test.hq_users where email = e and id is distinct from p_id) then raise exception 'That email already has an account'; end if;
  if p_id is null then
    pw := encode(extensions.gen_random_bytes(6), 'hex');
    insert into test.hq_users (email, name, role, pw_hash) values (e, trim(p_name), p_role, extensions.crypt(pw, extensions.gen_salt('bf'))) returning * into u;
  else
    update test.hq_users set email = e, name = trim(p_name), role = p_role, active = coalesce(p_active, true) where id = p_id returning * into u;
    if u.id is null then raise exception 'Account not found'; end if;
    if not u.active then delete from test.tokens where hq_user = u.id; end if;
  end if;
  return jsonb_build_object('id', u.id, 'email', u.email, 'name', u.name, 'role', u.role, 'active', u.active, 'tempPassword', pw);
end $$;

create or replace function test.hq_user_reset(p_token text, p_id uuid)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare pw text := encode(extensions.gen_random_bytes(6), 'hex'); u test.hq_users;
begin
  perform test_private.need_super(p_token);
  update test.hq_users set pw_hash = extensions.crypt(pw, extensions.gen_salt('bf')), must_change = true where id = p_id returning * into u;
  if u.id is null then raise exception 'Account not found'; end if;
  delete from test.tokens where hq_user = u.id;
  return jsonb_build_object('tempPassword', pw, 'email', u.email);
end $$;

-- superadmin can switch off the shared owner/finance passwords once named accounts are in use
create or replace function test.hq_shared_login(p_token text, p_on boolean)
returns void language plpgsql volatile security definer set search_path = '' as $$
begin
  if (test_private.hq_of(p_token)).role is distinct from 'superadmin' then raise exception 'AUTH: superadmin login needed' using errcode = '28000'; end if;
  insert into test.settings (key, value) values ('shared_login', to_jsonb(coalesce(p_on, true)))
    on conflict (key) do update set value = excluded.value;
  if not coalesce(p_on, true) then delete from test.tokens where kind in ('owner', 'finance') and hq_user is null; end if;
end $$;

-- shared passwords: refused once the superadmin switched them off
create or replace function test.admin_login(p_password text)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare oh text; fh text; pw text := coalesce(p_password, '');
begin
  if not coalesce((test_private.setting('shared_login') #>> '{}')::boolean, true) then return jsonb_build_object('ok', false, 'disabled', true); end if;
  perform test_private.too_many('admin');
  select value into oh from test_private.secrets where key = 'owner_hash';
  select value into fh from test_private.secrets where key = 'finance_hash';
  if pw <> '' and oh is not null and extensions.crypt(pw, oh) = oh then
    insert into test.login_attempts (key, ok) values ('admin', true);
    return jsonb_build_object('ok', true, 'kind', 'owner', 'token', test_private.new_token('owner', null, 14));
  elsif pw <> '' and fh is not null and extensions.crypt(pw, fh) = fh then
    insert into test.login_attempts (key, ok) values ('admin', true);
    return jsonb_build_object('ok', true, 'kind', 'finance', 'token', test_private.new_token('finance', null, 14));
  end if;
  insert into test.login_attempts (key, ok) values ('admin', false);
  return jsonb_build_object('ok', false);
end $$;

------------------------------------------------------------------ plant-code logins stop where an NDD uses names and PINs
create or replace function test.plant_login(p_code text)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare b test.branches; c text := trim(coalesce(p_code, ''));
begin
  perform test_private.too_many('plant');
  select * into b from test.branches where active and c = any (plants) limit 1;
  if not found then
    insert into test.login_attempts (key, ok) values ('plant', false);
    return jsonb_build_object('ok', false);
  end if;
  if b.login_mode = 'people' then return jsonb_build_object('ok', false, 'people', true, 'branch', b.name); end if;
  return jsonb_build_object('ok', true, 'token', test_private.new_token('branch', b.name, 30), 'branch', b.name, 'plant', c,
    'take', test_private.take_json(test_private.take_for(b.name)), 'wait', test_private.daily_wait(b.name, test_private.today()));
end $$;

create or replace function test.sup_login(p_code text, p_pin text)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare b test.branches; c text := trim(coalesce(p_code, '')); t text;
begin
  perform test_private.too_many('sup');
  select * into b from test.branches where active and c = any (plants) limit 1;
  if found and b.login_mode = 'people' then return jsonb_build_object('ok', false, 'people', true, 'branch', b.name); end if;
  if not found or b.sup_hash is null or b.sup_hash <> extensions.crypt(coalesce(p_pin, ''), b.sup_hash) then
    insert into test.login_attempts (key, ok) values ('sup', false);
    return jsonb_build_object('ok', false);
  end if;
  t := test_private.new_token('branch', b.name, 14);
  update test.tokens set sup = true where token = t;
  return jsonb_build_object('ok', true, 'token', t, 'branch', b.name, 'mustChange', b.sup_must_change);
end $$;

------------------------------------------------------------------ grants
revoke all on function test_private.mw_now(), test_private.new_tok(text, text, interval, uuid, uuid, uuid), test_private.key_hash(text), test_private.eff_roles(test.people),
  test_private.person_json(test.people), test_private.tok_person(text), test_private.need_person(text, text[]), test_private.need_om_or_hq(text, text),
  test_private.device_of(text), test_private.temp_pin(int), test_private.pin_ok(text, int), test_private.hq_of(text), test_private.need_super(text) from public, anon, authenticated;
do $$ declare f text; begin
  foreach f in array array[
    'device_setup_start(text)', 'device_setup(text, uuid, text, text)', 'device_info(text)', 'person_login(text, uuid, text)',
    'person_set_pin(text, text)', 'person_set_lang(text, text)', 'device_join_take(text)',
    'wh_people(text, text)', 'wh_person_save(text, text, uuid, text, text[], boolean, date)', 'wh_person_reset(text, uuid)', 'wh_person_unlock(text, uuid)',
    'admin_devices(text)', 'admin_device_revoke(text, uuid)',
    'hq_login(text, text)', 'hq_me(text)', 'hq_set_password(text, text, text)', 'hq_users_list(text)',
    'hq_user_save(text, uuid, text, text, text, boolean)', 'hq_user_reset(text, uuid)', 'hq_shared_login(text, boolean)',
    'admin_login(text)', 'plant_login(text)', 'sup_login(text, text)'] loop
    execute format('revoke all on function test.%s from public', f);
    execute format('grant execute on function test.%s to anon, authenticated', f);
  end loop;
end $$;

-- ===== 023_lsh.sql
-- 023: LSH (Laporan Stok Harian), the daily stock ledger kept by the warehouse.
-- Every movement is a row (in pcs) between areas: in, gs (good stock), stg (staging: invoiced, not loaded), bs (bad stock), out.
-- Balances are always the sum of the ledger. The Ops Manager closes the day at the cut-off; HQ's evening MB52 is then
-- compared area by area (gs with good locations, bs with bad ones; stg is already out of SAP at invoice).

------------------------------------------------------------------ schema
alter table test.branches add column if not exists lsh_enabled boolean not null default false;
alter table test.branches add column if not exists lsh_cutoff time not null default '16:00';
alter table test.branches add column if not exists lsh_start date;

create table if not exists test.lsh_moves (
  id uuid primary key default gen_random_uuid(),
  entry_id uuid not null,                      -- lines saved together (one document)
  branch text not null references test.branches(name) on update cascade on delete cascade,
  day date not null,                           -- business day it counts for
  type text not null check (type in ('receive', 'invoice', 'load', 'fail_back', 'reversal', 'redeliver', 'return', 'to_bs', 'transfer_out', 'correction', 'reset')),
  code text not null,
  qty numeric not null check (qty > 0),        -- pcs
  from_area text not null check (from_area in ('in', 'gs', 'stg', 'bs', 'out')),
  to_area text not null check (to_area in ('in', 'gs', 'stg', 'bs', 'out')),
  doc_no text not null default '',
  ref_no text not null default '',             -- second document, e.g. the reversal number
  reason text,
  note text,
  by_person uuid references test.people(id) on delete set null,
  by_hq uuid references test.hq_users(id) on delete set null,
  by_name text not null default '',
  device_id uuid,
  happened_at timestamptz not null,
  recorded_at timestamptz not null default now(),
  status text not null default 'ok' check (status in ('ok', 'pending', 'rejected', 'undone')),
  fixes_entry uuid,                            -- a correction points at the entry it changes
  decided_by_name text,
  decided_at timestamptz,
  check (from_area <> to_area)
);
create index if not exists lsh_moves_branch_code on test.lsh_moves (branch, code);
create index if not exists lsh_moves_branch_doc on test.lsh_moves (branch, doc_no);
create index if not exists lsh_moves_entry on test.lsh_moves (entry_id);
create index if not exists lsh_moves_branch_day on test.lsh_moves (branch, day);

create table if not exists test.lsh_days (
  branch text not null references test.branches(name) on update cascade on delete cascade,
  day date not null,
  status text not null default 'open' check (status in ('open', 'closed')),
  closed_at timestamptz,
  closed_by_name text,
  late boolean not null default false,
  auto boolean not null default false,
  closing jsonb not null default '{}'::jsonb,  -- {code: {gs, stg, bs}} in pcs, at close
  warnings jsonb not null default '{}'::jsonb,
  primary key (branch, day)
);

create table if not exists test.lsh_recon (
  branch text not null references test.branches(name) on update cascade on delete cascade,
  day date not null,
  code text not null,
  area text not null check (area in ('gs', 'bs')),
  lsh_q numeric not null default 0,
  sap_q numeric not null default 0,
  diff numeric not null default 0,
  status text not null default 'open' check (status in ('match', 'open', 'explained')),
  reason text check (reason in ('sap', 'lsh_error', 'not_recorded', 'physical')),
  note text,
  set_by_name text,
  set_at timestamptz,
  due_at timestamptz,
  since_day date,                               -- first day this same difference showed
  snap_id uuid,
  primary key (branch, day, code, area)
);

do $$ declare t text; begin
  foreach t in array array['lsh_moves', 'lsh_days', 'lsh_recon'] loop
    execute format('alter table test.%I enable row level security', t);
    execute format('revoke all on test.%I from anon, authenticated', t);
  end loop;
end $$;

------------------------------------------------------------------ helpers
create or replace function test_private.kl_date(p timestamptz)
returns date language sql immutable set search_path = '' as $$ select (p at time zone 'Asia/Kuala_Lumpur')::date $$;
create or replace function test_private.kl_time(p timestamptz)
returns time language sql immutable set search_path = '' as $$ select (p at time zone 'Asia/Kuala_Lumpur')::time $$;

create or replace function test_private.is_workday(p_branch text, d date)
returns boolean language sql stable set search_path = '' as $$
  select coalesce((select extract(isodow from d)::int = any (work_days) from test.branches where name = p_branch), true)
$$;

create or replace function test_private.next_workday(p_branch text, d date)
returns date language sql stable set search_path = '' as $$
  select min(x)::date from generate_series(d, d + 14, interval '1 day') x where test_private.is_workday(p_branch, x::date)
$$;

-- balance per code and area at a moment (ok rows only)
create or replace function test_private.lsh_bal(p_branch text, p_at timestamptz)
returns table (code text, area text, qty numeric) language sql stable set search_path = '' as $$
  select code, area, sum(q) from (
    select code, to_area as area, qty as q from test.lsh_moves where branch = p_branch and status = 'ok' and happened_at <= p_at and to_area in ('gs', 'stg', 'bs')
    union all
    select code, from_area, -qty from test.lsh_moves where branch = p_branch and status = 'ok' and happened_at <= p_at and from_area in ('gs', 'stg', 'bs')
  ) x group by code, area having sum(q) <> 0
$$;

-- per invoice in staging: what waits to be loaded and what came back waiting for the SAP reversal
create or replace function test_private.lsh_stg(p_branch text)
returns table (doc_no text, code text, waiting numeric, failed numeric, first_at timestamptz, failed_at timestamptz, fail_reason text)
language sql stable set search_path = '' as $$
  select doc_no, code,
    sum(case when type = 'invoice' then qty when type = 'load' then -qty else 0 end),
    sum(case when type = 'fail_back' then qty when type in ('reversal', 'redeliver') then -qty else 0 end),
    min(happened_at) filter (where type = 'invoice'),
    max(happened_at) filter (where type = 'fail_back'),
    (array_agg(reason order by happened_at desc) filter (where type = 'fail_back'))[1]
  from test.lsh_moves where branch = p_branch and status = 'ok' and type in ('invoice', 'load', 'fail_back', 'reversal', 'redeliver')
  group by doc_no, code
  having sum(case when type = 'invoice' then qty when type = 'load' then -qty else 0 end) <> 0
      or sum(case when type = 'fail_back' then qty when type in ('reversal', 'redeliver') then -qty else 0 end) <> 0
$$;

-- days not closed by the end of the day are closed by the app, marked late
create or replace function test_private.lsh_autoclose(p_branch text)
returns void language plpgsql set search_path = '' as $$
declare b test.branches; d date; tday date := test_private.today();
begin
  select * into b from test.branches where name = p_branch;
  if not b.lsh_enabled or b.lsh_start is null then return; end if;
  for d in select x::date from generate_series(b.lsh_start, tday - 1, interval '1 day') x
           where test_private.is_workday(p_branch, x::date)
             and not exists (select 1 from test.lsh_days y where y.branch = p_branch and y.day = x::date and y.status = 'closed') loop
    insert into test.lsh_days (branch, day, status, closed_at, closed_by_name, late, auto, closing)
    values (p_branch, d, 'closed', ((d + 1)::timestamp at time zone 'Asia/Kuala_Lumpur') - interval '1 second', 'App (not closed)', true, true,
            test_private.lsh_closing(p_branch, ((d + 1)::timestamp at time zone 'Asia/Kuala_Lumpur') - interval '1 second'))
    on conflict (branch, day) do update set status = 'closed', closed_at = excluded.closed_at, closed_by_name = excluded.closed_by_name,
      late = true, auto = true, closing = excluded.closing;
  end loop;
end $$;

create or replace function test_private.lsh_closing(p_branch text, p_at timestamptz)
returns jsonb language sql stable set search_path = '' as $$
  select coalesce(jsonb_object_agg(code, a), '{}'::jsonb) from (
    select code, jsonb_object_agg(area, qty) as a from test_private.lsh_bal(p_branch, p_at) group by code) x
$$;

-- the day an entry made now counts for: today until it is closed, then the next working day
create or replace function test_private.lsh_day(p_branch text)
returns date language plpgsql set search_path = '' as $$
declare d date := test_private.today();
begin
  perform test_private.lsh_autoclose(p_branch);
  if not test_private.is_workday(p_branch, d) or exists (select 1 from test.lsh_days where branch = p_branch and day = d and status = 'closed') then
    d := test_private.next_workday(p_branch, d + 1);
  end if;
  return d;
end $$;

create or replace function test_private.lsh_branch_ok(p_branch text)
returns test.branches language plpgsql stable set search_path = '' as $$
declare b test.branches;
begin
  select * into b from test.branches where name = p_branch;
  if not coalesce(b.lsh_enabled, false) then raise exception 'NOT ALLOWED: LSH is not switched on for this warehouse'; end if;
  return b;
end $$;

create or replace function test_private.ctn(p_code text, p_q numeric)
returns numeric language sql stable set search_path = '' as $$
  select case when coalesce(s.per, 0) > 0 then round(p_q / s.per, 2) else null end from test.skus s where s.code = p_code
$$;

------------------------------------------------------------------ recording
-- one entry = one document with one or more SKU lines; qty in pcs
-- p: {type, doc, ref, reason, note, happenedAt, lines: [{code, qty, area}]}
create or replace function test.lsh_add(p_token text, p jsonb)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare me test.people := test_private.need_person(p_token, array['lo', 'om']); b test.branches; e uuid := gen_random_uuid();
        ty text := p ->> 'type'; doc text := trim(coalesce(p ->> 'doc', '')); ref text := trim(coalesce(p ->> 'ref', ''));
        rsn text := nullif(trim(coalesce(p ->> 'reason', '')), ''); nt text := nullif(trim(coalesce(p ->> 'note', '')), '');
        d date; hat timestamptz := test_private.mw_now(); l jsonb; fa text; ta text; q numeric; c text; avail numeric; dev uuid; warn jsonb := '[]'::jsonb; nb numeric;
begin
  b := test_private.lsh_branch_ok(me.branch);
  d := test_private.lsh_day(me.branch);
  select device_id into dev from test.tokens where token = p_token;
  if ty not in ('receive', 'invoice', 'fail_back', 'reversal', 'redeliver', 'return', 'to_bs', 'transfer_out') then raise exception 'Unknown movement'; end if;
  if ty = 'to_bs' then
    if doc = '' and nt is null then raise exception 'Enter a reference or a note'; end if;
  elsif doc = '' then raise exception 'Enter the document number'; end if;
  if ty = 'fail_back' and (rsn is null or rsn not in ('outlet_closed', 'refused', 'wrong_item', 'no_time', 'other')) then raise exception 'Pick why it came back'; end if;
  if ty = 'reversal' and ref = '' then raise exception 'Enter the SAP reversal number'; end if;
  if jsonb_array_length(coalesce(p -> 'lines', '[]'::jsonb)) = 0 then raise exception 'Add at least one SKU'; end if;
  -- "happened at" may be set earlier today (recorded late), never in the future or before today
  if p ->> 'happenedAt' is not null and d = test_private.today() then
    hat := least(test_private.mw_now(), greatest((p ->> 'happenedAt')::timestamptz, (d::timestamp at time zone 'Asia/Kuala_Lumpur')));
  end if;
  for l in select * from jsonb_array_elements(p -> 'lines') loop
    c := trim(coalesce(l ->> 'code', '')); q := (l ->> 'qty')::numeric;
    if not exists (select 1 from test.skus where code = c) then raise exception 'Unknown SKU %', c; end if;
    if q is null or q <= 0 then raise exception 'Quantity must be more than 0 (%)', c; end if;
    fa := case ty when 'receive' then 'in' when 'return' then 'in' when 'invoice' then 'gs' when 'to_bs' then 'gs' when 'transfer_out' then 'gs'
                  when 'fail_back' then 'out' else 'stg' end;
    ta := case ty when 'receive' then case when l ->> 'area' = 'bs' then 'bs' else 'gs' end
                  when 'return' then case when l ->> 'area' = 'gs' then 'gs' else 'bs' end
                  when 'invoice' then 'stg' when 'to_bs' then 'bs' when 'transfer_out' then 'out'
                  when 'fail_back' then 'stg' when 'reversal' then 'gs' else 'out' end;
    -- failed delivery: at most what was loaded on that invoice; reversal/redeliver: at most what waits
    if ty = 'fail_back' then
      select coalesce(sum(case when type = 'load' then qty when type = 'fail_back' then -qty when type = 'redeliver' then qty else 0 end), 0) into avail
      from test.lsh_moves where branch = me.branch and doc_no = doc and code = c and status = 'ok';
      if q > avail then raise exception 'Only % pcs of % went out on this invoice', avail, c; end if;
    elsif ty in ('reversal', 'redeliver') then
      select coalesce(sum(failed), 0) into avail from test_private.lsh_stg(me.branch) where doc_no = doc and code = c;
      if q > avail then raise exception 'Only % pcs of % are waiting on this invoice', avail, c; end if;
    end if;
    insert into test.lsh_moves (entry_id, branch, day, type, code, qty, from_area, to_area, doc_no, ref_no, reason, note, by_person, by_name, device_id, happened_at)
    values (e, me.branch, d, ty, c, q, fa, ta, doc, ref, rsn, nt, me.id, me.name, dev, hat);
    if fa in ('gs', 'bs') then
      select coalesce(sum(qty), 0) into nb from test_private.lsh_bal(me.branch, test_private.mw_now() + interval '1 second') x where x.code = c and x.area = fa;
      if nb < 0 then warn := warn || jsonb_build_object('code', c, 'area', fa, 'qty', nb); end if;
    end if;
  end loop;
  return jsonb_build_object('ok', true, 'entry', e, 'day', d, 'negative', warn);
end $$;

-- a truck leaves: load what waits on the invoices (all of it, or the quantities given per invoice and SKU)
create or replace function test.lsh_load(p_token text, p_docs text[], p_qty jsonb default null)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare me test.people := test_private.need_person(p_token, array['lo', 'om']); e uuid := gen_random_uuid(); d date; r record; q numeric; n int := 0; dev uuid;
begin
  perform test_private.lsh_branch_ok(me.branch);
  d := test_private.lsh_day(me.branch);
  select device_id into dev from test.tokens where token = p_token;
  for r in select * from test_private.lsh_stg(me.branch) s where s.doc_no = any (p_docs) and s.waiting > 0 loop
    q := coalesce((p_qty -> r.doc_no ->> r.code)::numeric, r.waiting);
    if q > r.waiting then raise exception 'Only % pcs of % wait on invoice %', r.waiting, r.code, r.doc_no; end if;
    if q > 0 then
      insert into test.lsh_moves (entry_id, branch, day, type, code, qty, from_area, to_area, doc_no, by_person, by_name, device_id, happened_at)
      values (e, me.branch, d, 'load', r.code, q, 'stg', 'out', r.doc_no, me.id, me.name, dev, test_private.mw_now());
      n := n + 1;
    end if;
  end loop;
  if n = 0 then raise exception 'Nothing waits to be loaded on these invoices'; end if;
  return jsonb_build_object('ok', true, 'entry', e, 'lines', n);
end $$;

-- the person who saved an entry can take it back for 10 minutes while its day is open; it stays in the history
create or replace function test.lsh_undo(p_token text, p_entry uuid)
returns void language plpgsql volatile security definer set search_path = '' as $$
declare me test.people := test_private.need_person(p_token); m test.lsh_moves;
begin
  select * into m from test.lsh_moves where entry_id = p_entry limit 1;
  if m.id is null then raise exception 'Entry not found'; end if;
  if m.by_person is distinct from me.id then raise exception 'NOT ALLOWED: only who saved it can undo it. Ask for a correction.'; end if;
  if m.status <> 'ok' or m.recorded_at < now() - interval '10 minutes' then raise exception 'NOT ALLOWED: undo works for 10 minutes. Ask for a correction.'; end if;
  if exists (select 1 from test.lsh_days where branch = m.branch and day = m.day and status = 'closed') then raise exception 'NOT ALLOWED: the day is closed. Ask for a correction.'; end if;
  if m.type in ('invoice') and exists (select 1 from test.lsh_moves where branch = m.branch and doc_no = m.doc_no and type = 'load' and status = 'ok') then
    raise exception 'NOT ALLOWED: this invoice is already loaded. Ask for a correction.';
  end if;
  update test.lsh_moves set status = 'undone', decided_at = now(), decided_by_name = me.name where entry_id = p_entry;
end $$;

-- a correction: lines that move stock between areas, waiting for the Ops Manager (or HQ when the OM asks)
-- p: {fixes (entry id, optional), reason, lines: [{code, qty (pcs, signed), area}]}: +qty adds to the area, -qty takes away
create or replace function test.lsh_correct(p_token text, p jsonb)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare me test.people := test_private.need_person(p_token, array['lo', 'om', 'sup', 'admin']); e uuid := gen_random_uuid(); d date; l jsonb; q numeric; a text; c text; dev uuid;
        rsn text := nullif(trim(coalesce(p ->> 'reason', '')), ''); fx uuid := nullif(p ->> 'fixes', '')::uuid;
begin
  perform test_private.lsh_branch_ok(me.branch);
  if rsn is null then raise exception 'Say why it needs correcting'; end if;
  if jsonb_array_length(coalesce(p -> 'lines', '[]'::jsonb)) = 0 then raise exception 'Add at least one line'; end if;
  if fx is not null and not exists (select 1 from test.lsh_moves where entry_id = fx and branch = me.branch) then raise exception 'Entry not found'; end if;
  d := test_private.lsh_day(me.branch);
  select device_id into dev from test.tokens where token = p_token;
  for l in select * from jsonb_array_elements(p -> 'lines') loop
    c := trim(coalesce(l ->> 'code', '')); q := (l ->> 'qty')::numeric; a := l ->> 'area';
    if not exists (select 1 from test.skus where code = c) then raise exception 'Unknown SKU %', c; end if;
    if a not in ('gs', 'stg', 'bs') or q is null or q = 0 then raise exception 'Each line needs an area and a quantity'; end if;
    insert into test.lsh_moves (entry_id, branch, day, type, code, qty, from_area, to_area, doc_no, reason, by_person, by_name, device_id, happened_at, status, fixes_entry)
    values (e, me.branch, d, 'correction', c, abs(q), case when q > 0 then 'in' else a end, case when q > 0 then a else 'out' end,
            coalesce(nullif(trim(p ->> 'doc'), ''), ''), rsn, me.id, me.name, dev, test_private.mw_now(), 'pending', fx);
  end loop;
  return jsonb_build_object('ok', true, 'entry', e);
end $$;

create or replace function test.lsh_decide(p_token text, p_entry uuid, p_ok boolean)
returns void language plpgsql volatile security definer set search_path = '' as $$
declare m test.lsh_moves; me uuid; nm text; asker test.people;
begin
  select * into m from test.lsh_moves where entry_id = p_entry and status = 'pending' limit 1;
  if m.id is null then raise exception 'Nothing to decide'; end if;
  me := test_private.need_om_or_hq(p_token, m.branch);
  select * into asker from test.people where id = m.by_person;
  if me is not null and (me = m.by_person) then raise exception 'NOT ALLOWED: someone else approves your own correction'; end if;
  if me is not null and 'om' = any (test_private.eff_roles(asker)) then raise exception 'NOT ALLOWED: HQ approves an Ops Manager''s correction'; end if;
  nm := coalesce((select name from test.people where id = me), (test_private.hq_of(p_token)).name, 'HQ');
  -- approved lines count from now
  update test.lsh_moves set status = case when p_ok then 'ok' else 'rejected' end, decided_by_name = nm, decided_at = now(),
    happened_at = case when p_ok then test_private.mw_now() else happened_at end
  where entry_id = p_entry and status = 'pending';
end $$;

------------------------------------------------------------------ close the day
create or replace function test_private.lsh_warnings(p_branch text)
returns jsonb language sql stable set search_path = '' as $$
  select jsonb_build_object(
    'stgOld', (select count(distinct doc_no) from test_private.lsh_stg(p_branch) where waiting > 0 and first_at < test_private.mw_now() - interval '24 hours'),
    'failedWaiting', (select count(distinct doc_no) from test_private.lsh_stg(p_branch) where failed > 0),
    'pending', (select count(distinct entry_id) from test.lsh_moves where branch = p_branch and status = 'pending'),
    'entries', (select count(distinct entry_id) from test.lsh_moves where branch = p_branch and day = test_private.today() and status = 'ok'))
$$;

create or replace function test.lsh_close_day(p_token text, p_pin text)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare me test.people := test_private.need_person(p_token, array['om']); b test.branches; d date; late boolean; w jsonb;
begin
  b := test_private.lsh_branch_ok(me.branch);
  if me.pin_hash is null or me.pin_hash <> extensions.crypt(coalesce(p_pin, ''), me.pin_hash) then raise exception 'Wrong PIN'; end if;
  d := test_private.lsh_day(me.branch);
  if d > test_private.today() then raise exception 'NOT ALLOWED: today is already closed'; end if;
  late := test_private.kl_time(test_private.mw_now()) > b.lsh_cutoff;
  w := test_private.lsh_warnings(me.branch);
  insert into test.lsh_days (branch, day, status, closed_at, closed_by_name, late, closing, warnings)
  values (me.branch, d, 'closed', test_private.mw_now(), me.name, late, test_private.lsh_closing(me.branch, test_private.mw_now()), w)
  on conflict (branch, day) do update set status = 'closed', closed_at = excluded.closed_at, closed_by_name = excluded.closed_by_name,
    late = excluded.late, auto = false, closing = excluded.closing, warnings = excluded.warnings;
  -- an evening MB52 of this day may already be in
  perform test_private.lsh_build_recon(s.id) from test.snapshots s where s.snap_date = d;
  return jsonb_build_object('ok', true, 'day', d, 'late', late, 'warnings', w);
end $$;

------------------------------------------------------------------ comparison with SAP (evening MB52)
create or replace function test_private.lsh_build_recon(p_snap uuid)
returns void language plpgsql set search_path = '' as $$
declare s test.snapshots; b test.branches; dy test.lsh_days; r record; prev test.lsh_recon;
begin
  select * into s from test.snapshots where id = p_snap;
  if s.id is null then return; end if;
  for b in select * from test.branches where lsh_enabled loop
    perform test_private.lsh_autoclose(b.name);
    select * into dy from test.lsh_days where branch = b.name and day = s.snap_date and status = 'closed';
    -- only an evening file (loaded after the cut-off of that day) says how the day ended
    if dy.branch is null or s.loaded_at < (s.snap_date + b.lsh_cutoff) at time zone 'Asia/Kuala_Lumpur' then continue; end if;
    delete from test.lsh_recon where branch = b.name and day = s.snap_date;
    for r in
      with l as (select c.key as code, a.key as area, (a.value #>> '{}')::numeric as q
                 from jsonb_each(dy.closing) c, jsonb_each(c.value) a where a.key in ('gs', 'bs')),
           sp as (select code, case when stype = 'bad' then 'bs' else 'gs' end as area, sum(qty) as q
                  from test.snap_stock where snap_id = s.id and branch = b.name group by 1, 2),
           k as (select code, area from l union select code, area from sp)
      select k.code, k.area, coalesce(l.q, 0) as lq, coalesce(sp.q, 0) as sq
      from k left join l using (code, area) left join sp using (code, area)
    loop
      select * into prev from test.lsh_recon x where x.branch = b.name and x.code = r.code and x.area = r.area and x.day < s.snap_date
        order by x.day desc limit 1;
      insert into test.lsh_recon (branch, day, code, area, lsh_q, sap_q, diff, status, reason, note, set_by_name, set_at, due_at, since_day, snap_id)
      values (b.name, s.snap_date, r.code, r.area, r.lq, r.sq, r.lq - r.sq,
        case when r.lq = r.sq then 'match' when prev.diff = r.lq - r.sq and prev.status = 'explained' then 'explained' else 'open' end,
        case when r.lq <> r.sq and prev.diff = r.lq - r.sq then prev.reason end,
        case when r.lq <> r.sq and prev.diff = r.lq - r.sq then prev.note end,
        case when r.lq <> r.sq and prev.diff = r.lq - r.sq then prev.set_by_name end,
        case when r.lq <> r.sq and prev.diff = r.lq - r.sq then prev.set_at end,
        case when r.lq = r.sq then null when prev.diff = r.lq - r.sq and prev.status <> 'match' then prev.due_at else s.loaded_at + interval '24 hours' end,
        case when r.lq = r.sq then null when prev.diff = r.lq - r.sq and prev.status <> 'match' then coalesce(prev.since_day, prev.day) else s.snap_date end,
        s.id);
    end loop;
  end loop;
end $$;

-- the evening MB52 goes through the existing daily upload (latest version, 017); the comparison is built right after it
create or replace function test.admin_load_daily(p_token text, p_date date, p_payload jsonb)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare sid uuid; b text; pl jsonb; n int := 0; t test.stock_takes;
begin
  perform test_private.need_admin(p_token);
  if p_date is null or p_date <> test_private.today() then raise exception 'Daily stock must be today''s MB52 (stock date %). It releases today''s daily counts.', to_char(test_private.today(), 'DD Mon YYYY'); end if;
  insert into test.snapshots (snap_date, meta, loaded_at) values (p_date, coalesce(p_payload -> 'meta', '{}'::jsonb), test_private.mw_now())
    on conflict (snap_date) do update set meta = excluded.meta, loaded_at = excluded.loaded_at
    returning id into sid;
  delete from test.snap_stock where snap_id = sid;
  for b in select jsonb_object_keys(p_payload -> 'byBr') loop
    insert into test.snap_stock (snap_id, branch, code, batch, qty, unit_cost, sloc)
    select sid, b, r ->> 0, coalesce(r ->> 1, ''), (r ->> 2)::numeric, nullif(r ->> 3, '')::numeric, r ->> 4
    from jsonb_array_elements(p_payload -> 'byBr' -> b) r;
    n := n + 1;
  end loop;
  -- bad stock (BS00, BS01, SH00) is kept apart: daily lists, ABC and good-stock counts never use it
  for b in select jsonb_object_keys(coalesce(p_payload -> 'byBrBad', '{}'::jsonb)) loop
    insert into test.snap_stock (snap_id, branch, code, batch, qty, unit_cost, sloc, stype)
    select sid, b, r ->> 0, coalesce(r ->> 1, ''), (r ->> 2)::numeric, nullif(r ->> 3, '')::numeric, r ->> 4, 'bad'
    from jsonb_array_elements(p_payload -> 'byBrBad' -> b) r;
  end loop;
  for b, pl in select key, value from jsonb_each(coalesce(p_payload -> 'plants', '{}'::jsonb)) loop
    update test.branches set plants = array(select distinct x from unnest(plants || array(select jsonb_array_elements_text(pl))) x where x <> '')
      where name = b;
  end loop;
  insert into test.skus (code, descr)
  select d.key, d.value #>> '{}' from jsonb_each(coalesce(p_payload -> 'descs', '{}'::jsonb)) d
  on conflict (code) do update set descr = case when test.skus.descr = '' then excluded.descr else test.skus.descr end;
  insert into test.skus (code, descr) select distinct code, '' from test.snap_stock where snap_id = sid on conflict (code) do nothing;
  -- ABC of this month is redone from the newest upload until the warehouse's first count of the month is logged
  -- (so a wrong first file doesn't fix the classes for the whole month)
  delete from test.sku_class sc where sc.month = date_trunc('month', p_date)::date and not sc.override
    and sc.branch in (select jsonb_object_keys(p_payload -> 'byBr'))
    and not exists (select 1 from test.count_log l where l.branch = sc.branch and l.count_date >= date_trunc('month', p_date)::date);
  -- ...and rebuilt right away from this upload. Before 012 it was only rebuilt when the next daily list was planned,
  -- so a second upload on the same day left the ABC, the supervisor's plan and the dashboard empty until tomorrow.
  perform test_private.ensure_abc(x, date_trunc('month', p_date)::date, sid) from jsonb_object_keys(p_payload -> 'byBr') x;
  -- refresh open daily counts that use an older or the same upload, but only while their count window is still on:
  -- the evening MB52 (for LSH) must not replace the stock a morning count was compared with
  for t in select x.* from test.stock_takes x join test.snapshots s on s.id = x.snap_id join test.branches br on br.name = x.branch
           where x.kind = 'daily' and x.status = 'open' and x.count_date >= p_date and s.snap_date <= p_date
             and (x.count_date > test_private.today() or test_private.kl_time(test_private.mw_now()) <= coalesce(x.due_to, br.count_to)) loop
    delete from test.sys_stock where take_id = t.id;
    insert into test.sys_stock (take_id, branch, code, batch, qty, unit_cost, sloc)
    select t.id, s.branch, s.code, s.batch, s.qty, s.unit_cost, s.sloc
    from test.snap_stock s where s.snap_id = sid and s.branch = t.branch and s.stype = 'good' and s.code = any (t.skus);
    update test.stock_takes set snap_id = sid where id = t.id;
  end loop;
  perform test_private.lsh_build_recon(sid);
  delete from test.snapshots where id in (select id from test.snapshots order by snap_date desc offset 14)
    and id not in (select snap_id from test.stock_takes where snap_id is not null and status = 'open');
  return jsonb_build_object('branches', n, 'date', p_date,
    'lsh', (select coalesce(jsonb_agg(jsonb_build_object('branch', x.name,
              'closed', exists (select 1 from test.lsh_days y where y.branch = x.name and y.day = p_date and y.status = 'closed'),
              'built', exists (select 1 from test.lsh_recon r where r.branch = x.name and r.day = p_date))), '[]'::jsonb)
            from test.branches x where x.lsh_enabled));
end $$;

-- reason for a difference: the branch's Ops Manager or HQ
create or replace function test.lsh_reason(p_token text, p_branch text, p_day date, p_code text, p_area text, p_reason text, p_note text)
returns void language plpgsql volatile security definer set search_path = '' as $$
declare me uuid := test_private.need_om_or_hq(p_token, p_branch); nm text;
begin
  if p_reason not in ('sap', 'lsh_error', 'not_recorded', 'physical') then raise exception 'Pick a reason'; end if;
  nm := coalesce((select name from test.people where id = me), (test_private.hq_of(p_token)).name, 'HQ');
  update test.lsh_recon set reason = p_reason, note = nullif(trim(coalesce(p_note, '')), ''), status = 'explained', set_by_name = nm, set_at = now()
  where branch = p_branch and day = p_day and code = p_code and area = p_area and status <> 'match';
  if not found then raise exception 'Difference not found'; end if;
end $$;

------------------------------------------------------------------ what the warehouse device shows
create or replace function test_private.lsh_recon_json(p_branch text, p_day date, p_all boolean)
returns jsonb language sql stable set search_path = '' as $$
  select coalesce(jsonb_agg(jsonb_build_object('code', r.code, 'area', r.area, 'lsh', r.lsh_q, 'sap', r.sap_q, 'diff', r.diff,
      'status', r.status, 'reason', r.reason, 'note', r.note, 'setBy', r.set_by_name, 'dueAt', r.due_at, 'since', r.since_day,
      'descr', (select descr from test.skus where code = r.code), 'per', (select per from test.skus where code = r.code))
    order by r.status = 'match', abs(r.diff) desc), '[]'::jsonb)
  from test.lsh_recon r where r.branch = p_branch and r.day = p_day and (p_all or r.status <> 'match')
$$;

create or replace function test_private.lsh_stg_json(p_branch text)
returns jsonb language sql stable set search_path = '' as $$
  select coalesce(jsonb_agg(x order by x ->> 'firstAt'), '[]'::jsonb) from (
    select jsonb_build_object('doc', doc_no, 'firstAt', min(first_at), 'failedAt', max(failed_at), 'reason', max(fail_reason),
      'waiting', sum(waiting), 'failed', sum(failed),
      'lines', jsonb_agg(jsonb_build_object('code', code, 'waiting', waiting, 'failed', failed) order by code)) as x
    from test_private.lsh_stg(p_branch) group by doc_no) y
$$;

create or replace function test.lsh_today(p_token text)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare me test.people := test_private.need_person(p_token); b test.branches; d date; last date; cday test.lsh_days;
begin
  select * into b from test.branches where name = me.branch;
  if not b.lsh_enabled then return jsonb_build_object('enabled', false); end if;
  d := test_private.lsh_day(me.branch);
  select max(day) into last from test.lsh_recon where branch = me.branch;
  select * into cday from test.lsh_days where branch = me.branch and day = test_private.today();
  return jsonb_build_object('enabled', true, 'branch', me.branch, 'day', d, 'today', test_private.today(), 'now', test_private.mw_now(),
    'cutoff', to_char(b.lsh_cutoff, 'HH24:MI'), 'started', b.lsh_start is not null,
    'todayClosed', cday.status = 'closed', 'closedAt', cday.closed_at, 'closedBy', cday.closed_by_name, 'closedLate', cday.late,
    'balance', (select coalesce(jsonb_object_agg(area, q), '{}'::jsonb) from (select area, sum(qty) q from test_private.lsh_bal(me.branch, test_private.mw_now()) group by area) x),
    'byCode', test_private.lsh_closing(me.branch, test_private.mw_now()),
    'staging', test_private.lsh_stg_json(me.branch),
    'warnings', test_private.lsh_warnings(me.branch),
    'entries', (select coalesce(jsonb_agg(e order by e ->> 'at' desc), '[]'::jsonb) from (
        select jsonb_build_object('entry', entry_id, 'type', min(type), 'doc', min(doc_no), 'ref', min(ref_no), 'reason', min(reason), 'note', min(note),
          'by', min(by_name), 'mine', bool_and(by_person = me.id), 'at', max(happened_at), 'recordedAt', max(recorded_at), 'status', min(status),
          'canUndo', bool_and(by_person = me.id and status = 'ok' and recorded_at > now() - interval '10 minutes'),
          'lines', jsonb_agg(jsonb_build_object('code', code, 'qty', qty, 'from', from_area, 'to', to_area) order by code)) e
        from test.lsh_moves where branch = me.branch and (day = d or day = test_private.today()) and type <> 'reset' group by entry_id) z),
    'pending', (select coalesce(jsonb_agg(e), '[]'::jsonb) from (
        select jsonb_build_object('entry', entry_id, 'by', min(by_name), 'byOm', bool_or('om' = any (coalesce((select roles from test.people where id = by_person), '{}'))),
          'mine', bool_and(by_person = me.id), 'reason', min(reason), 'at', max(recorded_at), 'fixes', min(fixes_entry::text),
          'lines', jsonb_agg(jsonb_build_object('code', code, 'qty', qty, 'from', from_area, 'to', to_area))) e
        from test.lsh_moves where branch = me.branch and status = 'pending' group by entry_id) z),
    'reconDay', last,
    'diffs', case when last is null then '[]'::jsonb else test_private.lsh_recon_json(me.branch, last, false) end);
end $$;

------------------------------------------------------------------ HQ
create or replace function test.admin_lsh_branch(p_token text, p_branch text, p_login_mode text, p_lsh boolean, p_cutoff text)
returns void language plpgsql volatile security definer set search_path = '' as $$
begin
  perform test_private.need_owner(p_token);
  if p_login_mode not in ('plant', 'people') then raise exception 'Unknown login mode'; end if;
  if p_lsh and p_login_mode <> 'people' then raise exception 'LSH needs name and PIN login'; end if;
  update test.branches set login_mode = p_login_mode, lsh_enabled = coalesce(p_lsh, false),
    lsh_cutoff = coalesce(nullif(p_cutoff, '')::time, lsh_cutoff)
  where name = p_branch;
  if not found then raise exception 'Unknown warehouse'; end if;
end $$;

-- set LSH to physical stock (a closed stock take) or to SAP (an MB52 upload), per area, at a moment
create or replace function test.admin_lsh_reset(p_token text, p_branch text, p_source text, p_ref uuid, p_at timestamptz default null)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare b test.branches; e uuid := gen_random_uuid(); at timestamptz := coalesce(p_at, test_private.mw_now()); d date; r record; nm text; lbl text; n int := 0; u test.hq_users := test_private.hq_of(p_token);
        tk test.stock_takes;
begin
  perform test_private.need_owner(p_token);
  b := test_private.lsh_branch_ok(p_branch);
  nm := coalesce(u.name, 'HQ');
  if p_source = 'take' then
    select * into tk from test.stock_takes where id = p_ref and status = 'closed';
    if tk.id is null then raise exception 'Pick a closed stock take'; end if;
    lbl := 'Reset to stock take: ' || tk.name;
  elsif p_source = 'snapshot' then
    select 'Opening from MB52 of ' || to_char(snap_date, 'DD Mon YYYY') into lbl from test.snapshots where id = p_ref;
    if lbl is null then raise exception 'Pick an MB52 upload'; end if;
  else raise exception 'Unknown source'; end if;
  if b.lsh_start is null then update test.branches set lsh_start = test_private.kl_date(at) where name = p_branch; end if;
  d := test_private.lsh_day(p_branch);
  for r in
    with tgt as (
      select code, case when tk.stock_type = 'bad' then 'bs' else 'gs' end as area, phys_q as q
        from test.count_log where p_source = 'take' and take_id = p_ref and branch = p_branch and phys_q is not null
      union all
      select code, case when stype = 'bad' then 'bs' else 'gs' end, sum(qty)
        from test.snap_stock where p_source = 'snapshot' and snap_id = p_ref and branch = p_branch group by code, stype),
    now_b as (select code, area, qty from test_private.lsh_bal(p_branch, at))
    select coalesce(t.code, n2.code) as code, coalesce(t.area, n2.area) as area, coalesce(t.q, 0) - coalesce(n2.qty, 0) as delta
    from tgt t full join now_b n2 on n2.code = t.code and n2.area = t.area
    -- an MB52 opening sets good and bad stock; a stock take only the SKUs it counted, in the area it counted
    where (p_source = 'snapshot' and coalesce(t.area, n2.area) in ('gs', 'bs'))
       or (p_source = 'take' and t.code is not null)
  loop
    if r.delta <> 0 then
      insert into test.lsh_moves (entry_id, branch, day, type, code, qty, from_area, to_area, doc_no, by_hq, by_name, happened_at)
      values (e, p_branch, d, 'reset', r.code, abs(r.delta), case when r.delta > 0 then 'in' else r.area end, case when r.delta > 0 then r.area else 'out' end,
              lbl, u.id, nm, at);
      n := n + 1;
    end if;
  end loop;
  return jsonb_build_object('ok', true, 'lines', n, 'label', lbl);
end $$;

create or replace function test.admin_lsh(p_token text)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare b test.branches; out jsonb := '[]'::jsonb; last date; td test.lsh_days;
begin
  perform test_private.need_admin(p_token);
  for b in select * from test.branches where active order by name loop
    if b.lsh_enabled then
      perform test_private.lsh_autoclose(b.name);
      select max(day) into last from test.lsh_recon where branch = b.name;
      select * into td from test.lsh_days where branch = b.name and day = test_private.today();
    else last := null; td := null; end if;
    out := out || jsonb_build_object('branch', b.name, 'plant', b.plants[1], 'loginMode', b.login_mode, 'lsh', b.lsh_enabled,
      'cutoff', to_char(b.lsh_cutoff, 'HH24:MI'), 'started', b.lsh_start,
      'people', (select count(*) from test.people p where p.branch = b.name and p.active),
      'devices', (select count(*) from test.devices d where d.branch = b.name and d.revoked_at is null),
      'todayClosed', td.status = 'closed', 'closedAt', td.closed_at, 'late', td.late,
      'reconDay', last,
      'open', case when last is null then 0 else (select count(*) from test.lsh_recon r where r.branch = b.name and r.day = last and r.status = 'open') end,
      'explained', case when last is null then 0 else (select count(*) from test.lsh_recon r where r.branch = b.name and r.day = last and r.status = 'explained') end,
      'match', case when last is null then 0 else (select count(*) from test.lsh_recon r where r.branch = b.name and r.day = last and r.status = 'match') end,
      'stg', case when b.lsh_enabled then test_private.lsh_stg_json(b.name) else '[]'::jsonb end,
      'onTime', case when b.lsh_start is null then null else jsonb_build_object(
         'days', (select count(*) from test.lsh_days y where y.branch = b.name and y.status = 'closed'),
         'late', (select count(*) from test.lsh_days y where y.branch = b.name and y.status = 'closed' and y.late)) end);
  end loop;
  return jsonb_build_object('branches', out, 'today', test_private.today(), 'now', test_private.mw_now(),
    'snapshots', (select coalesce(jsonb_agg(jsonb_build_object('id', id, 'date', snap_date, 'loadedAt', loaded_at) order by snap_date desc), '[]'::jsonb) from test.snapshots),
    'takes', (select coalesce(jsonb_agg(jsonb_build_object('id', id, 'name', name, 'stockType', stock_type, 'closedAt', closed_at) order by closed_at desc), '[]'::jsonb)
              from test.stock_takes where kind = 'monthly' and status = 'closed'));
end $$;

-- comparison of one NDD and day, with the daily count next to it (count vs LSH at the moment of the count)
create or replace function test.admin_lsh_recon(p_token text, p_branch text, p_day date)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare d date := p_day; tk test.stock_takes; at timestamptz; dcc jsonb := '{}'::jsonb; r record;
begin
  perform test_private.need_om_or_hq(p_token, p_branch);
  if d is null then select max(day) into d from test.lsh_recon where branch = p_branch; end if;
  -- the first daily count after the day
  select * into tk from test.stock_takes where kind = 'daily' and branch = p_branch and count_date > d and status = 'closed' order by count_date limit 1;
  if tk.id is not null then
    select max(submitted_at) into at from test.count_sessions where take_id = tk.id and branch = p_branch;
    if at is not null then
      for r in select l.code, l.phys_q, coalesce((select qty from test_private.lsh_bal(p_branch, at) x where x.code = l.code and x.area = 'gs'), 0) as lq
               from test.count_log l where l.take_id = tk.id and l.branch = p_branch loop
        dcc := dcc || jsonb_build_object(r.code, jsonb_build_object('count', r.phys_q, 'lsh', r.lq, 'diff', r.phys_q - r.lq));
      end loop;
    end if;
  end if;
  return jsonb_build_object('branch', p_branch, 'day', d,
    'days', (select coalesce(jsonb_agg(distinct day order by day desc), '[]'::jsonb) from test.lsh_recon where branch = p_branch),
    'closedAt', (select closed_at from test.lsh_days where branch = p_branch and day = d),
    'rows', test_private.lsh_recon_json(p_branch, d, true), 'dcc', dcc, 'dccDate', tk.count_date, 'dccAt', at);
end $$;

-- one invoice's lines: what was invoiced, loaded, came back and waits (failed delivery screen)
create or replace function test.lsh_invoice(p_token text, p_doc text)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare me test.people := test_private.need_person(p_token);
begin
  return coalesce((select jsonb_agg(jsonb_build_object('code', code, 'invoiced', inv, 'loaded', ld, 'canFail', cf, 'waiting', wt, 'failed', fl) order by code)
    from (select code,
      coalesce(sum(qty) filter (where type = 'invoice'), 0) as inv,
      coalesce(sum(qty) filter (where type = 'load'), 0) as ld,
      coalesce(sum(case when type = 'load' then qty when type = 'fail_back' then -qty when type = 'redeliver' then qty else 0 end), 0) as cf,
      coalesce(sum(case when type = 'invoice' then qty when type = 'load' then -qty else 0 end), 0) as wt,
      coalesce(sum(case when type = 'fail_back' then qty when type in ('reversal', 'redeliver') then -qty else 0 end), 0) as fl
      from test.lsh_moves where branch = me.branch and doc_no = trim(coalesce(p_doc, '')) and status = 'ok'
        and type in ('invoice', 'load', 'fail_back', 'reversal', 'redeliver') group by code) x), '[]'::jsonb);
end $$;

------------------------------------------------------------------ grants
revoke all on function test_private.kl_date(timestamptz), test_private.kl_time(timestamptz), test_private.is_workday(text, date), test_private.next_workday(text, date),
  test_private.lsh_bal(text, timestamptz), test_private.lsh_stg(text), test_private.lsh_autoclose(text), test_private.lsh_closing(text, timestamptz), test_private.lsh_day(text),
  test_private.lsh_branch_ok(text), test_private.ctn(text, numeric), test_private.lsh_warnings(text), test_private.lsh_build_recon(uuid),
  test_private.lsh_recon_json(text, date, boolean), test_private.lsh_stg_json(text) from public, anon, authenticated;
do $$ declare f text; begin
  foreach f in array array[
    'lsh_add(text, jsonb)', 'lsh_load(text, text[], jsonb)', 'lsh_undo(text, uuid)', 'lsh_correct(text, jsonb)', 'lsh_decide(text, uuid, boolean)',
    'lsh_close_day(text, text)', 'lsh_invoice(text, text)', 'lsh_reason(text, text, date, text, text, text, text)', 'lsh_today(text)',
    'admin_load_daily(text, date, jsonb)', 'admin_lsh_branch(text, text, text, boolean, text)', 'admin_lsh_reset(text, text, text, uuid, timestamptz)',
    'admin_lsh(text)', 'admin_lsh_recon(text, text, date)'] loop
    execute format('revoke all on function test.%s from public', f);
    execute format('grant execute on function test.%s to anon, authenticated', f);
  end loop;
end $$;

-- ===== 024_my_warehouse.sql
-- 024: the app is now called My Warehouse (title kept if an admin had set their own)
update test.settings set value = '"My Warehouse"' where key = 'title' and value #>> '{}' in ('NDD Stock Count', '');

-- ===== 025_username_login.sql
-- 025: one login page. Warehouse people sign in with a username and a 6-digit PIN from any phone (no device set-up);
-- HQ signs in with email and password on the same page. NDDs on the plant code keep it until HQ switches them.
-- The devices table and its functions from 022 stay but the app no longer uses them.

alter table test.people add column if not exists username text;

-- a username from the name and the NDD's plant code, e.g. "ravi.1503"; a number is added when it is taken
create or replace function test_private.suggest_username(p_name text, p_branch text, p_except uuid default null)
returns text language plpgsql stable set search_path = '' as $$
declare base text; u text; i int := 1;
begin
  base := lower(regexp_replace(split_part(trim(coalesce(p_name, '')), ' ', 1), '[^A-Za-z0-9]', '', 'g'));
  if base = '' then base := 'user'; end if;
  base := base || '.' || coalesce((select plants[1] from test.branches where name = p_branch), 'ndd');
  u := base;
  while exists (select 1 from test.people where lower(username) = u and id is distinct from p_except) loop
    i := i + 1; u := base || i;
  end loop;
  return u;
end $$;

do $$ declare p record; begin
  for p in select id, name, branch from test.people where username is null order by created_at loop
    update test.people set username = test_private.suggest_username(p.name, p.branch, p.id) where id = p.id;
  end loop;
end $$;
alter table test.people alter column username set not null;
create unique index if not exists people_username on test.people (lower(username));

-- every PIN is 6 digits now (no device behind it any more)
create or replace function test_private.person_json(p test.people)
returns jsonb language sql stable set search_path = '' as $$
  select jsonb_build_object('id', p.id, 'name', p.name, 'username', p.username, 'roles', to_jsonb(test_private.eff_roles(p)), 'lang', p.lang,
    'locked', p.locked_until is not null and p.locked_until > now(), 'lockedUntil', p.locked_until,
    'actingOmUntil', p.acting_om_until, 'active', p.active, 'pinSet', p.pin_hash is not null and not p.must_change)
$$;

create or replace function test.user_login(p_user text, p_pin text)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare u text := lower(trim(coalesce(p_user, ''))); p test.people; b test.branches; t text; r text[];
begin
  perform test_private.too_many('user:' || u);
  select * into p from test.people where lower(username) = u and active;
  if p.id is null then
    insert into test.login_attempts (key, ok) values ('user:' || u, false);
    return jsonb_build_object('ok', false);
  end if;
  select * into b from test.branches where name = p.branch;
  if not b.active or b.login_mode <> 'people' then return jsonb_build_object('ok', false, 'plant', true, 'branch', b.name); end if;
  if p.locked_until is not null and p.locked_until > now() then return jsonb_build_object('ok', false, 'lockedUntil', p.locked_until); end if;
  if p.pin_hash is null or p.pin_hash <> extensions.crypt(coalesce(p_pin, ''), p.pin_hash) then
    -- 5 wrong in a row: locked 15 minutes, then 5 more tries
    update test.people set
      locked_until = case when fails + 1 >= 5 then now() + interval '15 minutes' else locked_until end,
      fails = case when fails + 1 >= 5 then 0 else fails + 1 end
      where id = p.id;
    select * into p from test.people where id = p.id;
    insert into test.login_attempts (key, ok) values ('user:' || u, false);
    return jsonb_build_object('ok', false, 'lockedUntil', case when p.locked_until > now() then p.locked_until end,
      'left', case when p.locked_until > now() then 0 else 5 - p.fails end);
  end if;
  insert into test.login_attempts (key, ok) values ('user:' || u, true);
  update test.people set fails = 0, locked_until = null where id = p.id;
  r := test_private.eff_roles(p);
  t := test_private.new_tok('branch', p.branch, interval '12 hours', p.id, null, null);
  update test.tokens set sup = (r && array['sup', 'om']) where token = t;
  return jsonb_build_object('ok', true, 'token', t, 'branch', p.branch, 'mustChange', p.must_change, 'person', test_private.person_json(p));
end $$;

create or replace function test.person_set_pin(p_token text, p_pin text)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare p test.people := test_private.need_person(p_token);
begin
  if not test_private.pin_ok(coalesce(p_pin, ''), 6) then
    raise exception 'Use 6 digits, not all the same and not in a row like 123456';
  end if;
  if p.pin_hash is not null and p.pin_hash = extensions.crypt(p_pin, p.pin_hash) then raise exception 'Choose a new PIN, not the temporary one'; end if;
  update test.people set pin_hash = extensions.crypt(p_pin, extensions.gen_salt('bf')), must_change = false where id = p.id;
  return jsonb_build_object('ok', true);
end $$;

-- who is signed in, and whether a monthly stock take is open at their NDD
create or replace function test.wh_me(p_token text)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare p test.people := test_private.need_person(p_token); t test.stock_takes := test_private.cur();
begin
  return jsonb_build_object('person', test_private.person_json(p), 'branch', p.branch,
    'stockTake', case when t.kind = 'monthly' and t.status = 'open' and exists (select 1 from test_private.scoped_sys(t.id) s where s.branch = p.branch)
                      then jsonb_build_object('id', t.id, 'name', t.name) end);
end $$;

-- the monthly stock take: Admin, Supervisor or Ops Manager opens counting on this phone for the helpers
create or replace function test.person_join_take(p_token text)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare p test.people := test_private.need_person(p_token, array['admin', 'sup', 'om']); t test.stock_takes := test_private.cur();
begin
  if not (t.kind = 'monthly' and t.status = 'open' and exists (select 1 from test_private.scoped_sys(t.id) s where s.branch = p.branch)) then
    raise exception 'NOT OPEN: there is no stock take open at this warehouse';
  end if;
  return jsonb_build_object('ok', true, 'branch', p.branch,
    'token', test_private.new_tok('branch', p.branch, interval '1 day', null, null, null),
    'take', test_private.take_json(t));
end $$;

-- people: a username is part of a person now
drop function if exists test.wh_person_save(text, text, uuid, text, text[], boolean, date);
create or replace function test.wh_person_save(p_token text, p_branch text, p_id uuid, p_name text, p_username text, p_roles text[], p_active boolean default true, p_acting_om_until date default null)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare me uuid := test_private.need_om_or_hq(p_token, p_branch); hq boolean := me is null; p test.people; pin text; rs text[];
        un text := lower(trim(coalesce(p_username, '')));
begin
  rs := array(select distinct x from unnest(coalesce(p_roles, '{}')) x where x in ('lo', 'admin', 'sup', 'om'));
  if trim(coalesce(p_name, '')) = '' then raise exception 'Enter a name'; end if;
  if not exists (select 1 from test.branches where name = p_branch) then raise exception 'Unknown warehouse'; end if;
  if array_length(rs, 1) is null then raise exception 'Pick at least one role'; end if;
  if p_id is not null then select * into p from test.people where id = p_id and branch = p_branch; if p.id is null then raise exception 'Person not found'; end if; end if;
  if un = '' then un := coalesce(p.username, test_private.suggest_username(p_name, p_branch, p.id)); end if;
  if un !~ '^[a-z0-9][a-z0-9._-]{2,31}$' then raise exception 'Username: 3 to 32 letters or numbers (dot, dash and underscore allowed), no spaces'; end if;
  if exists (select 1 from test.people x where lower(x.username) = un and x.id is distinct from p.id) then raise exception 'That username is taken. Try %', test_private.suggest_username(p_name, p_branch, p.id); end if;
  -- only HQ gives or takes the Ops Manager role, sets acting OM, or edits an Ops Manager
  if not hq and (('om' = any (rs)) is distinct from (p.id is not null and 'om' = any (p.roles))
                 or (p.id is not null and 'om' = any (p.roles) and p.id <> me)
                 or p_acting_om_until is distinct from p.acting_om_until) then
    raise exception 'NOT ALLOWED: only HQ can change an Ops Manager';
  end if;
  if not hq and p.id = me and not coalesce(p_active, true) then raise exception 'NOT ALLOWED: you can''t switch yourself off'; end if;
  if exists (select 1 from test.people x where x.branch = p_branch and x.active and lower(x.name) = lower(trim(p_name)) and x.id is distinct from p.id) then
    raise exception 'Someone at this warehouse already has that name. Add a surname or initial.';
  end if;
  if p.id is null then
    pin := test_private.temp_pin(6);
    insert into test.people (branch, name, username, roles, pin_hash, must_change, acting_om_until)
    values (p_branch, trim(p_name), un, rs, extensions.crypt(pin, extensions.gen_salt('bf')), true, p_acting_om_until) returning * into p;
  else
    update test.people set name = trim(p_name), username = un, roles = rs, active = coalesce(p_active, true), acting_om_until = p_acting_om_until
    where id = p.id returning * into p;
    if not p.active then delete from test.tokens where person_id = p.id; end if;
  end if;
  return test_private.person_json(p) || jsonb_build_object('tempPin', pin);
end $$;

create or replace function test.wh_person_reset(p_token text, p_id uuid)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare p test.people; me uuid; pin text := test_private.temp_pin(6);
begin
  select * into p from test.people where id = p_id;
  if p.id is null then raise exception 'Person not found'; end if;
  me := test_private.need_om_or_hq(p_token, p.branch);
  if me is not null and 'om' = any (p.roles) then raise exception 'NOT ALLOWED: HQ resets an Ops Manager''s PIN'; end if;
  update test.people set pin_hash = extensions.crypt(pin, extensions.gen_salt('bf')), must_change = true, fails = 0, locked_until = null where id = p.id;
  delete from test.tokens where person_id = p.id;
  return jsonb_build_object('ok', true, 'tempPin', pin, 'name', p.name, 'username', p.username);
end $$;

-- the OM closes the day with their 6-digit PIN (unchanged); devices are no longer needed to sign in
revoke all on function test_private.suggest_username(text, text, uuid) from public, anon, authenticated;
do $$ declare f text; begin
  foreach f in array array['user_login(text, text)', 'person_set_pin(text, text)', 'wh_me(text)', 'person_join_take(text)',
    'wh_person_save(text, text, uuid, text, text, text[], boolean, date)', 'wh_person_reset(text, uuid)'] loop
    execute format('revoke all on function test.%s from public', f);
    execute format('grant execute on function test.%s to anon, authenticated', f);
  end loop;
  -- the device set-up and device sign-in are retired
  foreach f in array array['device_setup_start(text)', 'device_setup(text, uuid, text, text)', 'device_info(text)', 'person_login(text, uuid, text)', 'device_join_take(text)'] loop
    execute format('revoke all on function test.%s from anon, authenticated', f);
  end loop;
end $$;

-- ===== 026_set_pin_once.sql
-- 026: choosing a PIN twice in a row (a double tap sends it twice) is fine; only the temporary PIN can't be kept.
create or replace function test.person_set_pin(p_token text, p_pin text)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare p test.people := test_private.need_person(p_token);
begin
  if not test_private.pin_ok(coalesce(p_pin, ''), 6) then
    raise exception 'Use 6 digits, not all the same and not in a row like 123456';
  end if;
  if p.pin_hash is not null and p.pin_hash = extensions.crypt(p_pin, p.pin_hash) then
    if p.must_change then raise exception 'Choose a new PIN, not the temporary one'; end if;
    return jsonb_build_object('ok', true);
  end if;
  update test.people set pin_hash = extensions.crypt(p_pin, extensions.gen_salt('bf')), must_change = false where id = p.id;
  return jsonb_build_object('ok', true);
end $$;
revoke all on function test.person_set_pin(text, text) from public;
grant execute on function test.person_set_pin(text, text) to anon, authenticated;

-- ===== 027_product_master_load.sql
-- v2.20.0 data load from the product master (Nabati_MY_Product_Master_30Nov2026.xlsx, built from the Nov 2026 spec,
-- the 11 catalogs, MB52 and the app's own list). Only touches SKUs already in test.skus.
-- 1) barcodes: add the ones the app did not have yet; when one barcode is printed on several SKUs on the list,
--    store them all in alts so a scan asks which one (never guesses). Barcodes whose level differs between SKUs
--    (spec errors) and barcodes failing the EAN-13 check digit are left out. Existing rows keep their code and level.
with m(b,c,u) as (values ('8993175532297','320383','PCS'),('8993175532303','320383','BOX'),('8993175532327','320383','CTN'),('8993175536707','320457','BOX'),('8993175536714','320457','CTN'),('8993175531863','320490','PCS'),('8993175531894','320490','BOX'),('8993175532150','320490','CTN'),('8993175532419','320550','PCS'),('8993175532426','320550','BOX'),('8993175532433','320550','CTN'),('8993175540551','320580','BOX'),('8993175540568','320580','CTN'),('8993175537896','320586','PCS'),('8993175537902','320586','CTN'),('8993175532891','321247','PCS'),('8993175532907','321247','BOX'),('8993175539944','321247','CTN'),('8993175539517','321279','PCS'),('8993175546539','321279','BOX'),('8993175539524','321279','CTN'),('8993175535885','321287','PCS'),('8993175546522','321287','BOX'),('8993175537032','321287','CTN'),('8993175540520','322215','BOX'),('8993175540537','322215','CTN'),('8993175536813','323625','PCS'),('8993175536820','323625','BOX'),('8993175536837','323625','CTN'),('8993175532297','323636','PCS'),('8993175532303','323636','BOX'),('8993175532327','323636','CTN'),('8993175538145','324124','PCS'),('8993175546515','324124','BOX'),('8993175538152','324124','CTN'),('8993175543798','331048','PCS'),('8993175543804','331048','CTN'),('8993175538596','331117','PCS'),('8993175538602','331117','CTN'),('8993175538572','340000','PCS'),('8993175538589','340000','CTN'),('8993175547222','340001','PCS'),('8993175547239','340001','BOX'),('8993175547246','340001','CTN'),('8993175547284','340002','PCS'),('8993175547291','340002','BOX'),('8993175547307','340002','CTN'),('8993175547253','340003','PCS'),('8993175547260','340003','BOX'),('8993175547277','340003','CTN'),('8993175547314','340004','PCS'),('8993175547321','340004','BOX'),('8993175547338','340004','CTN'),('8993175541916','340007','BOX'),('8993175547536','340008','BOX'),('8993175547543','340008','CTN'),('8993175547123','340015','PCS'),('8993175548076','340015','BOX'),('8993175547130','340015','CTN'),('8993175531863','340017','PCS'),('8993175531894','340017','BOX'),('8993175532150','340017','CTN'),('8993175532891','340018','PCS'),('8993175532907','340018','BOX'),('8993175539944','340018','CTN'),('8993175532457','340019','PCS'),('8993175532648','340019','BOX'),('8993175532617','340019','CTN'),('8993175536844','340020','PCS'),('8993175536851','340020','BOX'),('8993175536868','340020','CTN'),('8993175547222','340021','PCS'),('8993175547239','340021','BOX'),('8993175547246','340021','CTN'),('8993175538145','340022','PCS'),('8993175546515','340022','BOX'),('8993175538152','340022','CTN'),('8993175545884','340023','PCS'),('8993175545884','340023','BOX'),('8993175546485','340023','CTN'),('8993175536707','340024','PCS'),('8993175536707','340024','BOX'),('8993175536714','340024','CTN'),('8993175547222','340025','PCS'),('8993175547239','340025','BOX'),('8993175547246','340025','CTN'),('8993175538145','340027','PCS'),('8993175546515','340027','BOX'),('8993175538152','340027','CTN'),('8993175555487','340028','PCS'),('8993175555487','340028','BOX'),('8993175555494','340028','CTN'),('8993175559355','340029','PCS'),('8993175559355','340029','BOX'),('8993175559362','340029','CTN'),('8993175536707','340030','PCS'),('8993175536714','340030','CTN'),('8993175547222','340031','PCS'),('8993175547239','340031','BOX'),('8993175547246','340031','CTN'),('8993175540384','340032','PCS'),('8993175540391','340032','BOX'),('8993175540407','340032','CTN'),('8993175537285','340034','PCS'),('8993175537292','340034','CTN'),('8993175547253','340101','PCS'),('8993175547260','340101','BOX'),('8993175547277','340101','CTN'),('8993175535885','340102','PCS'),('8993175546522','340102','BOX'),('8993175537032','340102','CTN'),('8993175545891','340103','PCS'),('8993175545891','340103','BOX'),('8993175547482','340103','CTN'),('8993175547253','340104','PCS'),('8993175547260','340104','BOX'),('8993175547277','340104','CTN'),('8993175535885','340106','PCS'),('8993175546522','340106','BOX'),('8993175537032','340106','CTN'),('8993175538596','340107','PCS'),('8993175538602','340107','CTN'),('8993175555500','340108','PCS'),('8993175555500','340108','BOX'),('8993175555517','340108','CTN'),('8993175559379','340109','PCS'),('8993175559379','340109','BOX'),('8993175559386','340109','CTN'),('8993175547253','340110','PCS'),('8993175547260','340110','BOX'),('8993175547277','340110','CTN'),('8993175541213','340111','PCS'),('8993175541220','340111','BOX'),('8993175541237','340111','CTN'),('8993175537346','340113','PCS'),('8993175537353','340113','CTN'),('8993175547314','340200','PCS'),('8993175547321','340200','BOX'),('8993175547338','340200','CTN'),('8993175547314','340201','PCS'),('8993175547321','340201','BOX'),('8993175547338','340201','CTN'),('8993175547314','340202','PCS'),('8993175547321','340202','BOX'),('8993175547338','340202','CTN'),('8993175547284','340300','PCS'),('8993175547291','340300','BOX'),('8993175547307','340300','CTN'),('8993175542241','340301','PCS'),('8993175546546','340301','BOX'),('8993175542258','340301','CTN'),('8993175547284','340302','PCS'),('8993175547291','340302','BOX'),('8993175547307','340302','CTN'),('8993175542241','340303','PCS'),('8993175546546','340303','BOX'),('8993175542258','340303','CTN'),('8993175547284','340304','PCS'),('8993175547291','340304','BOX'),('8993175547307','340304','CTN'),('8993175555173','340400','PCS'),('8993175555173','340400','BOX'),('8993175555180','340400','CTN'),('8993175567466','340401','PCS'),('8993175567466','340401','BOX'),('8993175567473','340401','CTN'),('8993175550260','340701','PCS'),('8993175550383','340701','BOX'),('8993175550277','340701','CTN'),('8993175552493','340702','PCS'),('8993175552509','340702','BOX'),('8993175552516','340702','CTN'),('8993175552523','340703','PCS'),('8993175552530','340703','BOX'),('8993175552547','340703','CTN'),('8993175550260','340704','PCS'),('8993175550383','340704','BOX'),('8993175550277','340704','CTN'),('8993175548069','340705','BOX'),('8993175549882','340705','CTN'),('8993175550260','340706','PCS'),('8993175550383','340706','BOX'),('8993175550277','340706','CTN'),('8993175559317','340802','BOX'),('8993175559324','340802','CTN'),('8993175551588','340900','PCS'),('8993175552349','340900','BOX'),('8993175556736','340904','PCS'),('8993175556743','340904','BOX'),('8993175556750','340904','CTN'),('8993175551588','340905','PCS'),('8993175552349','340905','BOX'),('8993175551595','340905','CTN'),('8993175560627','340906','PCS'),('8993175560641','340906','BOX'),('8993175560634','340906','CTN'),('8993175556736','340907','PCS'),('8993175556743','340907','BOX'),('8993175556750','340907','CTN'),('8993175562010','340910','PCS'),('8993175562010','340910','BOX'),('8993175562027','340910','CTN'),('8993175564380','340911','PCS'),('8993175564380','340911','BOX'),('8993175564397','340911','CTN'),('8993175567312','340912','PCS'),('8993175567329','340912','BOX'),('8993175567336','340912','CTN'),('8993175564915','340913','PCS'),('8993175564922','340913','CTN'),('8993175537872','342000','PCS'),('8993175552066','342000','BOX'),('8993175537889','342000','CTN'),('8993175532419','342002','PCS'),('8993175532426','342002','BOX'),('8993175532433','342002','CTN'),('8993175532419','342003','PCS'),('8993175532426','342003','BOX'),('8993175532433','342003','CTN'),('8993175563543','342004','BOX'),('8993175563550','342004','CTN'),('8993175563864','342005','BOX'),('8993175563871','342005','CTN'),('8993175538633','342100','PCS'),('8993175552073','342100','BOX'),('8993175538640','342100','CTN'),('8993175539456','342102','PCS'),('8993175539463','342102','BOX'),('8993175539470','342102','CTN'),('8993175539456','342103','PCS'),('8993175539463','342103','BOX'),('8993175539470','342103','CTN'),('8993175563512','342104','BOX'),('8993175563529','342104','CTN'),('8993175551397','342105','BOX'),('8993175551403','342105','CTN'),('8993175538572','342208','PCS'),('8993175538589','342208','CTN'),('8993175542241','342231','PCS'),('8993175546546','342231','BOX'),('8993175542258','342231','CTN'),('8993175546775','342242','PCS'),('8993175546782','342242','BOX'),('8993175546799','342242','CTN'),('8993175546836','342243','PCS'),('8993175546843','342243','BOX'),('8993175546850','342243','CTN'),('8993175551618','342250','BOX'),('8993175551625','342250','CTN'),('8993175562041','342900','PCS'),('8993175562041','342900','BOX'),('8993175562058','342900','CTN'),('8993175564007','342901','BOX'),('8993175564014','342901','CTN'),('8993175540780','343001','PCS'),('8993175540797','343001','BOX'),('8993175540803','343001','CTN'),('8993175553582','343004','PCS'),('8993175540780','343004','BOX'),('8993175553599','343004','CTN'),('8993175552608','343106','PCS'),('8993175552615','343106','BOX'),('8993175552622','343106','CTN'),('8993175550970','343107','PCS'),('8993175540780','343107','BOX'),('8993175550987','343107','CTN'),('8993175540780','343108','PCS'),('8993175540797','343108','BOX'),('8993175540803','343108','CTN'),('8993175540780','343109','PCS'),('8993175540797','343109','BOX'),('8993175540803','343109','CTN'),('8993175559331','343110','BOX'),('8993175559348','343110','CTN'),('8993175563116','343112','PCS'),('8993175563123','343112','BOX'),('8993175563130','343112','CTN'),('8993175563260','343113','PCS'),('8993175563277','343113','BOX'),('8993175563284','343113','CTN'),('8993175564199','343114','PCS'),('8993175564205','343114','BOX'),('8993175564212','343114','CTN'),('8993175563413','343116','PCS'),('8993175563420','343116','BOX'),('8993175563437','343116','CTN'),('8993175569248','343117','BOX'),('8993175569255','343117','CTN'),('8993175569057','343118','BOX'),('8993175569064','343118','CTN'),('8993175571036','343121','BOX'),('8993175571050','343121','CTN'),('8993175563413','343122','PCS'),('8993175563420','343122','BOX'),('8993175563437','343122','CTN'),('8993175540803','343123','PCS'),('8993175540797','343123','BOX'),('8993175540803','343123','CTN'),('8993175539845','343901','PCS'),('8993175538947','343901','BOX'),('8993175538954','343901','CTN'),('8993175548328','343902','PCS'),('8993175548335','343902','BOX'),('8993175548342','343902','CTN'),('8993175552608','343903','PCS'),('8993175552615','343903','BOX'),('8993175552622','343903','CTN'),('8993175550956','343905','PCS'),('8993175540780','343905','BOX'),('8993175550963','343905','CTN'),('8993175561983','343907','PCS'),('8993175561990','343907','BOX'),('8993175562003','343907','CTN'),('8993175562164','343908','PCS'),('8993175562065','343908','BOX'),('8993175562072','343908','CTN'),('8993175563086','343909','PCS'),('8993175563109','343909','CTN'),('8993175564328','343910','PCS'),('8993175540780','343910','BOX'),('8993175564335','343910','CTN'),('8993175564342','343911','PCS'),('8993175564359','343911','BOX'),('8993175564366','343911','CTN'),('8993175564229','343912','PCS'),('8993175564236','343912','BOX'),('8993175564243','343912','CTN'),('8993175569675','343918','PCS'),('8993175569682','343918','BOX'),('8993175569699','343918','CTN'),('8993175569675','343919','PCS'),('8993175569682','343919','BOX'),('8993175569699','343919','CTN'),('8993175538824','344000','PCS'),('8993175549622','344000','BOX'),('8993175538831','344000','CTN'),('8993175538909','344001','PCS'),('8993175549646','344001','BOX'),('8993175538916','344001','CTN'),('8993175538862','344002','PCS'),('8993175549639','344002','BOX'),('8993175538879','344002','CTN'),('8993175532297','344003','PCS'),('8993175532303','344003','BOX'),('8993175532327','344003','CTN'),('8993175538824','344005','PCS'),('8993175549622','344005','BOX'),('8993175538831','344005','CTN'),('8993175538909','344006','PCS'),('8993175549646','344006','BOX'),('8993175538916','344006','CTN'),('8993175538862','344007','PCS'),('8993175549639','344007','BOX'),('8993175538879','344007','CTN'),('8993175532297','344011','PCS'),('8993175532303','344011','BOX'),('8993175532327','344011','CTN'),('8993175532297','344012','PCS'),('8993175554091','344012','BOX'),('8993175554107','344012','CTN'),('8993175558617','344013','PCS'),('8993175558624','344013','BOX'),('8993175558631','344013','CTN'),('8993175557771','344015','BOX'),('8993175552769','344015','CTN'),('8993175531702','344016','PCS'),('8993175566438','344016','BOX'),('8993175566445','344016','CTN'),('8993175550352','344100','PCS'),('8993175550369','344100','BOX'),('8993175550376','344100','CTN'),('8993175550352','344101','PCS'),('8993175550369','344101','BOX'),('8993175550376','344101','CTN'),('8993175550352','344102','PCS'),('8993175554114','344102','BOX'),('8993175554121','344102','CTN'),('8993175555869','344103','PCS'),('8993175555876','344103','BOX'),('8993175555883','344103','CTN'),('8993175558648','344104','PCS'),('8993175558655','344104','BOX'),('8993175558662','344104','CTN'),('8993175556323','344106','BOX'),('8993175556330','344106','CTN'),('8993175531696','344107','PCS'),('8993175566452','344107','BOX'),('8993175566469','344107','CTN'),('8993175568623','344400','BOX'),('8993175568630','344400','CTN'),('8993175568647','344401','BOX'),('8993175568654','344401','CTN'),('8993175558679','344900','PCS'),('8993175558686','344900','BOX'),('8993175558693','344900','CTN'),('8993175558488','344901','BOX'),('8993175558495','344901','CTN'),('8993175561877','344902','PCS'),('8993175561877','344902','BOX'),('8993175561884','344902','CTN'),('8993175561891','344903','PCS'),('8993175561907','344903','BOX'),('8993175561914','344903','CTN'),('8993175557795','344905','BOX'),('8993175557801','344905','CTN'),('8993175531719','344906','PCS'),('8993175566544','344906','BOX'),('8993175566551','344906','CTN'),('8993175568364','344907','PCS'),('8993175568371','344907','BOX'),('8993175568388','344907','CTN'),('8993175564700','346100','PCS'),('8993175568395','346100','BOX'),('8993175568401','346100','CTN'),('8993175568074','346901','PCS'),('8993175568081','346901','BOX'),('8993175568098','346901','CTN'),('8993175555029','347900','PCS'),('8993175555975','347900','BOX'),('8993175555982','347900','CTN'),('8993175555043','347901','PCS'),('8993175556712','347901','BOX'),('8993175556729','347901','CTN'),('8993175557641','347902','BOX'),('8993175557658','347902','CTN'),('8993175555951','347903','BOX'),('8993175555968','347903','CTN'),('8993175556651','347904','PCS'),('8993175557641','347904','BOX'),('8993175557658','347904','CTN'),('8993175554619','347905','PCS'),('8993175555937','347905','BOX'),('8993175555944','347905','CTN'),('8993175554633','347906','PCS'),('8993175555951','347906','BOX'),('8993175555968','347906','CTN'),('8993175556712','347907','BOX'),('8993175556729','347907','CTN'),('8993175555975','347908','BOX'),('8993175555982','347908','CTN'),('8993175555937','347909','BOX'),('8993175555944','347909','CTN')),
mm as (select b,c,case when bool_or(u='BOX') and bool_or(u='PCS') then 'BOX' else max(u) end u from m group by b,c),
act as (select mm.* from mm join test.skus s on s.code=mm.c),
g as (select b, array_agg(distinct c order by c) codes, array_agg(distinct u) us from act group by b),
ok as (select g.b, g.codes, g.us[1] u from g where cardinality(g.us) = 1),
ins as (
  insert into test.barcodes (barcode, code, uom, alts)
  select ok.b, ok.codes[1], ok.u, case when cardinality(ok.codes) > 1 then ok.codes else '{}'::text[] end from ok
  where not exists (select 1 from test.barcodes z where z.barcode = ok.b)
  returning 1),
upd as (
  update test.barcodes z set alts = ok.codes, updated_at = now()
  from ok where z.barcode = ok.b and cardinality(ok.codes) > 1 and z.code = any(ok.codes) and z.alts is distinct from ok.codes
  returning 1)
select (select count(*) from ins) inserted, (select count(*) from upd) alts_set;

-- 2) pcs per carton / per box for SKUs that had none (spec packing + SAP description, same pattern as sibling SKUs)
update test.skus s set per = v.per, per_box = coalesce(s.per_box, v.pb), updated_at = now()
from (values ('340702',200,20),('340705',216,18),('340706',60,10),('340900',60,10),('340904',60,10),('321247',120,20),('321279',60,10),('324124',60,10),('340001',60,10),('340002',60,10),('340021',60,10),('340025',60,10),('340028',192,8),('340032',144,12),('340104',60,10),('340111',144,12),('340200',60,10),('340201',60,10),('340300',60,10),('340301',60,10),('340302',60,10),('340701',60,10),('342002',120,20),('342100',60,10),('342102',120,20),('344000',36,6),('344001',36,6),('344002',36,6),('344005',36,6),('344007',36,6),('344100',200,20),('344901',200,20),('344902',600,20),('343121',96,4),('343001',240,8),('343901',240,8),('343110',96,8),('343907',80,10),('320457',24,null),('320526',30,null),('321286',120,20),('324149',24,null),('325701',96,12),('331010',120,20),('340005',216,18),('340006',216,18),('340012',60,10),('340013',60,10),('340024',24,null),('340029',96,4),('340700',216,18),('342001',60,10),('342101',60,10),('343002',30,null),('343102',30,null),('340902',12,null),('347900',48,6),('347901',48,6),('347903',48,6),('347904',48,6),('347906',48,6),('347907',48,6),('347908',48,6),('347909',48,6),('368004',60,12),('368005',60,12),('368013',20,null),('368014',20,null),('368019',14,null),('368022',14,null),('368024',60,12),('368030',20,null),('368031',60,12),('368032',60,12)) v(code, per, pb)
where s.code = v.code and s.per is null;

-- ===== 028_branch_create.sql
-- v2.22: the superadmin creates a warehouse (name + plant code + login) and its first accounts in one go.
-- Accounts are made by wh_person_save, so the same rules apply (username format, unique, temporary 6-digit PIN).

create or replace function test.admin_branch_create(p_token text, p_name text, p_plant text, p_login_mode text default 'people',
                                                      p_lsh boolean default false, p_people jsonb default '[]'::jsonb)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare nm text := regexp_replace(trim(coalesce(p_name, '')), '\s+', ' ', 'g'); pl text := trim(coalesce(p_plant, ''));
        mx int; x jsonb; r jsonb; out jsonb := '[]'::jsonb; rl text;
begin
  perform test_private.need_super(p_token);
  if nm = '' then raise exception 'Enter the warehouse name'; end if;
  if pl !~ '^[0-9]{4}$' then raise exception 'Plant code: 4 digits, as in SAP (e.g. 1516)'; end if;
  if exists (select 1 from test.branches where lower(name) = lower(nm)) then raise exception 'There is already a warehouse called %', nm; end if;
  if exists (select 1 from test.branches where pl = any (plants)) then
    raise exception 'Plant % already belongs to %', pl, (select name from test.branches where pl = any (plants) limit 1);
  end if;
  if coalesce(p_login_mode, 'people') not in ('plant', 'people') then raise exception 'Unknown login mode'; end if;
  if coalesce(p_lsh, false) and coalesce(p_login_mode, 'people') <> 'people' then raise exception 'Stock (LSH) needs Username and PIN login'; end if;

  select coalesce(max(sort), 0) + 1 into mx from test.branches;
  insert into test.branches (name, active, sort, pin, plants, login_mode, lsh_enabled, lsh_start)
  values (nm, true, mx, test_private.new_pin(), array[pl], coalesce(p_login_mode, 'people'), coalesce(p_lsh, false),
          case when coalesce(p_lsh, false) then (now() at time zone 'Asia/Kuala_Lumpur')::date end);

  for x in select * from jsonb_array_elements(coalesce(p_people, '[]'::jsonb)) loop
    rl := x ->> 'role';
    if rl not in ('lo', 'admin', 'sup', 'om') then raise exception 'Unknown role %', rl; end if;
    r := test.wh_person_save(p_token, nm, null, x ->> 'name', x ->> 'username', array[rl], true, null);
    out := out || jsonb_build_array(r);
  end loop;
  return jsonb_build_object('branch', nm, 'plant', pl, 'loginMode', coalesce(p_login_mode, 'people'), 'people', out);
end $$;

revoke execute on function test.admin_branch_create(text, text, text, text, boolean, jsonb) from public;
grant execute on function test.admin_branch_create(text, text, text, text, boolean, jsonb) to anon, authenticated;

-- ===== 029_plant_login_flag.sql
-- v2.23: the login page shows "NDD still on the plant code" only while some warehouse still logs in that way.
create or replace function test.public_config()
returns jsonb language sql stable security definer set search_path = '' as $$
  select jsonb_build_object(
    'title', test_private.setting('title'),
    'branches', coalesce((select jsonb_agg(b.name order by b.sort, b.name) from test.branches b where b.active), '[]'::jsonb),
    'take', (select test_private.take_json(t) from test.stock_takes t where t.id = test_private.cur_take()),
    'photoMin', test_private.setting('photo_min'), 'photoMax', test_private.setting('photo_max'),
    'photoRoles', test_private.setting('photo_roles'),
    'ownerReady', exists (select 1 from test_private.secrets where key = 'owner_hash'),
    'financeReady', exists (select 1 from test_private.secrets where key = 'finance_hash'),
    'plantLogin', exists (select 1 from test.branches where active and login_mode = 'plant'))
$$;

-- the app is now called MY Warehouse (title kept if an admin had set their own)
update test.settings set value = '"MY Warehouse"' where key = 'title' and value #>> '{}' in ('My Warehouse', 'NDD Stock Count', '');

-- ===== 030_public_jobs.sql
-- v2.24: the first page asks "what are you working on?" and shows each job's status for the warehouse this device
-- last logged in to. Read only, no login: only what the job tiles show (no quantities, no names).
create or replace function test.public_jobs(p_branch text)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare b test.branches; d test.stock_takes; m test.stock_takes; td date := test_private.today();
begin
  select * into b from test.branches where name = p_branch and active;
  if b.name is null then return null; end if;
  select * into d from test.stock_takes where kind = 'daily' and branch = p_branch and count_date = td;
  m := test_private.cur();
  return jsonb_build_object(
    'branch', b.name,
    'daily', case when d.id is null then jsonb_build_object('status', 'none', 'wait', test_private.daily_wait(p_branch, td))
      else jsonb_build_object('status', d.status, 'skus', coalesce(array_length(d.skus, 1), 0),
        'countTo', coalesce(to_char(d.due_to, 'HH24:MI'), to_char(b.count_to, 'HH24:MI')),
        'counted', (select count(distinct e.value ->> 'code') from test.count_sessions s
                    cross join lateral jsonb_each(coalesce(s.data -> 'lines', '{}'::jsonb)) e
                    where s.take_id = d.id and s.branch = p_branch and test_private.line_has_qty(e.value)),
        'submitted', exists (select 1 from test.count_sessions s where s.take_id = d.id and s.branch = p_branch and s.status = 'submitted')) end,
    'monthly', case when m.id is null or m.kind is distinct from 'monthly' then jsonb_build_object('status', 'none')
      else jsonb_build_object('status', m.status, 'name', m.name) end,
    'lsh', jsonb_build_object('enabled', b.lsh_enabled, 'cutoff', to_char(b.lsh_cutoff, 'HH24:MI'),
      'closed', exists (select 1 from test.lsh_days x where x.branch = p_branch and x.day = td and x.status = 'closed')));
end $$;
revoke execute on function test.public_jobs(text) from public;
grant execute on function test.public_jobs(text) to anon, authenticated;

-- ===== 031_lsh_sales_gio_batch.sql
-- 031: LSH by batch, SAP sales report, GIO (one lorry trip), itinerary result, returns, aging.
-- * Every movement carries a batch = expiry month (YYYY-MM, '' when unknown). Stock in is entered with its batch,
--   stock out is taken FEFO (earliest expiry first) unless a batch is chosen. Daily counts move stock between
--   batches when the shelf shows a different split (type batch_fix), so the batches follow what is really there.
-- * The LO (or HQ) uploads SAP's sales report: invoices (ZBE1) wait for routing, credit notes (ZBE4) wait to be received.
-- * A GIO groups invoices for one lorry trip. Its pick list is planned FEFO per SKU and can be changed per line or
--   per invoice before printing (a store asking for a newer batch). Picking moves good stock to staging, loading
--   takes the trip out, the itinerary result brings failed deliveries back to staging.

------------------------------------------------------------------ schema
alter table test.lsh_moves add column if not exists batch text not null default '';
alter table test.lsh_moves add column if not exists gio_id uuid;
alter table test.lsh_moves drop constraint if exists lsh_moves_type_check;
alter table test.lsh_moves add constraint lsh_moves_type_check check (type in ('receive', 'invoice', 'load', 'fail_back', 'reversal', 'redeliver', 'return',
  'to_bs', 'transfer_out', 'correction', 'reset', 'batch_fix'));
create index if not exists lsh_moves_branch_code_batch on test.lsh_moves (branch, code, batch);
create index if not exists lsh_moves_gio on test.lsh_moves (gio_id);

alter table test.lsh_recon add column if not exists expected numeric not null default 0;  -- invoiced in SAP, not picked yet (pcs)
alter table test.lsh_recon drop constraint if exists lsh_recon_reason_check;
alter table test.lsh_recon add constraint lsh_recon_reason_check check (reason in ('sap', 'lsh_error', 'not_recorded', 'physical', 'invoiced'));

create table if not exists test.lsh_invoices (
  branch text not null references test.branches(name) on update cascade on delete cascade,
  doc_no text not null,                         -- SAP billing number
  bill_type text not null default '',           -- ZBE1 sale, ZBE4 credit note (return)
  kind text not null check (kind in ('sale', 'return')),
  status text not null default 'waiting' check (status in ('waiting', 'gio', 'picked', 'loaded', 'delivered', 'failed', 'partial', 'cancelled', 'expected', 'received')),
  cust_code text not null default '', cust_name text not null default '', ship_to text not null default '', channel text not null default '',
  delivery_no text not null default '', so_no text not null default '', cust_ref text not null default '', salesman text not null default '',
  reason text not null default '', posting_date date,
  gio_id uuid,
  uploaded_at timestamptz not null default now(), uploaded_by text not null default '',
  result_note text,
  primary key (branch, doc_no)
);
create index if not exists lsh_invoices_status on test.lsh_invoices (branch, status);

create table if not exists test.lsh_invoice_lines (
  branch text not null, doc_no text not null,
  code text not null,
  qty numeric not null,                          -- pcs, always positive (a credit note's minus is in kind = return)
  uom text not null default '', uom_qty numeric, sloc text not null default '',
  primary key (branch, doc_no, code),
  foreign key (branch, doc_no) references test.lsh_invoices (branch, doc_no) on update cascade on delete cascade
);

create table if not exists test.lsh_gios (
  id uuid primary key default gen_random_uuid(),
  branch text not null references test.branches(name) on update cascade on delete cascade,
  doc_no text not null unique,                   -- SA/03122026/001, the same number on the GIO and the IR
  day date not null,
  vehicle text not null default '', lorry_type text not null default '', driver text not null default '', helper text not null default '',
  status text not null default 'draft' check (status in ('draft', 'picked', 'loaded', 'back', 'cancelled')),
  printed_at timestamptz, picked_at timestamptz, loaded_at timestamptz, back_at timestamptz,
  km_start numeric, km_end numeric,
  created_by text not null default '', created_at timestamptz not null default now()
);
create index if not exists lsh_gios_branch_day on test.lsh_gios (branch, day);

-- batch choices made on the preview: for one SKU, the whole line (for_doc '') or one invoice's quantity
create table if not exists test.lsh_gio_choice (
  gio_id uuid not null references test.lsh_gios(id) on delete cascade,
  code text not null, for_doc text not null default '', batch text not null, reason text not null,
  by_name text not null default '', at timestamptz not null default now(),
  primary key (gio_id, code, for_doc)
);

-- the pick list as printed: SKU, batch, quantity (pcs); for_doc set when the line is for one invoice only
create table if not exists test.lsh_gio_lines (
  gio_id uuid not null references test.lsh_gios(id) on delete cascade,
  code text not null, batch text not null default '', for_doc text not null default '', qty numeric not null,
  reason text not null default '', short numeric not null default 0,   -- short: not enough stock in that batch when planned
  primary key (gio_id, code, batch, for_doc)
);

do $$ declare t text; begin
  foreach t in array array['lsh_invoices', 'lsh_invoice_lines', 'lsh_gios', 'lsh_gio_choice', 'lsh_gio_lines'] loop
    execute format('alter table test.%I enable row level security', t);
    execute format('revoke all on test.%I from anon, authenticated', t);
  end loop;
end $$;

------------------------------------------------------------------ batch helpers
create or replace function test_private.batch_key(b text)
returns text language sql immutable set search_path = '' as $$
  -- FEFO order: known expiry months first, earliest first; unknown batches last
  select case when coalesce(b, '') ~ '^\d{4}-\d{2}' then left(b, 7) else '9999-99' end
$$;

create or replace function test_private.months_left(b text, d date)
returns int language sql immutable set search_path = '' as $$
  select case when coalesce(b, '') ~ '^\d{4}-\d{2}' then
    (substr(b, 1, 4)::int - extract(year from d)::int) * 12 + substr(b, 6, 2)::int - extract(month from d)::int end
$$;

-- balance per SKU, batch and area at a moment (ok rows only)
create or replace function test_private.lsh_bal_b(p_branch text, p_at timestamptz)
returns table (code text, batch text, area text, qty numeric) language sql stable set search_path = '' as $$
  select code, batch, area, sum(q) from (
    select code, batch, to_area as area, qty as q from test.lsh_moves where branch = p_branch and status = 'ok' and happened_at <= p_at and to_area in ('gs', 'stg', 'bs')
    union all
    select code, batch, from_area, -qty from test.lsh_moves where branch = p_branch and status = 'ok' and happened_at <= p_at and from_area in ('gs', 'stg', 'bs')
  ) x group by code, batch, area having sum(q) <> 0
$$;

-- good stock promised to GIOs that are not picked yet, per SKU and batch
create or replace function test_private.lsh_reserved(p_branch text, p_skip uuid)
returns table (code text, batch text, qty numeric) language sql stable set search_path = '' as $$
  select l.code, l.batch, sum(l.qty) from test.lsh_gio_lines l join test.lsh_gios g on g.id = l.gio_id
  where g.branch = p_branch and g.status = 'draft' and g.id is distinct from p_skip group by l.code, l.batch
$$;

-- take p_qty of a SKU out of an area, FEFO, from what is free (not promised to other GIOs when p_free).
-- Whatever no batch covers comes back with batch '' (unknown) so a movement is never refused for want of a batch.
create or replace function test_private.fefo(p_branch text, p_code text, p_area text, p_qty numeric, p_free boolean default true, p_skip uuid default null)
returns table (batch text, qty numeric) language plpgsql stable set search_path = '' as $$
declare r record; left_q numeric := p_qty; take numeric;
begin
  for r in
    select b.batch, b.qty - case when p_free and p_area = 'gs' then coalesce((select x.qty from test_private.lsh_reserved(p_branch, p_skip) x where x.code = p_code and x.batch = b.batch), 0) else 0 end as free
    from test_private.lsh_bal_b(p_branch, test_private.mw_now() + interval '1 second') b
    where b.code = p_code and b.area = p_area and b.qty > 0
    order by test_private.batch_key(b.batch), b.batch
  loop
    exit when left_q <= 0;
    if r.free <= 0 then continue; end if;
    take := least(r.free, left_q);
    batch := r.batch; qty := take; return next;
    left_q := left_q - take;
  end loop;
  if left_q > 0 then batch := ''; qty := left_q; return next; end if;
end $$;

-- staging per invoice, SKU and batch: what waits to be loaded and what came back
create or replace function test_private.lsh_stg_b(p_branch text)
returns table (doc_no text, code text, batch text, waiting numeric, failed numeric, out_q numeric) language sql stable set search_path = '' as $$
  select doc_no, code, batch,
    sum(case when type = 'invoice' then qty when type = 'load' then -qty else 0 end),
    sum(case when type = 'fail_back' then qty when type in ('reversal', 'redeliver') then -qty else 0 end),
    sum(case when type = 'load' then qty when type = 'fail_back' then -qty when type = 'redeliver' then qty else 0 end)
  from test.lsh_moves where branch = p_branch and status = 'ok' and type in ('invoice', 'load', 'fail_back', 'reversal', 'redeliver')
  group by doc_no, code, batch
$$;

-- GIO / IR number: branch prefix / DDMMYYYY / running number of the day
create or replace function test_private.gio_prefix(p_branch text)
returns text language sql immutable set search_path = '' as $$
  select case upper(regexp_replace(p_branch, '^NDD\s+', '', 'i'))
    when 'SHAH ALAM' then 'SA' when 'SEMENYIH' then 'SEM' when 'MELAKA' then 'ME' when 'PERAK' then 'PER' when 'PENANG' then 'PEN'
    when 'JOHOR' then 'JOH' when 'SABAH' then 'KK' when 'KENINGAU' then 'KEN' when 'KELANTAN' then 'KEL' when 'TERENGGANU' then 'TE'
    when 'KUCHING' then 'KU' when 'MIRI' then 'MI' when 'SIBU' then 'SI'
    else left(upper(regexp_replace(regexp_replace(p_branch, '^NDD\s+', '', 'i'), '[^A-Za-z]', '', 'g')), 3) end
$$;

------------------------------------------------------------------ recording with batches
-- Same as 023, plus a batch per line. In: the batch is required (expiry month). Out of good or bad stock: the given
-- batch, or FEFO when none is given. Failed delivery, reversal and redelivery follow the batches of that invoice.
-- p: {type, doc, ref, reason, note, happenedAt, lines: [{code, qty, area, batch}]}
create or replace function test.lsh_add(p_token text, p jsonb)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare me test.people := test_private.need_person(p_token, array['lo', 'om']); b test.branches; e uuid := gen_random_uuid();
        ty text := p ->> 'type'; doc text := trim(coalesce(p ->> 'doc', '')); ref text := trim(coalesce(p ->> 'ref', ''));
        rsn text := nullif(trim(coalesce(p ->> 'reason', '')), ''); nt text := nullif(trim(coalesce(p ->> 'note', '')), '');
        d date; hat timestamptz := test_private.mw_now(); l jsonb; fa text; ta text; q numeric; c text; bt text; avail numeric; dev uuid; warn jsonb := '[]'::jsonb; nb numeric;
        r record; rest numeric; inv test.lsh_invoices;
begin
  b := test_private.lsh_branch_ok(me.branch);
  d := test_private.lsh_day(me.branch);
  select device_id into dev from test.tokens where token = p_token;
  if ty not in ('receive', 'invoice', 'fail_back', 'reversal', 'redeliver', 'return', 'to_bs', 'transfer_out') then raise exception 'Unknown movement'; end if;
  if ty = 'to_bs' then
    if doc = '' and nt is null then raise exception 'Enter a reference or a note'; end if;
  elsif doc = '' then raise exception 'Enter the document number'; end if;
  if ty = 'fail_back' and (rsn is null or rsn not in ('outlet_closed', 'refused', 'wrong_item', 'no_time', 'other')) then raise exception 'Pick why it came back'; end if;
  if ty = 'reversal' and ref = '' then raise exception 'Enter the SAP reversal number'; end if;
  if jsonb_array_length(coalesce(p -> 'lines', '[]'::jsonb)) = 0 then raise exception 'Add at least one SKU'; end if;
  if p ->> 'happenedAt' is not null and d = test_private.today() then
    hat := least(test_private.mw_now(), greatest((p ->> 'happenedAt')::timestamptz, (d::timestamp at time zone 'Asia/Kuala_Lumpur')));
  end if;
  for l in select * from jsonb_array_elements(p -> 'lines') loop
    c := trim(coalesce(l ->> 'code', '')); q := (l ->> 'qty')::numeric; bt := test_private.month_of(trim(coalesce(l ->> 'batch', '')));
    if not exists (select 1 from test.skus where code = c) then raise exception 'Unknown SKU %', c; end if;
    if q is null or q <= 0 then raise exception 'Quantity must be more than 0 (%)', c; end if;
    if ty in ('receive', 'return') and bt !~ '^\d{4}-\d{2}$' then raise exception 'Pick the expiry month (batch) for %', c; end if;
    fa := case ty when 'receive' then 'in' when 'return' then 'in' when 'invoice' then 'gs' when 'to_bs' then 'gs' when 'transfer_out' then 'gs'
                  when 'fail_back' then 'out' else 'stg' end;
    ta := case ty when 'receive' then case when l ->> 'area' = 'bs' then 'bs' else 'gs' end
                  when 'return' then case when l ->> 'area' = 'gs' then 'gs' else 'bs' end
                  when 'invoice' then 'stg' when 'to_bs' then 'bs' when 'transfer_out' then 'out'
                  when 'fail_back' then 'stg' when 'reversal' then 'gs' else 'out' end;
    if ty = 'fail_back' then
      select coalesce(sum(out_q), 0) into avail from test_private.lsh_stg_b(me.branch) s where s.doc_no = doc and s.code = c;
      if q > avail then raise exception 'Only % pcs of % went out on this invoice', avail, c; end if;
      rest := q;
      for r in select s.batch, s.out_q from test_private.lsh_stg_b(me.branch) s where s.doc_no = doc and s.code = c and s.out_q > 0 order by test_private.batch_key(s.batch) desc loop
        exit when rest <= 0;
        insert into test.lsh_moves (entry_id, branch, day, type, code, batch, qty, from_area, to_area, doc_no, ref_no, reason, note, by_person, by_name, device_id, happened_at)
        values (e, me.branch, d, ty, c, r.batch, least(rest, r.out_q), fa, ta, doc, ref, rsn, nt, me.id, me.name, dev, hat);
        rest := rest - least(rest, r.out_q);
      end loop;
    elsif ty in ('reversal', 'redeliver') then
      select coalesce(sum(failed), 0) into avail from test_private.lsh_stg_b(me.branch) s where s.doc_no = doc and s.code = c;
      if q > avail then raise exception 'Only % pcs of % are waiting on this invoice', avail, c; end if;
      rest := q;
      for r in select s.batch, s.failed from test_private.lsh_stg_b(me.branch) s where s.doc_no = doc and s.code = c and s.failed > 0 order by test_private.batch_key(s.batch) loop
        exit when rest <= 0;
        insert into test.lsh_moves (entry_id, branch, day, type, code, batch, qty, from_area, to_area, doc_no, ref_no, reason, note, by_person, by_name, device_id, happened_at)
        values (e, me.branch, d, ty, c, r.batch, least(rest, r.failed), fa, ta, doc, ref, rsn, nt, me.id, me.name, dev, hat);
        rest := rest - least(rest, r.failed);
      end loop;
    elsif fa in ('gs', 'bs') and bt = '' then
      -- out of stock without a batch: FEFO
      for r in select * from test_private.fefo(me.branch, c, fa, q, false) loop
        insert into test.lsh_moves (entry_id, branch, day, type, code, batch, qty, from_area, to_area, doc_no, ref_no, reason, note, by_person, by_name, device_id, happened_at)
        values (e, me.branch, d, ty, c, r.batch, r.qty, fa, ta, doc, ref, rsn, nt, me.id, me.name, dev, hat);
      end loop;
    else
      insert into test.lsh_moves (entry_id, branch, day, type, code, batch, qty, from_area, to_area, doc_no, ref_no, reason, note, by_person, by_name, device_id, happened_at)
      values (e, me.branch, d, ty, c, bt, q, fa, ta, doc, ref, rsn, nt, me.id, me.name, dev, hat);
    end if;
    if fa in ('gs', 'bs') then
      select coalesce(sum(qty), 0) into nb from test_private.lsh_bal(me.branch, test_private.mw_now() + interval '1 second') x where x.code = c and x.area = fa;
      if nb < 0 then warn := warn || jsonb_build_object('code', c, 'area', fa, 'qty', nb); end if;
    end if;
  end loop;
  -- a credit note from the sales report is received; a manual invoice entry marks that invoice picked
  if ty = 'return' then update test.lsh_invoices set status = 'received' where branch = me.branch and doc_no = doc and kind = 'return' and status = 'expected'; end if;
  if ty = 'invoice' then update test.lsh_invoices set status = 'picked' where branch = me.branch and doc_no = doc and kind = 'sale' and status in ('waiting', 'gio'); end if;
  return jsonb_build_object('ok', true, 'entry', e, 'day', d, 'negative', warn);
end $$;

-- loading by invoice (manual staging screen): per batch
create or replace function test.lsh_load(p_token text, p_docs text[], p_qty jsonb default null)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare me test.people := test_private.need_person(p_token, array['lo', 'om']); e uuid := gen_random_uuid(); d date; r record; q numeric; n int := 0; dev uuid; want jsonb := '{}'::jsonb; k text; w numeric;
begin
  perform test_private.lsh_branch_ok(me.branch);
  d := test_private.lsh_day(me.branch);
  select device_id into dev from test.tokens where token = p_token;
  for r in select * from test_private.lsh_stg_b(me.branch) s where s.doc_no = any (p_docs) and s.waiting > 0 order by s.doc_no, s.code, test_private.batch_key(s.batch) loop
    k := r.doc_no || '|' || r.code;
    if not (want ? k) then
      w := coalesce((p_qty -> r.doc_no ->> r.code)::numeric, (select sum(waiting) from test_private.lsh_stg_b(me.branch) x where x.doc_no = r.doc_no and x.code = r.code));
      if w > (select sum(waiting) from test_private.lsh_stg_b(me.branch) x where x.doc_no = r.doc_no and x.code = r.code) then raise exception 'Only % pcs of % wait on invoice %', r.waiting, r.code, r.doc_no; end if;
      want := want || jsonb_build_object(k, w);
    end if;
    q := least(r.waiting, (want ->> k)::numeric);
    if q > 0 then
      insert into test.lsh_moves (entry_id, branch, day, type, code, batch, qty, from_area, to_area, doc_no, by_person, by_name, device_id, happened_at)
      values (e, me.branch, d, 'load', r.code, r.batch, q, 'stg', 'out', r.doc_no, me.id, me.name, dev, test_private.mw_now());
      want := want || jsonb_build_object(k, (want ->> k)::numeric - q);
      n := n + 1;
    end if;
  end loop;
  if n = 0 then raise exception 'Nothing waits to be loaded on these invoices'; end if;
  update test.lsh_invoices set status = 'loaded' where branch = me.branch and doc_no = any (p_docs) and kind = 'sale' and status in ('waiting', 'gio', 'picked');
  return jsonb_build_object('ok', true, 'entry', e, 'lines', n);
end $$;

-- corrections may name a batch (optional)
create or replace function test.lsh_correct(p_token text, p jsonb)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare me test.people := test_private.need_person(p_token, array['lo', 'om', 'sup', 'admin']); e uuid := gen_random_uuid(); d date; l jsonb; q numeric; a text; c text; dev uuid;
        rsn text := nullif(trim(coalesce(p ->> 'reason', '')), ''); fx uuid := nullif(p ->> 'fixes', '')::uuid;
begin
  perform test_private.lsh_branch_ok(me.branch);
  if rsn is null then raise exception 'Say why it needs correcting'; end if;
  if jsonb_array_length(coalesce(p -> 'lines', '[]'::jsonb)) = 0 then raise exception 'Add at least one line'; end if;
  if fx is not null and not exists (select 1 from test.lsh_moves where entry_id = fx and branch = me.branch) then raise exception 'Entry not found'; end if;
  d := test_private.lsh_day(me.branch);
  select device_id into dev from test.tokens where token = p_token;
  for l in select * from jsonb_array_elements(p -> 'lines') loop
    c := trim(coalesce(l ->> 'code', '')); q := (l ->> 'qty')::numeric; a := l ->> 'area';
    if not exists (select 1 from test.skus where code = c) then raise exception 'Unknown SKU %', c; end if;
    if a not in ('gs', 'stg', 'bs') or q is null or q = 0 then raise exception 'Each line needs an area and a quantity'; end if;
    insert into test.lsh_moves (entry_id, branch, day, type, code, batch, qty, from_area, to_area, doc_no, reason, by_person, by_name, device_id, happened_at, status, fixes_entry)
    values (e, me.branch, d, 'correction', c, test_private.month_of(trim(coalesce(l ->> 'batch', ''))), abs(q), case when q > 0 then 'in' else a end, case when q > 0 then a else 'out' end,
            coalesce(nullif(trim(p ->> 'doc'), ''), ''), rsn, me.id, me.name, dev, test_private.mw_now(), 'pending', fx);
  end loop;
  return jsonb_build_object('ok', true, 'entry', e);
end $$;

------------------------------------------------------------------ sales report
-- rows: [{doc, billType, cancel, branch, custCode, custName, shipTo, channel, delivery, so, ref, salesman, reason, date,
--         lines: [{code, desc, qty, uom, ctnQty, sloc}]}] (one per billing number; the app groups the Excel lines)
-- Lines are stored in pcs: KAR x pcs/carton, BOX x pcs/box, PC as is; when the master has no pack size, CTN Qty x pcs/carton.
create or replace function test_private.sales_upload(p_branches text[], p_rows jsonb, p_by text)
returns jsonb language plpgsql set search_path = '' as $$
declare r jsonb; l jsonb; br text; dc text; kd text; cnt jsonb := '{}'::jsonb; k text; q numeric; s test.skus; u text; uq numeric; cq numeric; st text;
        n_new int; n_old int; n_ret int; n_can int;
begin
  for r in select * from jsonb_array_elements(coalesce(p_rows, '[]'::jsonb)) loop
    br := r ->> 'branch'; dc := trim(coalesce(r ->> 'doc', ''));
    if dc = '' or br is null then continue; end if;
    if not (br = any (p_branches)) then
      cnt := jsonb_set(cnt, array['skipped'], to_jsonb(coalesce((cnt ->> 'skipped')::int, 0) + 1)); continue;
    end if;
    k := br;
    if not (cnt ? k) then cnt := cnt || jsonb_build_object(k, jsonb_build_object('new', 0, 'old', 0, 'returns', 0, 'cancelled', 0)); end if;
    kd := case when upper(coalesce(r ->> 'billType', '')) = 'ZBE4' then 'return' else 'sale' end;
    if nullif(trim(coalesce(r ->> 'cancel', '')), '') is not null then
      update test.lsh_invoices set status = 'cancelled' where branch = br and doc_no = dc and status in ('waiting', 'expected');
      cnt := jsonb_set(cnt, array[k, 'cancelled'], to_jsonb((cnt -> k ->> 'cancelled')::int + 1));
      continue;
    end if;
    if exists (select 1 from test.lsh_invoices where branch = br and doc_no = dc) then
      cnt := jsonb_set(cnt, array[k, 'old'], to_jsonb((cnt -> k ->> 'old')::int + 1)); continue;
    end if;
    -- an invoice already put in staging by hand (manual entry) starts as picked
    st := case when kd = 'return' then 'expected'
               when exists (select 1 from test.lsh_moves m where m.branch = br and m.doc_no = dc and m.type = 'invoice' and m.status = 'ok') then 'picked' else 'waiting' end;
    insert into test.lsh_invoices (branch, doc_no, bill_type, kind, status, cust_code, cust_name, ship_to, channel, delivery_no, so_no, cust_ref, salesman, reason, posting_date, uploaded_by, uploaded_at)
    values (br, dc, coalesce(r ->> 'billType', ''), kd, st, coalesce(r ->> 'custCode', ''), coalesce(r ->> 'custName', ''), coalesce(r ->> 'shipTo', ''),
            coalesce(r ->> 'channel', ''), coalesce(r ->> 'delivery', ''), coalesce(r ->> 'so', ''), coalesce(r ->> 'ref', ''), coalesce(r ->> 'salesman', ''),
            coalesce(r ->> 'reason', ''), nullif(r ->> 'date', '')::date, p_by, test_private.mw_now());
    for l in select * from jsonb_array_elements(coalesce(r -> 'lines', '[]'::jsonb)) loop
      insert into test.skus (code, descr) values (l ->> 'code', coalesce(l ->> 'desc', '')) on conflict (code) do nothing;
      select * into s from test.skus where code = l ->> 'code';
      u := upper(coalesce(l ->> 'uom', '')); uq := abs(nullif(l ->> 'qty', '')::numeric); cq := abs(nullif(l ->> 'ctnQty', '')::numeric);
      q := case when u in ('KAR', 'CTN', 'CAR') and s.per > 0 then uq * s.per
                when u = 'BOX' and s.per_box > 0 then uq * s.per_box
                when u in ('PC', 'PCS', 'PAC', 'PCK') then uq
                when cq is not null and s.per > 0 then round(cq * s.per)
                else uq end;
      if coalesce(q, 0) <= 0 then continue; end if;
      insert into test.lsh_invoice_lines (branch, doc_no, code, qty, uom, uom_qty, sloc)
      values (br, dc, l ->> 'code', q, u, uq, coalesce(l ->> 'sloc', ''))
      on conflict (branch, doc_no, code) do update set qty = test.lsh_invoice_lines.qty + excluded.qty, uom_qty = coalesce(test.lsh_invoice_lines.uom_qty, 0) + coalesce(excluded.uom_qty, 0);
    end loop;
    cnt := jsonb_set(cnt, array[k, case when kd = 'return' then 'returns' else 'new' end], to_jsonb((cnt -> k ->> case when kd = 'return' then 'returns' else 'new' end)::int + 1));
  end loop;
  return cnt;
end $$;

-- the warehouse uploads for its own warehouse; other warehouses' lines in the same file are skipped
create or replace function test.lsh_upload_sales(p_token text, p_rows jsonb)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare me test.people := test_private.need_person(p_token, array['lo', 'om']);
begin
  perform test_private.lsh_branch_ok(me.branch);
  return test_private.sales_upload(array[me.branch], p_rows, me.name);
end $$;

-- HQ uploads once for every warehouse with LSH switched on
create or replace function test.admin_upload_sales(p_token text, p_rows jsonb)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare u test.hq_users := test_private.hq_of(p_token);
begin
  perform test_private.need_owner(p_token);
  return test_private.sales_upload(array(select name from test.branches where lsh_enabled), p_rows, coalesce(u.name, 'HQ'));
end $$;

create or replace function test_private.inv_json(p_branch text, p_where text)
returns jsonb language sql stable set search_path = '' as $$
  select coalesce(jsonb_agg(jsonb_build_object('doc', i.doc_no, 'kind', i.kind, 'status', i.status, 'billType', i.bill_type,
      'custCode', i.cust_code, 'cust', i.cust_name, 'channel', i.channel, 'date', i.posting_date, 'reason', i.reason, 'gio', i.gio_id,
      'uploadedAt', i.uploaded_at,
      'lines', (select coalesce(jsonb_agg(jsonb_build_object('code', l.code, 'qty', l.qty) order by l.code), '[]'::jsonb) from test.lsh_invoice_lines l where l.branch = i.branch and l.doc_no = i.doc_no),
      'ctn', (select round(sum(l.qty / nullif(s.per, 0)), 1) from test.lsh_invoice_lines l join test.skus s on s.code = l.code where l.branch = i.branch and l.doc_no = i.doc_no))
    order by i.posting_date, i.doc_no), '[]'::jsonb)
  from test.lsh_invoices i where i.branch = p_branch and i.status = p_where
$$;

-- invoices waiting for a lorry and credit notes waiting to be received
create or replace function test.lsh_sales(p_token text)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare me test.people := test_private.need_person(p_token);
begin
  return jsonb_build_object('waiting', test_private.inv_json(me.branch, 'waiting'), 'returns', test_private.inv_json(me.branch, 'expected'),
    'lastUpload', (select max(uploaded_at) from test.lsh_invoices where branch = me.branch));
end $$;

------------------------------------------------------------------ GIO
-- plan the pick list: per SKU the total of its invoices; choices first (one invoice, then the whole line), the rest FEFO
create or replace function test_private.gio_plan(p_gio uuid)
returns void language plpgsql set search_path = '' as $$
declare g test.lsh_gios; r record; ch record; need numeric; f record; free numeric; take numeric;
begin
  select * into g from test.lsh_gios where id = p_gio;
  delete from test.lsh_gio_lines where gio_id = p_gio;
  for r in select l.code, sum(l.qty) as qty from test.lsh_invoice_lines l join test.lsh_invoices i on i.branch = l.branch and i.doc_no = l.doc_no
           where i.gio_id = p_gio group by l.code loop
    need := r.qty;
    -- one invoice gets the chosen batch for its own quantity of this SKU
    for ch in select c.*, (select sum(l.qty) from test.lsh_invoice_lines l where l.branch = g.branch and l.doc_no = c.for_doc and l.code = c.code) as q
              from test.lsh_gio_choice c where c.gio_id = p_gio and c.code = r.code and c.for_doc <> '' loop
      if ch.q is null then continue; end if;
      select coalesce(sum(b.qty), 0) - coalesce((select x.qty from test_private.lsh_reserved(g.branch, p_gio) x where x.code = r.code and x.batch = ch.batch), 0)
             - coalesce((select sum(x.qty) from test.lsh_gio_lines x where x.gio_id = p_gio and x.code = r.code and x.batch = ch.batch), 0)
        into free from test_private.lsh_bal_b(g.branch, test_private.mw_now() + interval '1 second') b where b.code = r.code and b.batch = ch.batch and b.area = 'gs';
      insert into test.lsh_gio_lines (gio_id, code, batch, for_doc, qty, reason, short) values (p_gio, r.code, ch.batch, ch.for_doc, ch.q, ch.reason, greatest(ch.q - greatest(free, 0), 0))
      on conflict (gio_id, code, batch, for_doc) do update set qty = test.lsh_gio_lines.qty + excluded.qty;
      need := need - ch.q;
    end loop;
    if need <= 0 then continue; end if;
    -- the whole line on one batch
    select * into ch from test.lsh_gio_choice c where c.gio_id = p_gio and c.code = r.code and c.for_doc = '';
    if ch.gio_id is not null then
      select coalesce(sum(b.qty), 0) - coalesce((select x.qty from test_private.lsh_reserved(g.branch, p_gio) x where x.code = r.code and x.batch = ch.batch), 0)
             - coalesce((select sum(x.qty) from test.lsh_gio_lines x where x.gio_id = p_gio and x.code = r.code and x.batch = ch.batch), 0)
        into free from test_private.lsh_bal_b(g.branch, test_private.mw_now() + interval '1 second') b where b.code = r.code and b.batch = ch.batch and b.area = 'gs';
      insert into test.lsh_gio_lines (gio_id, code, batch, for_doc, qty, reason, short) values (p_gio, r.code, ch.batch, '', need, ch.reason, greatest(need - greatest(free, 0), 0))
      on conflict (gio_id, code, batch, for_doc) do update set qty = test.lsh_gio_lines.qty + excluded.qty;
      continue;
    end if;
    -- FEFO from what is free (other GIOs' plans and this GIO's chosen lines set aside)
    for f in
      select b.batch, b.qty - coalesce((select x.qty from test_private.lsh_reserved(g.branch, p_gio) x where x.code = r.code and x.batch = b.batch), 0)
                            - coalesce((select sum(x.qty) from test.lsh_gio_lines x where x.gio_id = p_gio and x.code = r.code and x.batch = b.batch), 0) as free
      from test_private.lsh_bal_b(g.branch, test_private.mw_now() + interval '1 second') b where b.code = r.code and b.area = 'gs' and b.qty > 0
      order by test_private.batch_key(b.batch), b.batch loop
      exit when need <= 0;
      if f.free <= 0 then continue; end if;
      take := least(f.free, need);
      insert into test.lsh_gio_lines (gio_id, code, batch, for_doc, qty) values (p_gio, r.code, f.batch, '', take)
      on conflict (gio_id, code, batch, for_doc) do update set qty = test.lsh_gio_lines.qty + excluded.qty;
      need := need - take;
    end loop;
    -- not enough good stock in the app: the rest is planned without a batch and shown as short
    if need > 0 then
      insert into test.lsh_gio_lines (gio_id, code, batch, for_doc, qty, short) values (p_gio, r.code, '', '', need, need)
      on conflict (gio_id, code, batch, for_doc) do update set qty = test.lsh_gio_lines.qty + excluded.qty, short = test.lsh_gio_lines.short + excluded.short;
    end if;
  end loop;
end $$;

create or replace function test_private.gio_mine(p_token text, p_gio uuid)
returns test.lsh_gios language plpgsql stable set search_path = '' as $$
declare me test.people := test_private.need_person(p_token, array['lo', 'om']); g test.lsh_gios;
begin
  select * into g from test.lsh_gios where id = p_gio and branch = me.branch;
  if g.id is null then raise exception 'GIO not found'; end if;
  return g;
end $$;

-- p: {docs: [...], vehicle, lorryType, driver, helper}
create or replace function test.lsh_gio_create(p_token text, p jsonb)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare me test.people := test_private.need_person(p_token, array['lo', 'om']); g uuid; d date; n int; no text; docs text[];
begin
  perform test_private.lsh_branch_ok(me.branch);
  docs := array(select jsonb_array_elements_text(coalesce(p -> 'docs', '[]'::jsonb)));
  if coalesce(array_length(docs, 1), 0) = 0 then raise exception 'Tick at least one invoice'; end if;
  if trim(coalesce(p ->> 'vehicle', '')) = '' then raise exception 'Enter the lorry number'; end if;
  if trim(coalesce(p ->> 'driver', '')) = '' then raise exception 'Enter the driver'; end if;
  if exists (select 1 from unnest(docs) x where not exists (select 1 from test.lsh_invoices i where i.branch = me.branch and i.doc_no = x and i.kind = 'sale' and i.status = 'waiting')) then
    raise exception 'An invoice is no longer waiting for routing. Refresh and try again.';
  end if;
  d := test_private.today();
  perform pg_advisory_xact_lock(hashtext('gio:' || me.branch || d));
  select count(*) + 1 into n from test.lsh_gios where branch = me.branch and day = d;
  no := test_private.gio_prefix(me.branch) || '/' || to_char(d, 'DDMMYYYY') || '/' || lpad(n::text, 3, '0');
  insert into test.lsh_gios (branch, doc_no, day, vehicle, lorry_type, driver, helper, created_by)
  values (me.branch, no, d, upper(trim(p ->> 'vehicle')), trim(coalesce(p ->> 'lorryType', '')), trim(p ->> 'driver'), trim(coalesce(p ->> 'helper', '')), me.name)
  returning id into g;
  update test.lsh_invoices set status = 'gio', gio_id = g where branch = me.branch and doc_no = any (docs);
  perform test_private.gio_plan(g);
  return jsonb_build_object('ok', true, 'id', g, 'docNo', no);
end $$;

-- add or take out invoices while the GIO is not picked
create or replace function test.lsh_gio_edit(p_token text, p_gio uuid, p_add text[], p_remove text[])
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare g test.lsh_gios := test_private.gio_mine(p_token, p_gio);
begin
  if g.status <> 'draft' then raise exception 'NOT ALLOWED: this GIO is already picked'; end if;
  update test.lsh_invoices set status = 'waiting', gio_id = null where gio_id = g.id and doc_no = any (coalesce(p_remove, '{}'));
  delete from test.lsh_gio_choice where gio_id = g.id and for_doc = any (coalesce(p_remove, '{}'));
  update test.lsh_invoices set status = 'gio', gio_id = g.id where branch = g.branch and kind = 'sale' and status = 'waiting' and doc_no = any (coalesce(p_add, '{}'));
  if not exists (select 1 from test.lsh_invoices where gio_id = g.id) then raise exception 'A GIO needs at least one invoice. Cancel it instead.'; end if;
  update test.lsh_gios set printed_at = null where id = g.id;
  perform test_private.gio_plan(g.id);
  return jsonb_build_object('ok', true);
end $$;

-- change the batch on the preview: for the whole SKU line (p_doc '') or for one invoice; p_batch null = back to FEFO
create or replace function test.lsh_gio_batch(p_token text, p_gio uuid, p_code text, p_doc text, p_batch text, p_reason text)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare me test.people := test_private.need_person(p_token, array['lo', 'om']); g test.lsh_gios := test_private.gio_mine(p_token, p_gio); bt text := test_private.month_of(trim(coalesce(p_batch, '')));
begin
  if g.status <> 'draft' then raise exception 'NOT ALLOWED: this GIO is already picked'; end if;
  if p_batch is null then
    delete from test.lsh_gio_choice where gio_id = g.id and code = p_code and for_doc = coalesce(p_doc, '');
  else
    if coalesce(p_reason, '') not in ('store', 'reach', 'damaged', 'other') then raise exception 'Pick why the batch changes'; end if;
    if bt !~ '^\d{4}-\d{2}$' then raise exception 'Pick a batch'; end if;
    if coalesce(p_doc, '') <> '' and not exists (select 1 from test.lsh_invoice_lines l join test.lsh_invoices i on i.branch = l.branch and i.doc_no = l.doc_no
        where i.gio_id = g.id and l.doc_no = p_doc and l.code = p_code) then raise exception 'That invoice has no % on this GIO', p_code; end if;
    insert into test.lsh_gio_choice (gio_id, code, for_doc, batch, reason, by_name) values (g.id, p_code, coalesce(p_doc, ''), bt, p_reason, me.name)
    on conflict (gio_id, code, for_doc) do update set batch = excluded.batch, reason = excluded.reason, by_name = excluded.by_name, at = now();
  end if;
  update test.lsh_gios set printed_at = null where id = g.id;
  perform test_private.gio_plan(g.id);
  return jsonb_build_object('ok', true);
end $$;

create or replace function test.lsh_gio_cancel(p_token text, p_gio uuid)
returns void language plpgsql volatile security definer set search_path = '' as $$
declare g test.lsh_gios := test_private.gio_mine(p_token, p_gio);
begin
  if g.status <> 'draft' then raise exception 'NOT ALLOWED: this GIO is already picked'; end if;
  update test.lsh_invoices set status = 'waiting', gio_id = null where gio_id = g.id;
  delete from test.lsh_gio_lines where gio_id = g.id;
  update test.lsh_gios set status = 'cancelled' where id = g.id;
end $$;

create or replace function test.lsh_gio_printed(p_token text, p_gio uuid)
returns void language plpgsql volatile security definer set search_path = '' as $$
declare g test.lsh_gios := test_private.gio_mine(p_token, p_gio);
begin
  if g.status <> 'draft' then raise exception 'NOT ALLOWED: this GIO is already picked'; end if;
  if g.printed_at is null then perform test_private.gio_plan(g.id); end if;
  if exists (select 1 from test.lsh_gio_lines where gio_id = g.id and short > 0) then raise exception 'Some lines have not enough stock in their batch. Change the batch first.'; end if;
  update test.lsh_gios set printed_at = coalesce(printed_at, now()) where id = g.id;
end $$;

-- picking done: good stock to staging per invoice and batch, following the printed lines
create or replace function test.lsh_gio_pick(p_token text, p_gio uuid)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare me test.people := test_private.need_person(p_token, array['lo', 'om']); g test.lsh_gios := test_private.gio_mine(p_token, p_gio);
        e uuid := gen_random_uuid(); d date; dev uuid; il record; pl record; need numeric; take numeric; pool jsonb := '{}'::jsonb; k text; avail numeric;
begin
  if g.status <> 'draft' then raise exception 'NOT ALLOWED: this GIO is already picked'; end if;
  if g.printed_at is null then raise exception 'Print the GIO first: the picker takes the batch printed on each line'; end if;
  d := test_private.lsh_day(g.branch);
  select device_id into dev from test.tokens where token = p_token;
  -- stock still there for every printed line?
  for pl in select code, batch, sum(qty) as q from test.lsh_gio_lines where gio_id = g.id group by code, batch loop
    select coalesce(sum(qty), 0) into avail from test_private.lsh_bal_b(g.branch, test_private.mw_now() + interval '1 second') b where b.code = pl.code and b.batch = pl.batch and b.area = 'gs';
    if pl.batch <> '' and avail < pl.q then raise exception 'Batch % of % has only % pcs left. Change it on the preview and print again.', pl.batch, pl.code, greatest(avail, 0); end if;
  end loop;
  -- general lines are a pool per SKU, shared by the invoices in invoice order; invoice-only lines go to their invoice
  for pl in select * from test.lsh_gio_lines where gio_id = g.id and for_doc = '' loop
    pool := jsonb_set(pool, array[pl.code], coalesce(pool -> pl.code, '{}'::jsonb) || jsonb_build_object(pl.batch, pl.qty));
  end loop;
  for il in select l.doc_no, l.code, l.qty from test.lsh_invoice_lines l join test.lsh_invoices i on i.branch = l.branch and i.doc_no = l.doc_no
            where i.gio_id = g.id order by l.doc_no, l.code loop
    need := il.qty;
    for pl in select * from test.lsh_gio_lines where gio_id = g.id and for_doc = il.doc_no and code = il.code loop
      take := least(need, pl.qty);
      insert into test.lsh_moves (entry_id, branch, day, type, code, batch, qty, from_area, to_area, doc_no, note, by_person, by_name, device_id, happened_at, gio_id)
      values (e, g.branch, d, 'invoice', il.code, pl.batch, take, 'gs', 'stg', il.doc_no, g.doc_no, me.id, me.name, dev, test_private.mw_now(), g.id);
      need := need - take;
    end loop;
    for k in select key from jsonb_each(coalesce(pool -> il.code, '{}'::jsonb)) order by test_private.batch_key(key), key loop
      exit when need <= 0;
      take := least(need, (pool -> il.code ->> k)::numeric);
      if take <= 0 then continue; end if;
      insert into test.lsh_moves (entry_id, branch, day, type, code, batch, qty, from_area, to_area, doc_no, note, by_person, by_name, device_id, happened_at, gio_id)
      values (e, g.branch, d, 'invoice', il.code, k, take, 'gs', 'stg', il.doc_no, g.doc_no, me.id, me.name, dev, test_private.mw_now(), g.id);
      pool := jsonb_set(pool, array[il.code, k], to_jsonb((pool -> il.code ->> k)::numeric - take));
      need := need - take;
    end loop;
  end loop;
  update test.lsh_gios set status = 'picked', picked_at = test_private.mw_now() where id = g.id;
  update test.lsh_invoices set status = 'picked' where gio_id = g.id;
  return jsonb_build_object('ok', true, 'entry', e);
end $$;

-- the lorry leaves with the whole GIO
create or replace function test.lsh_gio_load(p_token text, p_gio uuid)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare me test.people := test_private.need_person(p_token, array['lo', 'om']); g test.lsh_gios := test_private.gio_mine(p_token, p_gio);
        e uuid := gen_random_uuid(); d date; dev uuid; r record; n int := 0;
begin
  if g.status <> 'picked' then raise exception 'NOT ALLOWED: confirm picking first'; end if;
  d := test_private.lsh_day(g.branch);
  select device_id into dev from test.tokens where token = p_token;
  for r in select s.* from test_private.lsh_stg_b(g.branch) s join test.lsh_invoices i on i.branch = g.branch and i.doc_no = s.doc_no
           where i.gio_id = g.id and s.waiting > 0 loop
    insert into test.lsh_moves (entry_id, branch, day, type, code, batch, qty, from_area, to_area, doc_no, note, by_person, by_name, device_id, happened_at, gio_id)
    values (e, g.branch, d, 'load', r.code, r.batch, r.waiting, 'stg', 'out', r.doc_no, g.doc_no, me.id, me.name, dev, test_private.mw_now(), g.id);
    n := n + 1;
  end loop;
  update test.lsh_gios set status = 'loaded', loaded_at = test_private.mw_now() where id = g.id;
  update test.lsh_invoices set status = 'loaded' where gio_id = g.id;
  return jsonb_build_object('ok', true, 'lines', n);
end $$;

-- the itinerary result. p: {kmStart, kmEnd, results: [{doc, status: delivered|failed|partial, reason, lines: [{code, qty}] (partial: what came back)}]}
create or replace function test.lsh_gio_back(p_token text, p_gio uuid, p jsonb)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare me test.people := test_private.need_person(p_token, array['lo', 'om']); g test.lsh_gios := test_private.gio_mine(p_token, p_gio);
        e uuid := gen_random_uuid(); d date; dev uuid; x jsonb; l jsonb; st text; rsn text; r record; rest numeric; q numeric; failed int := 0; tot int := 0;
begin
  if g.status <> 'loaded' then raise exception 'NOT ALLOWED: the lorry has not left yet'; end if;
  if (p ->> 'kmStart') is not null and (p ->> 'kmEnd') is not null and (p ->> 'kmEnd')::numeric < (p ->> 'kmStart')::numeric then raise exception 'KM end is lower than KM start'; end if;
  d := test_private.lsh_day(g.branch);
  select device_id into dev from test.tokens where token = p_token;
  for x in select * from jsonb_array_elements(coalesce(p -> 'results', '[]'::jsonb)) loop
    st := x ->> 'status'; rsn := nullif(x ->> 'reason', '');
    if not exists (select 1 from test.lsh_invoices where gio_id = g.id and doc_no = x ->> 'doc') then raise exception 'Invoice % is not on this GIO', x ->> 'doc'; end if;
    if st not in ('delivered', 'failed', 'partial') then raise exception 'Pick a result for invoice %', x ->> 'doc'; end if;
    if st <> 'delivered' and (rsn is null or rsn not in ('outlet_closed', 'refused', 'wrong_item', 'no_time', 'other')) then raise exception 'Pick why invoice % came back', x ->> 'doc'; end if;
    tot := tot + 1;
    if st = 'failed' then
      failed := failed + 1;
      for r in select s.* from test_private.lsh_stg_b(g.branch) s where s.doc_no = x ->> 'doc' and s.out_q > 0 loop
        insert into test.lsh_moves (entry_id, branch, day, type, code, batch, qty, from_area, to_area, doc_no, reason, note, by_person, by_name, device_id, happened_at, gio_id)
        values (e, g.branch, d, 'fail_back', r.code, r.batch, r.out_q, 'out', 'stg', r.doc_no, rsn, g.doc_no, me.id, me.name, dev, test_private.mw_now(), g.id);
      end loop;
    elsif st = 'partial' then
      for l in select * from jsonb_array_elements(coalesce(x -> 'lines', '[]'::jsonb)) loop
        q := (l ->> 'qty')::numeric; rest := q;
        if q is null or q <= 0 then continue; end if;
        if q > (select coalesce(sum(out_q), 0) from test_private.lsh_stg_b(g.branch) s where s.doc_no = x ->> 'doc' and s.code = l ->> 'code') then
          raise exception 'More of % came back than went out on invoice %', l ->> 'code', x ->> 'doc';
        end if;
        for r in select s.* from test_private.lsh_stg_b(g.branch) s where s.doc_no = x ->> 'doc' and s.code = l ->> 'code' and s.out_q > 0 order by test_private.batch_key(s.batch) desc loop
          exit when rest <= 0;
          insert into test.lsh_moves (entry_id, branch, day, type, code, batch, qty, from_area, to_area, doc_no, reason, note, by_person, by_name, device_id, happened_at, gio_id)
          values (e, g.branch, d, 'fail_back', r.code, r.batch, least(rest, r.out_q), 'out', 'stg', r.doc_no, rsn, g.doc_no, me.id, me.name, dev, test_private.mw_now(), g.id);
          rest := rest - least(rest, r.out_q);
        end loop;
      end loop;
    end if;
    update test.lsh_invoices set status = st, result_note = rsn where gio_id = g.id and doc_no = x ->> 'doc';
  end loop;
  if exists (select 1 from test.lsh_invoices where gio_id = g.id and status = 'loaded') then raise exception 'Give a result for every invoice on this GIO'; end if;
  update test.lsh_gios set status = 'back', back_at = test_private.mw_now(), km_start = nullif(p ->> 'kmStart', '')::numeric, km_end = nullif(p ->> 'kmEnd', '')::numeric where id = g.id;
  return jsonb_build_object('ok', true, 'invoices', tot, 'failed', failed);
end $$;

-- everything one GIO needs on screen and on paper
create or replace function test_private.gio_json(p_gio uuid)
returns jsonb language sql stable set search_path = '' as $$
  select jsonb_build_object('id', g.id, 'docNo', g.doc_no, 'branch', g.branch, 'day', g.day, 'status', g.status,
    'vehicle', g.vehicle, 'lorryType', g.lorry_type, 'driver', g.driver, 'helper', g.helper, 'createdBy', g.created_by,
    'printedAt', g.printed_at, 'pickedAt', g.picked_at, 'loadedAt', g.loaded_at, 'backAt', g.back_at, 'kmStart', g.km_start, 'kmEnd', g.km_end,
    'today', test_private.today(),
    'skus', (select coalesce(jsonb_object_agg(k.code, jsonb_build_object('desc', k.descr, 'per', k.per, 'perBox', k.per_box)), '{}'::jsonb) from test.skus k
             where k.code in (select l.code from test.lsh_gio_lines l where l.gio_id = g.id
                              union select il.code from test.lsh_invoice_lines il join test.lsh_invoices i on i.branch = il.branch and i.doc_no = il.doc_no where i.gio_id = g.id)),
    'invoices', (select coalesce(jsonb_agg(jsonb_build_object('doc', i.doc_no, 'custCode', i.cust_code, 'cust', i.cust_name, 'channel', i.channel, 'status', i.status, 'reason', i.result_note,
        'lines', (select coalesce(jsonb_agg(jsonb_build_object('code', l.code, 'qty', l.qty, 'uom', l.uom, 'uomQty', l.uom_qty) order by l.code), '[]'::jsonb)
                  from test.lsh_invoice_lines l where l.branch = i.branch and l.doc_no = i.doc_no)) order by i.doc_no), '[]'::jsonb)
      from test.lsh_invoices i where i.gio_id = g.id),
    'lines', (select coalesce(jsonb_agg(jsonb_build_object('code', l.code, 'batch', l.batch, 'forDoc', l.for_doc, 'qty', l.qty, 'reason', l.reason, 'short', l.short,
        'monthsLeft', test_private.months_left(l.batch, test_private.today())) order by l.code, test_private.batch_key(l.batch), l.for_doc), '[]'::jsonb)
      from test.lsh_gio_lines l where l.gio_id = g.id),
    -- batches the preview can choose from: good stock per batch, minus other GIOs' plans
    'batches', (select coalesce(jsonb_object_agg(code, bs), '{}'::jsonb) from (
        select b.code, jsonb_agg(jsonb_build_object('batch', b.batch, 'qty', b.qty - coalesce(rs.qty, 0), 'monthsLeft', test_private.months_left(b.batch, test_private.today()))
                 order by test_private.batch_key(b.batch)) as bs
        from test_private.lsh_bal_b(g.branch, test_private.mw_now() + interval '1 second') b
        left join test_private.lsh_reserved(g.branch, g.id) rs on rs.code = b.code and rs.batch = b.batch
        where b.area = 'gs' and b.qty - coalesce(rs.qty, 0) > 0 and b.batch <> '' and b.code in (select l.code from test.lsh_gio_lines l where l.gio_id = g.id)
        group by b.code) z))
  from test.lsh_gios g where g.id = p_gio
$$;

-- a GIO not printed yet is planned again on every open, so the preview follows the stock as it is now
create or replace function test.lsh_gio(p_token text, p_gio uuid)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare g test.lsh_gios := test_private.gio_mine(p_token, p_gio);
begin
  if g.status = 'draft' and g.printed_at is null then perform test_private.gio_plan(g.id); end if;
  return test_private.gio_json(g.id);
end $$;

-- HQ opens any GIO (to print it again from the delivery summary)
create or replace function test.admin_lsh_gio(p_token text, p_gio uuid)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
begin
  perform test_private.need_admin(p_token);
  if not exists (select 1 from test.lsh_gios where id = p_gio) then raise exception 'GIO not found'; end if;
  return test_private.gio_json(p_gio);
end $$;

-- GIOs still moving plus the last 7 days on the warehouse device
create or replace function test_private.gios_json(p_branch text)
returns jsonb language sql stable set search_path = '' as $$
  select coalesce(jsonb_agg(jsonb_build_object('id', g.id, 'docNo', g.doc_no, 'day', g.day, 'status', g.status, 'vehicle', g.vehicle, 'driver', g.driver,
      'printed', g.printed_at is not null, 'short', exists (select 1 from test.lsh_gio_lines l where l.gio_id = g.id and l.short > 0),
      'invoices', (select count(*) from test.lsh_invoices i where i.gio_id = g.id),
      'failed', (select count(*) from test.lsh_invoices i where i.gio_id = g.id and i.status in ('failed', 'partial')),
      'ctn', (select round(sum(l.qty / nullif(s.per, 0)), 1) from test.lsh_gio_lines l join test.skus s on s.code = l.code where l.gio_id = g.id))
    order by g.status = 'back', g.created_at desc), '[]'::jsonb)
  from test.lsh_gios g where g.branch = p_branch and g.status <> 'cancelled' and (g.status <> 'back' or g.day >= test_private.today() - 7)
$$;

------------------------------------------------------------------ aging (expiry) and trips
create or replace function test_private.aging_json(p_branch text)
returns jsonb language sql stable set search_path = '' as $$
  with b as (select * from test_private.lsh_bal_b(p_branch, test_private.mw_now()) where qty > 0),
       cost as (select distinct on (s.code) s.code, s.unit_cost from test.snap_stock s join test.snapshots n on n.id = s.snap_id
                where s.branch = p_branch and s.unit_cost > 0 order by s.code, n.snap_date desc)
  select coalesce(jsonb_agg(jsonb_build_object('code', b.code, 'descr', s.descr, 'per', s.per, 'batch', b.batch, 'area', b.area, 'qty', b.qty,
      'monthsLeft', test_private.months_left(b.batch, test_private.today()), 'value', round(b.qty * coalesce(c.unit_cost, 0), 2))
    order by test_private.batch_key(b.batch), b.code), '[]'::jsonb)
  from b left join test.skus s on s.code = b.code left join cost c on c.code = b.code
$$;

create or replace function test.lsh_aging(p_token text)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare me test.people := test_private.need_person(p_token);
begin
  return jsonb_build_object('branch', me.branch, 'today', test_private.today(), 'rows', test_private.aging_json(me.branch));
end $$;

create or replace function test.admin_lsh_aging(p_token text, p_branch text)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
begin
  perform test_private.need_admin(p_token);
  return jsonb_build_object('branch', p_branch, 'today', test_private.today(), 'rows', test_private.aging_json(p_branch));
end $$;

-- trips of a month (the monthly delivery summary)
create or replace function test.admin_lsh_trips(p_token text, p_branch text, p_month date)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare m date := date_trunc('month', coalesce(p_month, test_private.today()))::date;
begin
  perform test_private.need_admin(p_token);
  return jsonb_build_object('branch', p_branch, 'month', m, 'trips', (select coalesce(jsonb_agg(jsonb_build_object('id', g.id, 'docNo', g.doc_no, 'day', g.day, 'status', g.status,
      'vehicle', g.vehicle, 'lorryType', g.lorry_type, 'driver', g.driver, 'kmStart', g.km_start, 'kmEnd', g.km_end,
      'outlets', (select count(distinct coalesce(nullif(i.cust_code, ''), i.doc_no)) from test.lsh_invoices i where i.gio_id = g.id),
      'invoices', (select count(*) from test.lsh_invoices i where i.gio_id = g.id),
      'undelivered', (select count(*) from test.lsh_invoices i where i.gio_id = g.id and i.status = 'failed'),
      'partial', (select count(*) from test.lsh_invoices i where i.gio_id = g.id and i.status = 'partial'),
      'ctn', (select round(sum(l.qty / nullif(s.per, 0)), 1) from test.lsh_gio_lines l join test.skus s on s.code = l.code where l.gio_id = g.id))
    order by g.day, g.doc_no), '[]'::jsonb)
    from test.lsh_gios g where g.branch = p_branch and g.status <> 'cancelled' and g.day >= m and g.day < (m + interval '1 month')::date));
end $$;

------------------------------------------------------------------ daily counts keep the batches honest
-- After a daily count, where the shelf shows a different split over batches than LSH (same SKU), stock is moved
-- between batches in good stock (type batch_fix). Totals don't change here; a total difference stays a difference.
create or replace function test_private.lsh_batch_sync(p_take uuid)
returns void language plpgsql set search_path = '' as $$
declare t test.stock_takes; br text; at timestamptz; e uuid := gen_random_uuid(); d date; r record; sk text; give record; need numeric; mv numeric;
begin
  select * into t from test.stock_takes where id = p_take;
  if t.kind <> 'daily' then return; end if;
  for br in select distinct cs.branch from test.count_sessions cs join test.branches b on b.name = cs.branch
            where cs.take_id = p_take and cs.status = 'submitted' and b.lsh_enabled and b.lsh_start is not null loop
    select max(submitted_at) into at from test.count_sessions where take_id = p_take and branch = br;
    d := test_private.lsh_day(br);
    for sk in select distinct v.code from test_private.variance(p_take) v where v.branch = br and v.phys is not null loop
      -- per batch: counted minus LSH at the count; plus = LSH has too little in that batch
      create temp table if not exists _bs (batch text, delta numeric, bal numeric) on commit drop;
      delete from pg_temp._bs where true;
      insert into pg_temp._bs
      select coalesce(c.batch, l.batch), coalesce(c.q, 0) - coalesce(l.q, 0), coalesce(n.q, 0)
      from (select v.batch, sum(v.phys) q from test_private.variance(p_take) v where v.branch = br and v.code = sk group by v.batch) c
      full join (select x.batch, sum(x.qty) q from test_private.lsh_bal_b(br, at) x where x.code = sk and x.area = 'gs' group by x.batch) l on l.batch = c.batch
      left join (select x.batch, sum(x.qty) q from test_private.lsh_bal_b(br, test_private.mw_now() + interval '1 second') x where x.code = sk and x.area = 'gs' group by x.batch) n
        on n.batch = coalesce(c.batch, l.batch);
      for r in select * from pg_temp._bs where delta > 0 order by test_private.batch_key(batch) loop
        need := r.delta;
        for give in select * from pg_temp._bs where delta < 0 and bal > 0 order by test_private.batch_key(batch) loop
          exit when need <= 0;
          mv := least(need, -give.delta, give.bal);
          if mv <= 0 then continue; end if;
          insert into test.lsh_moves (entry_id, branch, day, type, code, batch, qty, from_area, to_area, doc_no, reason, by_name, happened_at)
          values (e, br, d, 'batch_fix', sk, give.batch, mv, 'gs', 'out', 'Daily count ' || to_char(t.count_date, 'DD Mon'), 'count', 'App', test_private.mw_now()),
                 (e, br, d, 'batch_fix', sk, r.batch, mv, 'in', 'gs', 'Daily count ' || to_char(t.count_date, 'DD Mon'), 'count', 'App', test_private.mw_now());
          update pg_temp._bs set delta = delta + mv, bal = bal - mv where batch = give.batch;
          need := need - mv;
        end loop;
      end loop;
    end loop;
  end loop;
end $$;

-- 014's log_take, plus the batch sync for warehouses with LSH
create or replace function test_private.log_take(p_take uuid)
returns void language plpgsql set search_path = '' as $$
declare t test.stock_takes;
begin
  select * into t from test.stock_takes where id = p_take;
  delete from test.count_log where take_id = p_take;
  insert into test.count_log (take_id, branch, code, count_date, kind, sys_q, phys_q, var_q, var_rm, flag)
  select p_take, v.branch, v.code,
         coalesce(t.count_date, (coalesce(t.closed_at, now()) at time zone 'Asia/Kuala_Lumpur')::date), t.kind,
         v.sys_q, v.phys_q, v.var_q, v.var_rm, v.flag
  from test_private.sku_var(p_take) v;
  -- never let the batch sync stop a daily count from being logged
  if t.kind = 'daily' then
    begin perform test_private.lsh_batch_sync(p_take);
    exception when others then raise warning 'lsh_batch_sync %: %', p_take, sqlerrm;
    end;
  end if;
end $$;

------------------------------------------------------------------ opening / reset per batch
create or replace function test.admin_lsh_reset(p_token text, p_branch text, p_source text, p_ref uuid, p_at timestamptz default null)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare b test.branches; e uuid := gen_random_uuid(); at timestamptz := coalesce(p_at, test_private.mw_now()); d date; r record; nm text; lbl text; n int := 0; u test.hq_users := test_private.hq_of(p_token);
        tk test.stock_takes;
begin
  perform test_private.need_owner(p_token);
  b := test_private.lsh_branch_ok(p_branch);
  nm := coalesce(u.name, 'HQ');
  if p_source = 'take' then
    select * into tk from test.stock_takes where id = p_ref and status = 'closed';
    if tk.id is null then raise exception 'Pick a closed stock take'; end if;
    lbl := 'Reset to stock take: ' || tk.name;
  elsif p_source = 'snapshot' then
    select 'Opening from MB52 of ' || to_char(snap_date, 'DD Mon YYYY') into lbl from test.snapshots where id = p_ref;
    if lbl is null then raise exception 'Pick an MB52 upload'; end if;
  else raise exception 'Unknown source'; end if;
  if b.lsh_start is null then update test.branches set lsh_start = test_private.kl_date(at) where name = p_branch; end if;
  d := test_private.lsh_day(p_branch);
  for r in
    with tgt as (
      select v.code, v.batch, case when tk.stock_type = 'bad' then 'bs' else 'gs' end as area, sum(v.phys) as q
        from test_private.variance(p_ref) v where p_source = 'take' and v.branch = p_branch and v.phys is not null group by v.code, v.batch
      union all
      -- a take without count lines per batch (imported): per SKU, batch unknown
      select l.code, '', case when tk.stock_type = 'bad' then 'bs' else 'gs' end, l.phys_q
        from test.count_log l where p_source = 'take' and l.take_id = p_ref and l.branch = p_branch and l.phys_q is not null
          and not exists (select 1 from test_private.variance(p_ref) v where v.branch = p_branch and v.phys is not null)
      union all
      select code, test_private.month_of(batch), case when stype = 'bad' then 'bs' else 'gs' end, sum(qty)
        from test.snap_stock where p_source = 'snapshot' and snap_id = p_ref and branch = p_branch group by code, test_private.month_of(batch), stype),
    now_b as (select code, batch, area, qty from test_private.lsh_bal_b(p_branch, at))
    select coalesce(t.code, n2.code) as code, coalesce(t.batch, n2.batch) as batch, coalesce(t.area, n2.area) as area, coalesce(t.q, 0) - coalesce(n2.qty, 0) as delta
    from tgt t full join now_b n2 on n2.code = t.code and n2.batch = t.batch and n2.area = t.area
    where (p_source = 'snapshot' and coalesce(t.area, n2.area) in ('gs', 'bs'))
       or (p_source = 'take' and coalesce(t.area, n2.area) = case when tk.stock_type = 'bad' then 'bs' else 'gs' end
           and coalesce(t.code, n2.code) in (select v.code from test_private.variance(p_ref) v where v.branch = p_branch and v.phys is not null
                                             union select l.code from test.count_log l where l.take_id = p_ref and l.branch = p_branch and l.phys_q is not null))
  loop
    if r.delta <> 0 then
      insert into test.lsh_moves (entry_id, branch, day, type, code, batch, qty, from_area, to_area, doc_no, by_hq, by_name, happened_at)
      values (e, p_branch, d, 'reset', r.code, r.batch, abs(r.delta), case when r.delta > 0 then 'in' else r.area end, case when r.delta > 0 then r.area else 'out' end,
              lbl, u.id, nm, at);
      n := n + 1;
    end if;
  end loop;
  return jsonb_build_object('ok', true, 'lines', n, 'label', lbl);
end $$;

------------------------------------------------------------------ comparison with SAP knows about invoices not picked yet
-- SAP takes stock out of good stock when the invoice is made; LSH when it is picked. An invoice from the sales report
-- that is not picked at the close explains that much of the difference (reason "invoiced").
create or replace function test_private.lsh_build_recon(p_snap uuid)
returns void language plpgsql set search_path = '' as $$
declare s test.snapshots; b test.branches; dy test.lsh_days; r record; prev test.lsh_recon; ex numeric; st text; rs text;
begin
  select * into s from test.snapshots where id = p_snap;
  if s.id is null then return; end if;
  for b in select * from test.branches where lsh_enabled loop
    perform test_private.lsh_autoclose(b.name);
    select * into dy from test.lsh_days where branch = b.name and day = s.snap_date and status = 'closed';
    if dy.branch is null or s.loaded_at < (s.snap_date + b.lsh_cutoff) at time zone 'Asia/Kuala_Lumpur' then continue; end if;
    delete from test.lsh_recon where branch = b.name and day = s.snap_date;
    for r in
      with l as (select c.key as code, a.key as area, (a.value #>> '{}')::numeric as q
                 from jsonb_each(dy.closing) c, jsonb_each(c.value) a where a.key in ('gs', 'bs')),
           sp as (select code, case when stype = 'bad' then 'bs' else 'gs' end as area, sum(qty) as q
                  from test.snap_stock where snap_id = s.id and branch = b.name group by 1, 2),
           k as (select code, area from l union select code, area from sp)
      select k.code, k.area, coalesce(l.q, 0) as lq, coalesce(sp.q, 0) as sq
      from k left join l using (code, area) left join sp using (code, area)
    loop
      -- invoiced up to that day, still not picked when the day closed
      ex := 0;
      if r.area = 'gs' then
        select coalesce(sum(il.qty), 0) - coalesce((select sum(m.qty) from test.lsh_moves m join test.lsh_invoices i2 on i2.branch = m.branch and i2.doc_no = m.doc_no
                   where m.branch = b.name and m.code = r.code and m.type = 'invoice' and m.status = 'ok' and m.happened_at <= dy.closed_at
                     and i2.kind = 'sale' and i2.posting_date <= s.snap_date and i2.status <> 'cancelled'), 0)
          into ex
        from test.lsh_invoice_lines il join test.lsh_invoices i on i.branch = il.branch and i.doc_no = il.doc_no
        where il.branch = b.name and il.code = r.code and i.kind = 'sale' and i.posting_date <= s.snap_date and i.status <> 'cancelled';
        ex := greatest(ex, 0);
      end if;
      select * into prev from test.lsh_recon x where x.branch = b.name and x.code = r.code and x.area = r.area and x.day < s.snap_date
        order by x.day desc limit 1;
      st := case when r.lq = r.sq then 'match'
                 when ex > 0 and r.lq - r.sq = ex then 'explained'
                 when prev.diff = r.lq - r.sq and prev.status = 'explained' then 'explained' else 'open' end;
      rs := case when r.lq <> r.sq and ex > 0 and r.lq - r.sq = ex then 'invoiced' when r.lq <> r.sq and prev.diff = r.lq - r.sq then prev.reason end;
      insert into test.lsh_recon (branch, day, code, area, lsh_q, sap_q, diff, status, reason, note, set_by_name, set_at, due_at, since_day, snap_id, expected)
      values (b.name, s.snap_date, r.code, r.area, r.lq, r.sq, r.lq - r.sq, st, rs,
        case when rs = 'invoiced' then null when r.lq <> r.sq and prev.diff = r.lq - r.sq then prev.note end,
        case when rs = 'invoiced' then 'App' when r.lq <> r.sq and prev.diff = r.lq - r.sq then prev.set_by_name end,
        case when rs = 'invoiced' then now() when r.lq <> r.sq and prev.diff = r.lq - r.sq then prev.set_at end,
        case when r.lq = r.sq then null when prev.diff = r.lq - r.sq and prev.status <> 'match' then prev.due_at else s.loaded_at + interval '24 hours' end,
        case when r.lq = r.sq then null when prev.diff = r.lq - r.sq and prev.status <> 'match' then coalesce(prev.since_day, prev.day) else s.snap_date end,
        s.id, ex);
    end loop;
  end loop;
end $$;

create or replace function test_private.lsh_recon_json(p_branch text, p_day date, p_all boolean)
returns jsonb language sql stable set search_path = '' as $$
  select coalesce(jsonb_agg(jsonb_build_object('code', r.code, 'area', r.area, 'lsh', r.lsh_q, 'sap', r.sap_q, 'diff', r.diff, 'expected', r.expected,
      'status', r.status, 'reason', r.reason, 'note', r.note, 'setBy', r.set_by_name, 'dueAt', r.due_at, 'since', r.since_day,
      'descr', (select descr from test.skus where code = r.code), 'per', (select per from test.skus where code = r.code))
    order by r.status = 'match', abs(r.diff) desc), '[]'::jsonb)
  from test.lsh_recon r where r.branch = p_branch and r.day = p_day and (p_all or r.status <> 'match')
$$;

------------------------------------------------------------------ the warehouse home gets the delivery work
create or replace function test.lsh_today(p_token text)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare me test.people := test_private.need_person(p_token); b test.branches; d date; last date; cday test.lsh_days;
begin
  select * into b from test.branches where name = me.branch;
  if not b.lsh_enabled then return jsonb_build_object('enabled', false); end if;
  d := test_private.lsh_day(me.branch);
  select max(day) into last from test.lsh_recon where branch = me.branch;
  select * into cday from test.lsh_days where branch = me.branch and day = test_private.today();
  return jsonb_build_object('enabled', true, 'branch', me.branch, 'day', d, 'today', test_private.today(), 'now', test_private.mw_now(),
    'cutoff', to_char(b.lsh_cutoff, 'HH24:MI'), 'started', b.lsh_start is not null,
    'todayClosed', cday.status = 'closed', 'closedAt', cday.closed_at, 'closedBy', cday.closed_by_name, 'closedLate', cday.late,
    'balance', (select coalesce(jsonb_object_agg(area, q), '{}'::jsonb) from (select area, sum(qty) q from test_private.lsh_bal(me.branch, test_private.mw_now()) group by area) x),
    'byCode', test_private.lsh_closing(me.branch, test_private.mw_now()),
    'staging', test_private.lsh_stg_json(me.branch),
    'warnings', test_private.lsh_warnings(me.branch),
    'sales', jsonb_build_object(
       'waiting', (select count(*) from test.lsh_invoices where branch = me.branch and status = 'waiting'),
       'waitingCtn', (select round(sum(l.qty / nullif(s.per, 0)), 0) from test.lsh_invoice_lines l join test.lsh_invoices i on i.branch = l.branch and i.doc_no = l.doc_no
                      join test.skus s on s.code = l.code where i.branch = me.branch and i.status = 'waiting'),
       'returns', (select count(*) from test.lsh_invoices where branch = me.branch and status = 'expected'),
       'lastUpload', (select max(uploaded_at) from test.lsh_invoices where branch = me.branch)),
    'gios', test_private.gios_json(me.branch),
    'entries', (select coalesce(jsonb_agg(e order by e ->> 'at' desc), '[]'::jsonb) from (
        select jsonb_build_object('entry', entry_id, 'type', min(type), 'doc', case when bool_or(gio_id is not null) then min(note) else min(doc_no) end, 'ref', min(ref_no), 'reason', min(reason), 'note', min(note),
          'by', min(by_name), 'mine', bool_and(by_person = me.id), 'at', max(happened_at), 'recordedAt', max(recorded_at), 'status', min(status),
          'canUndo', bool_and(by_person = me.id and status = 'ok' and recorded_at > now() - interval '10 minutes' and gio_id is null),
          'gio', bool_or(gio_id is not null),
          'lines', jsonb_agg(jsonb_build_object('code', code, 'qty', qty, 'from', from_area, 'to', to_area, 'batch', batch) order by code)) e
        from test.lsh_moves where branch = me.branch and (day = d or day = test_private.today()) and type <> 'reset' group by entry_id) z),
    'pending', (select coalesce(jsonb_agg(e), '[]'::jsonb) from (
        select jsonb_build_object('entry', entry_id, 'by', min(by_name), 'byOm', bool_or('om' = any (coalesce((select roles from test.people where id = by_person), '{}'))),
          'mine', bool_and(by_person = me.id), 'reason', min(reason), 'at', max(recorded_at), 'fixes', min(fixes_entry::text),
          'lines', jsonb_agg(jsonb_build_object('code', code, 'qty', qty, 'from', from_area, 'to', to_area, 'batch', batch))) e
        from test.lsh_moves where branch = me.branch and status = 'pending' group by entry_id) z),
    'reconDay', last,
    'diffs', case when last is null then '[]'::jsonb else test_private.lsh_recon_json(me.branch, last, false) end);
end $$;

-- GIO moves are undone only through the GIO (cancel before picking); keep 023's rule for the rest
create or replace function test.lsh_undo(p_token text, p_entry uuid)
returns void language plpgsql volatile security definer set search_path = '' as $$
declare me test.people := test_private.need_person(p_token); m test.lsh_moves;
begin
  select * into m from test.lsh_moves where entry_id = p_entry limit 1;
  if m.id is null then raise exception 'Entry not found'; end if;
  if m.gio_id is not null then raise exception 'NOT ALLOWED: this came from a GIO. Ask for a correction.'; end if;
  if m.by_person is distinct from me.id then raise exception 'NOT ALLOWED: only who saved it can undo it. Ask for a correction.'; end if;
  if m.status <> 'ok' or m.recorded_at < now() - interval '10 minutes' then raise exception 'NOT ALLOWED: undo works for 10 minutes. Ask for a correction.'; end if;
  if exists (select 1 from test.lsh_days where branch = m.branch and day = m.day and status = 'closed') then raise exception 'NOT ALLOWED: the day is closed. Ask for a correction.'; end if;
  if m.type in ('invoice') and exists (select 1 from test.lsh_moves where branch = m.branch and doc_no = m.doc_no and type = 'load' and status = 'ok') then
    raise exception 'NOT ALLOWED: this invoice is already loaded. Ask for a correction.';
  end if;
  update test.lsh_moves set status = 'undone', decided_at = now(), decided_by_name = me.name where entry_id = p_entry;
  if m.type = 'return' then update test.lsh_invoices set status = 'expected' where branch = m.branch and doc_no = m.doc_no and kind = 'return' and status = 'received'; end if;
  if m.type = 'invoice' then update test.lsh_invoices set status = 'waiting' where branch = m.branch and doc_no = m.doc_no and kind = 'sale' and status = 'picked' and gio_id is null; end if;
end $$;

------------------------------------------------------------------ grants
revoke all on function test_private.batch_key(text), test_private.months_left(text, date), test_private.lsh_bal_b(text, timestamptz), test_private.lsh_reserved(text, uuid),
  test_private.fefo(text, text, text, numeric, boolean, uuid), test_private.lsh_stg_b(text), test_private.gio_prefix(text), test_private.sales_upload(text[], jsonb, text),
  test_private.inv_json(text, text), test_private.gio_plan(uuid), test_private.gio_mine(text, uuid), test_private.gio_json(uuid), test_private.gios_json(text),
  test_private.aging_json(text), test_private.lsh_batch_sync(uuid) from public, anon, authenticated;
do $$ declare f text; begin
  foreach f in array array[
    'lsh_add(text, jsonb)', 'lsh_load(text, text[], jsonb)', 'lsh_correct(text, jsonb)', 'lsh_undo(text, uuid)', 'lsh_today(text)',
    'lsh_upload_sales(text, jsonb)', 'admin_upload_sales(text, jsonb)', 'lsh_sales(text)',
    'lsh_gio_create(text, jsonb)', 'lsh_gio_edit(text, uuid, text[], text[])', 'lsh_gio_batch(text, uuid, text, text, text, text)', 'lsh_gio_cancel(text, uuid)',
    'lsh_gio_printed(text, uuid)', 'lsh_gio_pick(text, uuid)', 'lsh_gio_load(text, uuid)', 'lsh_gio_back(text, uuid, jsonb)', 'lsh_gio(text, uuid)',
    'lsh_aging(text)', 'admin_lsh_aging(text, text)', 'admin_lsh_gio(text, uuid)', 'admin_lsh_trips(text, text, date)', 'admin_lsh_reset(text, text, text, uuid, timestamptz)'] loop
    execute format('revoke all on function test.%s from public', f);
    execute format('grant execute on function test.%s to anon, authenticated', f);
  end loop;
end $$;

-- ===== 032_concurrency_fixes.sql
-- 032: three things that went wrong only when two people did the same thing at the same moment
-- (found by running 12 NDDs at once on a real Postgres):
-- 1. Two phones starting the same daily count each got their own count, and the counts were added up (stock doubled).
--    A daily count now lives on one phone; a second phone is told where it is. HQ can delete it if that phone is lost.
-- 2. Two LOs ticking the same invoices at once both got a GIO; the later one took the invoices from the earlier one.
-- 3. The same sales report uploaded by two people at once failed with a database error for one of them.
-- Also from the run: an invoice cancelled in SAP after routing stayed on its GIO, and a carton line of a SKU without a
-- pack size was stored as that many single packs.

------------------------------------------------------------------ 1. one phone per daily count
create or replace function test.counter_start(p_token text, p_device text, p_branch text, p_role text, p_data jsonb)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare k text := test_private.need_branch(p_token, p_branch); tk test.stock_takes; s test.count_sessions; o test.count_sessions;
begin
  tk := test_private.take_for(p_branch);
  if k = 'branch' and tk.kind = 'monthly' and coalesce((test_private.setting('dcc_enabled') #>> '{}')::boolean, false)
     and (tk.status = 'draft' or (tk.status = 'closed' and coalesce(tk.closed_at, '-infinity') < now() - interval '12 hours')) then
    raise exception 'NOT OPEN: Nothing to count at % today.', p_branch;
  end if;
  if tk.status = 'draft' and k = 'branch' then raise exception 'NOT OPEN: Counting hasn''t started yet. Your admin will open it.'; end if;
  if tk.status = 'closed' and k = 'branch' then
    raise exception 'CLOSED: %', case when tk.skip_reason is not null then 'Today''s count was skipped: ' || tk.skip_reason else 'Counting is closed.' end;
  end if;
  if p_role not in ('ops', 'fin') then raise exception 'Bad role'; end if;
  if k <> 'owner' and exists (select 1 from test.count_sessions x where x.take_id = tk.id and x.device_id = p_device
       and x.branch = p_branch and x.role <> p_role and test_private.has_qty(x.data)) then
    raise exception 'NOT ALLOWED: this phone already has a % count for %. Ops and Finance must count on different phones so the two counts stay independent.',
      case when p_role = 'ops' then 'Finance' else 'Ops' end, p_branch;
  end if;
  if tk.kind = 'daily' and k <> 'owner' then
    perform pg_advisory_xact_lock(hashtext('count:' || tk.id || ':' || p_branch || ':' || p_role));
    select * into o from test.count_sessions x where x.take_id = tk.id and x.branch = p_branch and x.role = p_role and x.device_id <> p_device
      order by x.started_at limit 1;
    if o.id is not null then
      raise exception 'BUSY: Today''s count at % is already on another phone (%, started %). Carry on on that phone. If that phone is lost, ask HQ to delete that count.',
        p_branch, coalesce(nullif(o.data ->> 'countedBy', ''), nullif(o.data ->> 'member', ''), 'someone'),
        to_char(o.started_at at time zone 'Asia/Kuala_Lumpur', 'HH24:MI');
    end if;
  end if;
  insert into test.count_sessions (take_id, device_id, branch, role, data)
  values (tk.id, p_device, p_branch, p_role, coalesce(p_data, '{}'::jsonb))
  on conflict (take_id, device_id, branch, role) do update
    set data = test.count_sessions.data || jsonb_build_object('member', excluded.data -> 'member', 'names', excluded.data -> 'names', 'countedBy', excluded.data -> 'countedBy'),
        updated_at = now()
  returning * into s;
  return test_private.session_json(s);
end $$;

------------------------------------------------------------------ 2. a GIO takes only invoices still waiting, checked under the lock
create or replace function test.lsh_gio_create(p_token text, p jsonb)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare me test.people := test_private.need_person(p_token, array['lo', 'om']); g uuid; d date; n int; no text; docs text[]; took int;
begin
  perform test_private.lsh_branch_ok(me.branch);
  docs := array(select distinct jsonb_array_elements_text(coalesce(p -> 'docs', '[]'::jsonb)));
  if coalesce(array_length(docs, 1), 0) = 0 then raise exception 'Tick at least one invoice'; end if;
  if trim(coalesce(p ->> 'vehicle', '')) = '' then raise exception 'Enter the lorry number'; end if;
  if trim(coalesce(p ->> 'driver', '')) = '' then raise exception 'Enter the driver'; end if;
  d := test_private.today();
  -- one GIO at a time per warehouse: the check below then sees what the other one took
  perform pg_advisory_xact_lock(hashtext('gio:' || me.branch));
  if exists (select 1 from unnest(docs) x where not exists (select 1 from test.lsh_invoices i where i.branch = me.branch and i.doc_no = x and i.kind = 'sale' and i.status = 'waiting')) then
    raise exception 'An invoice is no longer waiting for routing. Refresh and try again.';
  end if;
  select count(*) + 1 into n from test.lsh_gios where branch = me.branch and day = d;
  no := test_private.gio_prefix(me.branch) || '/' || to_char(d, 'DDMMYYYY') || '/' || lpad(n::text, 3, '0');
  insert into test.lsh_gios (branch, doc_no, day, vehicle, lorry_type, driver, helper, created_by)
  values (me.branch, no, d, upper(trim(p ->> 'vehicle')), trim(coalesce(p ->> 'lorryType', '')), trim(p ->> 'driver'), trim(coalesce(p ->> 'helper', '')), me.name)
  returning id into g;
  update test.lsh_invoices set status = 'gio', gio_id = g where branch = me.branch and doc_no = any (docs) and kind = 'sale' and status = 'waiting';
  get diagnostics took = row_count;
  if took <> array_length(docs, 1) then raise exception 'An invoice is no longer waiting for routing. Refresh and try again.'; end if;
  perform test_private.gio_plan(g);
  return jsonb_build_object('ok', true, 'id', g, 'docNo', no);
end $$;

-- adding invoices to a GIO waits for a GIO being made at that moment
create or replace function test.lsh_gio_edit(p_token text, p_gio uuid, p_add text[], p_remove text[])
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare g test.lsh_gios := test_private.gio_mine(p_token, p_gio); took int;
begin
  perform pg_advisory_xact_lock(hashtext('gio:' || g.branch));
  select * into g from test.lsh_gios where id = g.id;
  if g.status <> 'draft' then raise exception 'NOT ALLOWED: this GIO is already picked'; end if;
  update test.lsh_invoices set status = 'waiting', gio_id = null where gio_id = g.id and doc_no = any (coalesce(p_remove, '{}'));
  delete from test.lsh_gio_choice where gio_id = g.id and for_doc = any (coalesce(p_remove, '{}'));
  update test.lsh_invoices set status = 'gio', gio_id = g.id where branch = g.branch and kind = 'sale' and status = 'waiting' and doc_no = any (coalesce(p_add, '{}'));
  get diagnostics took = row_count;
  if took < coalesce(array_length(p_add, 1), 0) then raise exception 'An invoice is no longer waiting for routing. Refresh and try again.'; end if;
  if not exists (select 1 from test.lsh_invoices where gio_id = g.id) then raise exception 'A GIO needs at least one invoice. Cancel it instead.'; end if;
  update test.lsh_gios set printed_at = null where id = g.id;
  perform test_private.gio_plan(g.id);
  return jsonb_build_object('ok', true);
end $$;

-- picking two GIOs at once: one after the other, so the stock check of the second sees the first
create or replace function test_private.gio_pick_lock(p_branch text)
returns void language sql set search_path = '' as $$ select pg_advisory_xact_lock(hashtext('pick:' || p_branch)) $$;

do $$ declare src text; begin
  -- add the lock as the first statement of lsh_gio_pick (body otherwise unchanged)
  select pg_get_functiondef('test.lsh_gio_pick(text, uuid)'::regprocedure) into src;
  if position('gio_pick_lock' in src) = 0 then
    src := replace(src, E'begin\n  if g.status <> ''draft'' then raise exception ''NOT ALLOWED: this GIO is already picked''; end if;\n  if g.printed_at is null',
                        E'begin\n  perform test_private.gio_pick_lock(g.branch);\n  select * into g from test.lsh_gios where id = g.id;\n  if g.status <> ''draft'' then raise exception ''NOT ALLOWED: this GIO is already picked''; end if;\n  if g.printed_at is null');
    if position('gio_pick_lock' in src) = 0 then raise exception 'lsh_gio_pick: lock not added'; end if;
    execute src;
  end if;
end $$;

------------------------------------------------------------------ 3. the same report twice at once: the second one waits, then finds it already in
create or replace function test_private.sales_lock(p_branches text[])
returns void language plpgsql set search_path = '' as $$
declare b text;
begin
  foreach b in array array(select x from unnest(p_branches) x order by x) loop perform pg_advisory_xact_lock(hashtext('sales:' || b)); end loop;
end $$;

create or replace function test.lsh_upload_sales(p_token text, p_rows jsonb)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare me test.people := test_private.need_person(p_token, array['lo', 'om']);
begin
  perform test_private.lsh_branch_ok(me.branch);
  perform test_private.sales_lock(array[me.branch]);
  return test_private.sales_upload(array[me.branch], p_rows, me.name);
end $$;

create or replace function test.admin_upload_sales(p_token text, p_rows jsonb)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare u test.hq_users := test_private.hq_of(p_token); bs text[];
begin
  perform test_private.need_owner(p_token);
  bs := array(select name from test.branches where lsh_enabled);
  perform test_private.sales_lock(bs);
  return test_private.sales_upload(bs, p_rows, coalesce(u.name, 'HQ'));
end $$;

------------------------------------------------------------------ 4. sales report: cancelled after routing, unknown pack size
create or replace function test_private.sales_upload(p_branches text[], p_rows jsonb, p_by text)
returns jsonb language plpgsql set search_path = '' as $$
declare r jsonb; l jsonb; inv test.lsh_invoices; br text; dc text; kd text; cnt jsonb := '{}'::jsonb; k text; q numeric; s test.skus; u text; uq numeric; cq numeric; st text;
        n_new int; n_old int; n_ret int; n_can int;
begin
  for r in select * from jsonb_array_elements(coalesce(p_rows, '[]'::jsonb)) loop
    br := r ->> 'branch'; dc := trim(coalesce(r ->> 'doc', ''));
    if dc = '' or br is null then continue; end if;
    if not (br = any (p_branches)) then
      cnt := jsonb_set(cnt, array['skipped'], to_jsonb(coalesce((cnt ->> 'skipped')::int, 0) + 1)); continue;
    end if;
    k := br;
    if not (cnt ? k) then cnt := cnt || jsonb_build_object(k, jsonb_build_object('new', 0, 'old', 0, 'returns', 0, 'cancelled', 0)); end if;
    kd := case when upper(coalesce(r ->> 'billType', '')) = 'ZBE4' then 'return' else 'sale' end;
    if nullif(trim(coalesce(r ->> 'cancel', '')), '') is not null then
      select * into inv from test.lsh_invoices where branch = br and doc_no = dc;
      if inv.status in ('waiting', 'expected', 'gio') then
        update test.lsh_invoices set status = 'cancelled', gio_id = null where branch = br and doc_no = dc;
        if inv.gio_id is not null then
          delete from test.lsh_gio_choice where gio_id = inv.gio_id and for_doc = dc;
          if exists (select 1 from test.lsh_invoices where gio_id = inv.gio_id) then
            update test.lsh_gios set printed_at = null where id = inv.gio_id;
            perform test_private.gio_plan(inv.gio_id);
          else
            delete from test.lsh_gio_lines where gio_id = inv.gio_id;
            update test.lsh_gios set status = 'cancelled' where id = inv.gio_id;
          end if;
          cnt := jsonb_set(cnt, array[k, 'offGio'], coalesce(cnt -> k -> 'offGio', '[]'::jsonb) || to_jsonb(dc));
        end if;
        cnt := jsonb_set(cnt, array[k, 'cancelled'], to_jsonb((cnt -> k ->> 'cancelled')::int + 1));
      elsif inv.status is not null and inv.status <> 'cancelled' then
        -- already picked or gone out: the goods are moving, so the app keeps it and says so
        update test.lsh_invoices set result_note = 'Cancelled in SAP after picking' where branch = br and doc_no = dc;
        cnt := jsonb_set(cnt, array[k, 'cancelledLate'], coalesce(cnt -> k -> 'cancelledLate', '[]'::jsonb) || to_jsonb(dc));
      else
        cnt := jsonb_set(cnt, array[k, 'cancelled'], to_jsonb((cnt -> k ->> 'cancelled')::int + 1));
      end if;
      continue;
    end if;
    if exists (select 1 from test.lsh_invoices where branch = br and doc_no = dc) then
      cnt := jsonb_set(cnt, array[k, 'old'], to_jsonb((cnt -> k ->> 'old')::int + 1)); continue;
    end if;
    -- pcs per carton unknown: learn it from a PC line (Quantity pcs / CTN Qty); if a carton or box line still can't be
    -- turned into pcs, the invoice is left out and named, so HQ fills the pack size and the report is uploaded again
    for l in select * from jsonb_array_elements(coalesce(r -> 'lines', '[]'::jsonb)) loop
      insert into test.skus (code, descr) values (l ->> 'code', coalesce(l ->> 'desc', '')) on conflict (code) do nothing;
      if upper(coalesce(l ->> 'uom', '')) in ('PC', 'PCS', 'PAC', 'PCK') and abs(nullif(l ->> 'ctnQty', '')::numeric) > 0 then
        update test.skus set per = round(abs((l ->> 'qty')::numeric) / abs((l ->> 'ctnQty')::numeric))
        where code = l ->> 'code' and coalesce(per, 0) = 0 and round(abs((l ->> 'qty')::numeric) / abs((l ->> 'ctnQty')::numeric)) > 0;
      end if;
    end loop;
    if exists (select 1 from jsonb_array_elements(coalesce(r -> 'lines', '[]'::jsonb)) ln join test.skus kk on kk.code = ln ->> 'code'
               where upper(coalesce(ln ->> 'uom', '')) not in ('PC', 'PCS', 'PAC', 'PCK') and coalesce(kk.per, 0) = 0
                 and not (upper(coalesce(ln ->> 'uom', '')) = 'BOX' and coalesce(kk.per_box, 0) > 0)) then
      cnt := jsonb_set(cnt, array[k, 'noPack'], coalesce(cnt -> k -> 'noPack', '[]'::jsonb) || to_jsonb(dc || ': ' || (
        select string_agg(distinct ln ->> 'code', ', ') from jsonb_array_elements(r -> 'lines') ln join test.skus kk on kk.code = ln ->> 'code'
        where upper(coalesce(ln ->> 'uom', '')) not in ('PC', 'PCS', 'PAC', 'PCK') and coalesce(kk.per, 0) = 0)));
      continue;
    end if;
    -- an invoice already put in staging by hand (manual entry) starts as picked
    st := case when kd = 'return' then 'expected'
               when exists (select 1 from test.lsh_moves m where m.branch = br and m.doc_no = dc and m.type = 'invoice' and m.status = 'ok') then 'picked' else 'waiting' end;
    insert into test.lsh_invoices (branch, doc_no, bill_type, kind, status, cust_code, cust_name, ship_to, channel, delivery_no, so_no, cust_ref, salesman, reason, posting_date, uploaded_by, uploaded_at)
    values (br, dc, coalesce(r ->> 'billType', ''), kd, st, coalesce(r ->> 'custCode', ''), coalesce(r ->> 'custName', ''), coalesce(r ->> 'shipTo', ''),
            coalesce(r ->> 'channel', ''), coalesce(r ->> 'delivery', ''), coalesce(r ->> 'so', ''), coalesce(r ->> 'ref', ''), coalesce(r ->> 'salesman', ''),
            coalesce(r ->> 'reason', ''), nullif(r ->> 'date', '')::date, p_by, test_private.mw_now());
    for l in select * from jsonb_array_elements(coalesce(r -> 'lines', '[]'::jsonb)) loop
      insert into test.skus (code, descr) values (l ->> 'code', coalesce(l ->> 'desc', '')) on conflict (code) do nothing;
      select * into s from test.skus where code = l ->> 'code';
      u := upper(coalesce(l ->> 'uom', '')); uq := abs(nullif(l ->> 'qty', '')::numeric); cq := abs(nullif(l ->> 'ctnQty', '')::numeric);
      q := case when u in ('KAR', 'CTN', 'CAR') and s.per > 0 then uq * s.per
                when u = 'BOX' and s.per_box > 0 then uq * s.per_box
                when u in ('PC', 'PCS', 'PAC', 'PCK') then uq
                when cq is not null and s.per > 0 then round(cq * s.per)
                else uq end;
      if coalesce(q, 0) <= 0 then continue; end if;
      insert into test.lsh_invoice_lines (branch, doc_no, code, qty, uom, uom_qty, sloc)
      values (br, dc, l ->> 'code', q, u, uq, coalesce(l ->> 'sloc', ''))
      on conflict (branch, doc_no, code) do update set qty = test.lsh_invoice_lines.qty + excluded.qty, uom_qty = coalesce(test.lsh_invoice_lines.uom_qty, 0) + coalesce(excluded.uom_qty, 0);
    end loop;
    cnt := jsonb_set(cnt, array[k, case when kd = 'return' then 'returns' else 'new' end], to_jsonb((cnt -> k ->> case when kd = 'return' then 'returns' else 'new' end)::int + 1));
  end loop;
  return cnt;
end $$;


revoke all on function test_private.gio_pick_lock(text), test_private.sales_lock(text[]) from public, anon, authenticated;
do $$ declare f text; begin
  foreach f in array array['counter_start(text, text, text, text, jsonb)', 'lsh_gio_create(text, jsonb)', 'lsh_gio_edit(text, uuid, text[], text[])',
    'lsh_upload_sales(text, jsonb)', 'admin_upload_sales(text, jsonb)'] loop
    execute format('revoke all on function test.%s from public', f);
    execute format('grant execute on function test.%s to anon, authenticated', f);
  end loop;
end $$;

------------------------------------------------------------------ 5. tidy access (from the 8 Dec audit): nothing here was reachable, now it isn't granted either
revoke all on table test.daily_stop, test.holidays, test.late_saves, test.signed_copies, test.take_results from anon, authenticated;
do $$ declare f record; begin
  -- helper functions in private were executable by the public role (not reachable: anon has no use of schema test_private)
  for f in select p.oid::regprocedure s from pg_proc p join pg_namespace n on n.oid = p.pronamespace
           where n.nspname = 'private' and has_function_privilege('anon', p.oid, 'execute') loop
    execute format('revoke all on function %s from public, anon, authenticated', f.s);
  end loop;
  -- the http extension is only used by the owner to load migrations
  for f in select p.oid::regprocedure s from pg_proc p join pg_namespace n on n.oid = p.pronamespace
           where n.nspname = 'extensions' and p.proname like 'http%' loop
    execute format('revoke all on function %s from public, anon, authenticated', f.s);
  end loop;
end $$;

-- ===== 033_gio_number_plant.sql
-- 033: the GIO number starts with the warehouse's SAP plant code, so a GIO can be traced to its warehouse from the
-- number alone: 1503/SA/01122026/001 (plant / warehouse / date / trip of the day). Warehouses without a plant code
-- keep SA/01122026/001. Existing GIOs are renumbered the same way (also the GIO number kept in movement notes).
create or replace function test_private.gio_prefix(p_branch text)
returns text language sql stable set search_path = '' as $$
  select coalesce((select nullif(b.plants[1], '') || '/' from test.branches b where b.name = p_branch), '') ||
    case upper(regexp_replace(p_branch, '^NDD\s+', '', 'i'))
    when 'SHAH ALAM' then 'SA' when 'SEMENYIH' then 'SEM' when 'MELAKA' then 'ME' when 'PERAK' then 'PER' when 'PENANG' then 'PEN'
    when 'JOHOR' then 'JOH' when 'SABAH' then 'KK' when 'KENINGAU' then 'KEN' when 'KELANTAN' then 'KEL' when 'TERENGGANU' then 'TE'
    when 'KUCHING' then 'KU' when 'MIRI' then 'MI' when 'SIBU' then 'SI'
    else left(upper(regexp_replace(regexp_replace(p_branch, '^NDD\s+', '', 'i'), '[^A-Za-z]', '', 'g')), 3) end
$$;
revoke all on function test_private.gio_prefix(text) from public, anon, authenticated;

update test.lsh_moves m set note = b.plants[1] || '/' || m.note
from test.lsh_gios g join test.branches b on b.name = g.branch
where m.gio_id = g.id and m.note = g.doc_no and g.doc_no !~ '^\d{4}/' and nullif(b.plants[1], '') is not null;
update test.lsh_gios g set doc_no = b.plants[1] || '/' || g.doc_no
from test.branches b where b.name = g.branch and g.doc_no !~ '^\d{4}/' and nullif(b.plants[1], '') is not null;

-- ===== 034_lsh_recon_every_day.sql
-- 034: no day without its LSH vs SAP comparison.
-- Until now the evening MB52 skipped a warehouse whose OM had not closed the day, and when the app closed that day itself
-- the next day, no comparison was made for it (its difference only showed up mixed into the next day's).
-- Now: (1) the comparison can be built for one warehouse, (2) the app's own close of a forgotten day builds that day's
-- comparison from the evening MB52 already uploaded, (3) an OM's late close rebuilds only its own warehouse, so other
-- warehouses' comparisons (and explanations already given) are left alone.

create or replace function test_private.lsh_build_recon(p_snap uuid, p_branch text)
returns void language plpgsql set search_path = '' as $$
declare s test.snapshots; b test.branches; dy test.lsh_days; r record; prev test.lsh_recon; ex numeric; st text; rs text;
begin
  select * into s from test.snapshots where id = p_snap;
  if s.id is null then return; end if;
  for b in select * from test.branches where lsh_enabled and (p_branch is null or name = p_branch) loop
    perform test_private.lsh_autoclose(b.name);
    select * into dy from test.lsh_days where branch = b.name and day = s.snap_date and status = 'closed';
    if dy.branch is null or s.loaded_at < (s.snap_date + b.lsh_cutoff) at time zone 'Asia/Kuala_Lumpur' then continue; end if;
    delete from test.lsh_recon where branch = b.name and day = s.snap_date;
    for r in
      with l as (select c.key as code, a.key as area, (a.value #>> '{}')::numeric as q
                 from jsonb_each(dy.closing) c, jsonb_each(c.value) a where a.key in ('gs', 'bs')),
           sp as (select code, case when stype = 'bad' then 'bs' else 'gs' end as area, sum(qty) as q
                  from test.snap_stock where snap_id = s.id and branch = b.name group by 1, 2),
           k as (select code, area from l union select code, area from sp)
      select k.code, k.area, coalesce(l.q, 0) as lq, coalesce(sp.q, 0) as sq
      from k left join l using (code, area) left join sp using (code, area)
    loop
      -- invoiced up to that day, still not picked when the day closed
      ex := 0;
      if r.area = 'gs' then
        select coalesce(sum(il.qty), 0) - coalesce((select sum(m.qty) from test.lsh_moves m join test.lsh_invoices i2 on i2.branch = m.branch and i2.doc_no = m.doc_no
                   where m.branch = b.name and m.code = r.code and m.type = 'invoice' and m.status = 'ok' and m.happened_at <= dy.closed_at
                     and i2.kind = 'sale' and i2.posting_date <= s.snap_date and i2.status <> 'cancelled'), 0)
          into ex
        from test.lsh_invoice_lines il join test.lsh_invoices i on i.branch = il.branch and i.doc_no = il.doc_no
        where il.branch = b.name and il.code = r.code and i.kind = 'sale' and i.posting_date <= s.snap_date and i.status <> 'cancelled';
        ex := greatest(ex, 0);
      end if;
      select * into prev from test.lsh_recon x where x.branch = b.name and x.code = r.code and x.area = r.area and x.day < s.snap_date
        order by x.day desc limit 1;
      st := case when r.lq = r.sq then 'match'
                 when ex > 0 and r.lq - r.sq = ex then 'explained'
                 when prev.diff = r.lq - r.sq and prev.status = 'explained' then 'explained' else 'open' end;
      rs := case when r.lq <> r.sq and ex > 0 and r.lq - r.sq = ex then 'invoiced' when r.lq <> r.sq and prev.diff = r.lq - r.sq then prev.reason end;
      insert into test.lsh_recon (branch, day, code, area, lsh_q, sap_q, diff, status, reason, note, set_by_name, set_at, due_at, since_day, snap_id, expected)
      values (b.name, s.snap_date, r.code, r.area, r.lq, r.sq, r.lq - r.sq, st, rs,
        case when rs = 'invoiced' then null when r.lq <> r.sq and prev.diff = r.lq - r.sq then prev.note end,
        case when rs = 'invoiced' then 'App' when r.lq <> r.sq and prev.diff = r.lq - r.sq then prev.set_by_name end,
        case when rs = 'invoiced' then now() when r.lq <> r.sq and prev.diff = r.lq - r.sq then prev.set_at end,
        case when r.lq = r.sq then null when prev.diff = r.lq - r.sq and prev.status <> 'match' then prev.due_at else s.loaded_at + interval '24 hours' end,
        case when r.lq = r.sq then null when prev.diff = r.lq - r.sq and prev.status <> 'match' then coalesce(prev.since_day, prev.day) else s.snap_date end,
        s.id, ex);
    end loop;
  end loop;
end $$;

create or replace function test_private.lsh_build_recon(p_snap uuid)
returns void language plpgsql set search_path = '' as $$
begin
  perform test_private.lsh_build_recon(p_snap, null);
end $$;

create or replace function test_private.lsh_autoclose(p_branch text)
returns void language plpgsql set search_path = '' as $$
declare b test.branches; d date; tday date := test_private.today();
begin
  select * into b from test.branches where name = p_branch;
  if not b.lsh_enabled or b.lsh_start is null then return; end if;
  for d in select x::date from generate_series(b.lsh_start, tday - 1, interval '1 day') x
           where test_private.is_workday(p_branch, x::date)
             and not exists (select 1 from test.lsh_days y where y.branch = p_branch and y.day = x::date and y.status = 'closed') loop
    insert into test.lsh_days (branch, day, status, closed_at, closed_by_name, late, auto, closing)
    values (p_branch, d, 'closed', ((d + 1)::timestamp at time zone 'Asia/Kuala_Lumpur') - interval '1 second', 'App (not closed)', true, true,
            test_private.lsh_closing(p_branch, ((d + 1)::timestamp at time zone 'Asia/Kuala_Lumpur') - interval '1 second'))
    on conflict (branch, day) do update set status = 'closed', closed_at = excluded.closed_at, closed_by_name = excluded.closed_by_name,
      late = true, auto = true, closing = excluded.closing;
    -- the evening MB52 of that day may already be in: make that day's comparison now, for this warehouse only
    perform test_private.lsh_build_recon(s.id, p_branch) from test.snapshots s where s.snap_date = d;
  end loop;
end $$;

do $do$
declare def text;
begin
  select pg_get_functiondef('test.lsh_close_day(text, text)'::regprocedure) into def;
  if position('test_private.lsh_build_recon(s.id) from test.snapshots s where s.snap_date = d;' in def) = 0 then
    raise exception 'lsh_close_day: expected line not found';
  end if;
  execute replace(def, 'test_private.lsh_build_recon(s.id) from test.snapshots s where s.snap_date = d;',
                       'test_private.lsh_build_recon(s.id, me.branch) from test.snapshots s where s.snap_date = d;');
end $do$;

revoke all on function test_private.lsh_build_recon(uuid, text), test_private.lsh_build_recon(uuid), test_private.lsh_autoclose(text) from public, anon, authenticated;

grant all on all tables in schema test to service_role;
grant all on all sequences in schema test to service_role;
insert into test.settings (key, value) values ('env', '"test"') on conflict (key) do update set value = excluded.value;
