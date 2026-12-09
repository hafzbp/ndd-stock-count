-- 034: no day without its LSH vs SAP comparison.
-- Until now the evening MB52 skipped a warehouse whose OM had not closed the day, and when the app closed that day itself
-- the next day, no comparison was made for it (its difference only showed up mixed into the next day's).
-- Now: (1) the comparison can be built for one warehouse, (2) the app's own close of a forgotten day builds that day's
-- comparison from the evening MB52 already uploaded, (3) an OM's late close rebuilds only its own warehouse, so other
-- warehouses' comparisons (and explanations already given) are left alone.

create or replace function private.lsh_build_recon(p_snap uuid, p_branch text)
returns void language plpgsql set search_path = '' as $$
declare s public.snapshots; b public.branches; dy public.lsh_days; r record; prev public.lsh_recon; ex numeric; st text; rs text;
begin
  select * into s from public.snapshots where id = p_snap;
  if s.id is null then return; end if;
  for b in select * from public.branches where lsh_enabled and (p_branch is null or name = p_branch) loop
    perform private.lsh_autoclose(b.name);
    select * into dy from public.lsh_days where branch = b.name and day = s.snap_date and status = 'closed';
    if dy.branch is null or s.loaded_at < (s.snap_date + b.lsh_cutoff) at time zone 'Asia/Kuala_Lumpur' then continue; end if;
    delete from public.lsh_recon where branch = b.name and day = s.snap_date;
    for r in
      with l as (select c.key as code, a.key as area, (a.value #>> '{}')::numeric as q
                 from jsonb_each(dy.closing) c, jsonb_each(c.value) a where a.key in ('gs', 'bs')),
           sp as (select code, case when stype = 'bad' then 'bs' else 'gs' end as area, sum(qty) as q
                  from public.snap_stock where snap_id = s.id and branch = b.name group by 1, 2),
           k as (select code, area from l union select code, area from sp)
      select k.code, k.area, coalesce(l.q, 0) as lq, coalesce(sp.q, 0) as sq
      from k left join l using (code, area) left join sp using (code, area)
    loop
      -- invoiced up to that day, still not picked when the day closed
      ex := 0;
      if r.area = 'gs' then
        select coalesce(sum(il.qty), 0) - coalesce((select sum(m.qty) from public.lsh_moves m join public.lsh_invoices i2 on i2.branch = m.branch and i2.doc_no = m.doc_no
                   where m.branch = b.name and m.code = r.code and m.type = 'invoice' and m.status = 'ok' and m.happened_at <= dy.closed_at
                     and i2.kind = 'sale' and i2.posting_date <= s.snap_date and i2.status <> 'cancelled'), 0)
          into ex
        from public.lsh_invoice_lines il join public.lsh_invoices i on i.branch = il.branch and i.doc_no = il.doc_no
        where il.branch = b.name and il.code = r.code and i.kind = 'sale' and i.posting_date <= s.snap_date and i.status <> 'cancelled';
        ex := greatest(ex, 0);
      end if;
      select * into prev from public.lsh_recon x where x.branch = b.name and x.code = r.code and x.area = r.area and x.day < s.snap_date
        order by x.day desc limit 1;
      st := case when r.lq = r.sq then 'match'
                 when ex > 0 and r.lq - r.sq = ex then 'explained'
                 when prev.diff = r.lq - r.sq and prev.status = 'explained' then 'explained' else 'open' end;
      rs := case when r.lq <> r.sq and ex > 0 and r.lq - r.sq = ex then 'invoiced' when r.lq <> r.sq and prev.diff = r.lq - r.sq then prev.reason end;
      insert into public.lsh_recon (branch, day, code, area, lsh_q, sap_q, diff, status, reason, note, set_by_name, set_at, due_at, since_day, snap_id, expected)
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

create or replace function private.lsh_build_recon(p_snap uuid)
returns void language plpgsql set search_path = '' as $$
begin
  perform private.lsh_build_recon(p_snap, null);
end $$;

create or replace function private.lsh_autoclose(p_branch text)
returns void language plpgsql set search_path = '' as $$
declare b public.branches; d date; tday date := private.today();
begin
  select * into b from public.branches where name = p_branch;
  if not b.lsh_enabled or b.lsh_start is null then return; end if;
  for d in select x::date from generate_series(b.lsh_start, tday - 1, interval '1 day') x
           where private.is_workday(p_branch, x::date)
             and not exists (select 1 from public.lsh_days y where y.branch = p_branch and y.day = x::date and y.status = 'closed') loop
    insert into public.lsh_days (branch, day, status, closed_at, closed_by_name, late, auto, closing)
    values (p_branch, d, 'closed', ((d + 1)::timestamp at time zone 'Asia/Kuala_Lumpur') - interval '1 second', 'App (not closed)', true, true,
            private.lsh_closing(p_branch, ((d + 1)::timestamp at time zone 'Asia/Kuala_Lumpur') - interval '1 second'))
    on conflict (branch, day) do update set status = 'closed', closed_at = excluded.closed_at, closed_by_name = excluded.closed_by_name,
      late = true, auto = true, closing = excluded.closing;
    -- the evening MB52 of that day may already be in: make that day's comparison now, for this warehouse only
    perform private.lsh_build_recon(s.id, p_branch) from public.snapshots s where s.snap_date = d;
  end loop;
end $$;

do $do$
declare def text;
begin
  select pg_get_functiondef('public.lsh_close_day(text, text)'::regprocedure) into def;
  if position('private.lsh_build_recon(s.id) from public.snapshots s where s.snap_date = d;' in def) = 0 then
    raise exception 'lsh_close_day: expected line not found';
  end if;
  execute replace(def, 'private.lsh_build_recon(s.id) from public.snapshots s where s.snap_date = d;',
                       'private.lsh_build_recon(s.id, me.branch) from public.snapshots s where s.snap_date = d;');
end $do$;

revoke all on function private.lsh_build_recon(uuid, text), private.lsh_build_recon(uuid), private.lsh_autoclose(text) from public, anon, authenticated;
