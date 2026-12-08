-- 032: three things that went wrong only when two people did the same thing at the same moment
-- (found by running 12 NDDs at once on a real Postgres):
-- 1. Two phones starting the same daily count each got their own count, and the counts were added up (stock doubled).
--    A daily count now lives on one phone; a second phone is told where it is. HQ can delete it if that phone is lost.
-- 2. Two LOs ticking the same invoices at once both got a GIO; the later one took the invoices from the earlier one.
-- 3. The same sales report uploaded by two people at once failed with a database error for one of them.
-- Also from the run: an invoice cancelled in SAP after routing stayed on its GIO, and a carton line of a SKU without a
-- pack size was stored as that many single packs.

------------------------------------------------------------------ 1. one phone per daily count
create or replace function public.counter_start(p_token text, p_device text, p_branch text, p_role text, p_data jsonb)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare k text := private.need_branch(p_token, p_branch); tk public.stock_takes; s public.count_sessions; o public.count_sessions;
begin
  tk := private.take_for(p_branch);
  if k = 'branch' and tk.kind = 'monthly' and coalesce((private.setting('dcc_enabled') #>> '{}')::boolean, false)
     and (tk.status = 'draft' or (tk.status = 'closed' and coalesce(tk.closed_at, '-infinity') < now() - interval '12 hours')) then
    raise exception 'NOT OPEN: Nothing to count at % today.', p_branch;
  end if;
  if tk.status = 'draft' and k = 'branch' then raise exception 'NOT OPEN: Counting hasn''t started yet. Your admin will open it.'; end if;
  if tk.status = 'closed' and k = 'branch' then
    raise exception 'CLOSED: %', case when tk.skip_reason is not null then 'Today''s count was skipped: ' || tk.skip_reason else 'Counting is closed.' end;
  end if;
  if p_role not in ('ops', 'fin') then raise exception 'Bad role'; end if;
  if k <> 'owner' and exists (select 1 from public.count_sessions x where x.take_id = tk.id and x.device_id = p_device
       and x.branch = p_branch and x.role <> p_role and private.has_qty(x.data)) then
    raise exception 'NOT ALLOWED: this phone already has a % count for %. Ops and Finance must count on different phones so the two counts stay independent.',
      case when p_role = 'ops' then 'Finance' else 'Ops' end, p_branch;
  end if;
  if tk.kind = 'daily' and k <> 'owner' then
    perform pg_advisory_xact_lock(hashtext('count:' || tk.id || ':' || p_branch || ':' || p_role));
    select * into o from public.count_sessions x where x.take_id = tk.id and x.branch = p_branch and x.role = p_role and x.device_id <> p_device
      order by x.started_at limit 1;
    if o.id is not null then
      raise exception 'BUSY: Today''s count at % is already on another phone (%, started %). Carry on on that phone. If that phone is lost, ask HQ to delete that count.',
        p_branch, coalesce(nullif(o.data ->> 'countedBy', ''), nullif(o.data ->> 'member', ''), 'someone'),
        to_char(o.started_at at time zone 'Asia/Kuala_Lumpur', 'HH24:MI');
    end if;
  end if;
  insert into public.count_sessions (take_id, device_id, branch, role, data)
  values (tk.id, p_device, p_branch, p_role, coalesce(p_data, '{}'::jsonb))
  on conflict (take_id, device_id, branch, role) do update
    set data = public.count_sessions.data || jsonb_build_object('member', excluded.data -> 'member', 'names', excluded.data -> 'names', 'countedBy', excluded.data -> 'countedBy'),
        updated_at = now()
  returning * into s;
  return private.session_json(s);
end $$;

------------------------------------------------------------------ 2. a GIO takes only invoices still waiting, checked under the lock
create or replace function public.lsh_gio_create(p_token text, p jsonb)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare me public.people := private.need_person(p_token, array['lo', 'om']); g uuid; d date; n int; no text; docs text[]; took int;
begin
  perform private.lsh_branch_ok(me.branch);
  docs := array(select distinct jsonb_array_elements_text(coalesce(p -> 'docs', '[]'::jsonb)));
  if coalesce(array_length(docs, 1), 0) = 0 then raise exception 'Tick at least one invoice'; end if;
  if trim(coalesce(p ->> 'vehicle', '')) = '' then raise exception 'Enter the lorry number'; end if;
  if trim(coalesce(p ->> 'driver', '')) = '' then raise exception 'Enter the driver'; end if;
  d := private.today();
  -- one GIO at a time per warehouse: the check below then sees what the other one took
  perform pg_advisory_xact_lock(hashtext('gio:' || me.branch));
  if exists (select 1 from unnest(docs) x where not exists (select 1 from public.lsh_invoices i where i.branch = me.branch and i.doc_no = x and i.kind = 'sale' and i.status = 'waiting')) then
    raise exception 'An invoice is no longer waiting for routing. Refresh and try again.';
  end if;
  select count(*) + 1 into n from public.lsh_gios where branch = me.branch and day = d;
  no := private.gio_prefix(me.branch) || '/' || to_char(d, 'DDMMYYYY') || '/' || lpad(n::text, 3, '0');
  insert into public.lsh_gios (branch, doc_no, day, vehicle, lorry_type, driver, helper, created_by)
  values (me.branch, no, d, upper(trim(p ->> 'vehicle')), trim(coalesce(p ->> 'lorryType', '')), trim(p ->> 'driver'), trim(coalesce(p ->> 'helper', '')), me.name)
  returning id into g;
  update public.lsh_invoices set status = 'gio', gio_id = g where branch = me.branch and doc_no = any (docs) and kind = 'sale' and status = 'waiting';
  get diagnostics took = row_count;
  if took <> array_length(docs, 1) then raise exception 'An invoice is no longer waiting for routing. Refresh and try again.'; end if;
  perform private.gio_plan(g);
  return jsonb_build_object('ok', true, 'id', g, 'docNo', no);
end $$;

-- adding invoices to a GIO waits for a GIO being made at that moment
create or replace function public.lsh_gio_edit(p_token text, p_gio uuid, p_add text[], p_remove text[])
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare g public.lsh_gios := private.gio_mine(p_token, p_gio); took int;
begin
  perform pg_advisory_xact_lock(hashtext('gio:' || g.branch));
  select * into g from public.lsh_gios where id = g.id;
  if g.status <> 'draft' then raise exception 'NOT ALLOWED: this GIO is already picked'; end if;
  update public.lsh_invoices set status = 'waiting', gio_id = null where gio_id = g.id and doc_no = any (coalesce(p_remove, '{}'));
  delete from public.lsh_gio_choice where gio_id = g.id and for_doc = any (coalesce(p_remove, '{}'));
  update public.lsh_invoices set status = 'gio', gio_id = g.id where branch = g.branch and kind = 'sale' and status = 'waiting' and doc_no = any (coalesce(p_add, '{}'));
  get diagnostics took = row_count;
  if took < coalesce(array_length(p_add, 1), 0) then raise exception 'An invoice is no longer waiting for routing. Refresh and try again.'; end if;
  if not exists (select 1 from public.lsh_invoices where gio_id = g.id) then raise exception 'A GIO needs at least one invoice. Cancel it instead.'; end if;
  update public.lsh_gios set printed_at = null where id = g.id;
  perform private.gio_plan(g.id);
  return jsonb_build_object('ok', true);
end $$;

-- picking two GIOs at once: one after the other, so the stock check of the second sees the first
create or replace function private.gio_pick_lock(p_branch text)
returns void language sql set search_path = '' as $$ select pg_advisory_xact_lock(hashtext('pick:' || p_branch)) $$;

do $$ declare src text; begin
  -- add the lock as the first statement of lsh_gio_pick (body otherwise unchanged)
  select pg_get_functiondef('public.lsh_gio_pick(text, uuid)'::regprocedure) into src;
  if position('gio_pick_lock' in src) = 0 then
    src := replace(src, E'begin\n  if g.status <> ''draft'' then raise exception ''NOT ALLOWED: this GIO is already picked''; end if;\n  if g.printed_at is null',
                        E'begin\n  perform private.gio_pick_lock(g.branch);\n  select * into g from public.lsh_gios where id = g.id;\n  if g.status <> ''draft'' then raise exception ''NOT ALLOWED: this GIO is already picked''; end if;\n  if g.printed_at is null');
    if position('gio_pick_lock' in src) = 0 then raise exception 'lsh_gio_pick: lock not added'; end if;
    execute src;
  end if;
end $$;

------------------------------------------------------------------ 3. the same report twice at once: the second one waits, then finds it already in
create or replace function private.sales_lock(p_branches text[])
returns void language plpgsql set search_path = '' as $$
declare b text;
begin
  foreach b in array array(select x from unnest(p_branches) x order by x) loop perform pg_advisory_xact_lock(hashtext('sales:' || b)); end loop;
end $$;

create or replace function public.lsh_upload_sales(p_token text, p_rows jsonb)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare me public.people := private.need_person(p_token, array['lo', 'om']);
begin
  perform private.lsh_branch_ok(me.branch);
  perform private.sales_lock(array[me.branch]);
  return private.sales_upload(array[me.branch], p_rows, me.name);
end $$;

create or replace function public.admin_upload_sales(p_token text, p_rows jsonb)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare u public.hq_users := private.hq_of(p_token); bs text[];
begin
  perform private.need_owner(p_token);
  bs := array(select name from public.branches where lsh_enabled);
  perform private.sales_lock(bs);
  return private.sales_upload(bs, p_rows, coalesce(u.name, 'HQ'));
end $$;

------------------------------------------------------------------ 4. sales report: cancelled after routing, unknown pack size
create or replace function private.sales_upload(p_branches text[], p_rows jsonb, p_by text)
returns jsonb language plpgsql set search_path = '' as $$
declare r jsonb; l jsonb; inv public.lsh_invoices; br text; dc text; kd text; cnt jsonb := '{}'::jsonb; k text; q numeric; s public.skus; u text; uq numeric; cq numeric; st text;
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
      select * into inv from public.lsh_invoices where branch = br and doc_no = dc;
      if inv.status in ('waiting', 'expected', 'gio') then
        update public.lsh_invoices set status = 'cancelled', gio_id = null where branch = br and doc_no = dc;
        if inv.gio_id is not null then
          delete from public.lsh_gio_choice where gio_id = inv.gio_id and for_doc = dc;
          if exists (select 1 from public.lsh_invoices where gio_id = inv.gio_id) then
            update public.lsh_gios set printed_at = null where id = inv.gio_id;
            perform private.gio_plan(inv.gio_id);
          else
            delete from public.lsh_gio_lines where gio_id = inv.gio_id;
            update public.lsh_gios set status = 'cancelled' where id = inv.gio_id;
          end if;
          cnt := jsonb_set(cnt, array[k, 'offGio'], coalesce(cnt -> k -> 'offGio', '[]'::jsonb) || to_jsonb(dc));
        end if;
        cnt := jsonb_set(cnt, array[k, 'cancelled'], to_jsonb((cnt -> k ->> 'cancelled')::int + 1));
      elsif inv.status is not null and inv.status <> 'cancelled' then
        -- already picked or gone out: the goods are moving, so the app keeps it and says so
        update public.lsh_invoices set result_note = 'Cancelled in SAP after picking' where branch = br and doc_no = dc;
        cnt := jsonb_set(cnt, array[k, 'cancelledLate'], coalesce(cnt -> k -> 'cancelledLate', '[]'::jsonb) || to_jsonb(dc));
      else
        cnt := jsonb_set(cnt, array[k, 'cancelled'], to_jsonb((cnt -> k ->> 'cancelled')::int + 1));
      end if;
      continue;
    end if;
    if exists (select 1 from public.lsh_invoices where branch = br and doc_no = dc) then
      cnt := jsonb_set(cnt, array[k, 'old'], to_jsonb((cnt -> k ->> 'old')::int + 1)); continue;
    end if;
    -- pcs per carton unknown: learn it from a PC line (Quantity pcs / CTN Qty); if a carton or box line still can't be
    -- turned into pcs, the invoice is left out and named, so HQ fills the pack size and the report is uploaded again
    for l in select * from jsonb_array_elements(coalesce(r -> 'lines', '[]'::jsonb)) loop
      insert into public.skus (code, descr) values (l ->> 'code', coalesce(l ->> 'desc', '')) on conflict (code) do nothing;
      if upper(coalesce(l ->> 'uom', '')) in ('PC', 'PCS', 'PAC', 'PCK') and abs(nullif(l ->> 'ctnQty', '')::numeric) > 0 then
        update public.skus set per = round(abs((l ->> 'qty')::numeric) / abs((l ->> 'ctnQty')::numeric))
        where code = l ->> 'code' and coalesce(per, 0) = 0 and round(abs((l ->> 'qty')::numeric) / abs((l ->> 'ctnQty')::numeric)) > 0;
      end if;
    end loop;
    if exists (select 1 from jsonb_array_elements(coalesce(r -> 'lines', '[]'::jsonb)) ln join public.skus kk on kk.code = ln ->> 'code'
               where upper(coalesce(ln ->> 'uom', '')) not in ('PC', 'PCS', 'PAC', 'PCK') and coalesce(kk.per, 0) = 0
                 and not (upper(coalesce(ln ->> 'uom', '')) = 'BOX' and coalesce(kk.per_box, 0) > 0)) then
      cnt := jsonb_set(cnt, array[k, 'noPack'], coalesce(cnt -> k -> 'noPack', '[]'::jsonb) || to_jsonb(dc || ': ' || (
        select string_agg(distinct ln ->> 'code', ', ') from jsonb_array_elements(r -> 'lines') ln join public.skus kk on kk.code = ln ->> 'code'
        where upper(coalesce(ln ->> 'uom', '')) not in ('PC', 'PCS', 'PAC', 'PCK') and coalesce(kk.per, 0) = 0)));
      continue;
    end if;
    -- an invoice already put in staging by hand (manual entry) starts as picked
    st := case when kd = 'return' then 'expected'
               when exists (select 1 from public.lsh_moves m where m.branch = br and m.doc_no = dc and m.type = 'invoice' and m.status = 'ok') then 'picked' else 'waiting' end;
    insert into public.lsh_invoices (branch, doc_no, bill_type, kind, status, cust_code, cust_name, ship_to, channel, delivery_no, so_no, cust_ref, salesman, reason, posting_date, uploaded_by, uploaded_at)
    values (br, dc, coalesce(r ->> 'billType', ''), kd, st, coalesce(r ->> 'custCode', ''), coalesce(r ->> 'custName', ''), coalesce(r ->> 'shipTo', ''),
            coalesce(r ->> 'channel', ''), coalesce(r ->> 'delivery', ''), coalesce(r ->> 'so', ''), coalesce(r ->> 'ref', ''), coalesce(r ->> 'salesman', ''),
            coalesce(r ->> 'reason', ''), nullif(r ->> 'date', '')::date, p_by, private.mw_now());
    for l in select * from jsonb_array_elements(coalesce(r -> 'lines', '[]'::jsonb)) loop
      insert into public.skus (code, descr) values (l ->> 'code', coalesce(l ->> 'desc', '')) on conflict (code) do nothing;
      select * into s from public.skus where code = l ->> 'code';
      u := upper(coalesce(l ->> 'uom', '')); uq := abs(nullif(l ->> 'qty', '')::numeric); cq := abs(nullif(l ->> 'ctnQty', '')::numeric);
      q := case when u in ('KAR', 'CTN', 'CAR') and s.per > 0 then uq * s.per
                when u = 'BOX' and s.per_box > 0 then uq * s.per_box
                when u in ('PC', 'PCS', 'PAC', 'PCK') then uq
                when cq is not null and s.per > 0 then round(cq * s.per)
                else uq end;
      if coalesce(q, 0) <= 0 then continue; end if;
      insert into public.lsh_invoice_lines (branch, doc_no, code, qty, uom, uom_qty, sloc)
      values (br, dc, l ->> 'code', q, u, uq, coalesce(l ->> 'sloc', ''))
      on conflict (branch, doc_no, code) do update set qty = public.lsh_invoice_lines.qty + excluded.qty, uom_qty = coalesce(public.lsh_invoice_lines.uom_qty, 0) + coalesce(excluded.uom_qty, 0);
    end loop;
    cnt := jsonb_set(cnt, array[k, case when kd = 'return' then 'returns' else 'new' end], to_jsonb((cnt -> k ->> case when kd = 'return' then 'returns' else 'new' end)::int + 1));
  end loop;
  return cnt;
end $$;


revoke all on function private.gio_pick_lock(text), private.sales_lock(text[]) from public, anon, authenticated;
do $$ declare f text; begin
  foreach f in array array['counter_start(text, text, text, text, jsonb)', 'lsh_gio_create(text, jsonb)', 'lsh_gio_edit(text, uuid, text[], text[])',
    'lsh_upload_sales(text, jsonb)', 'admin_upload_sales(text, jsonb)'] loop
    execute format('revoke all on function public.%s from public', f);
    execute format('grant execute on function public.%s to anon, authenticated', f);
  end loop;
end $$;

------------------------------------------------------------------ 5. tidy access (from the 8 Dec audit): nothing here was reachable, now it isn't granted either
revoke all on table public.daily_stop, public.holidays, public.late_saves, public.signed_copies, public.take_results from anon, authenticated;
do $$ declare f record; begin
  -- helper functions in private were executable by the public role (not reachable: anon has no use of schema private)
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
