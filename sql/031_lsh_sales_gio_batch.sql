-- 031: LSH by batch, SAP sales report, GIO (one lorry trip), itinerary result, returns, aging.
-- * Every movement carries a batch = expiry month (YYYY-MM, '' when unknown). Stock in is entered with its batch,
--   stock out is taken FEFO (earliest expiry first) unless a batch is chosen. Daily counts move stock between
--   batches when the shelf shows a different split (type batch_fix), so the batches follow what is really there.
-- * The LO (or HQ) uploads SAP's sales report: invoices (ZBE1) wait for routing, credit notes (ZBE4) wait to be received.
-- * A GIO groups invoices for one lorry trip. Its pick list is planned FEFO per SKU and can be changed per line or
--   per invoice before printing (a store asking for a newer batch). Picking moves good stock to staging, loading
--   takes the trip out, the itinerary result brings failed deliveries back to staging.

------------------------------------------------------------------ schema
alter table public.lsh_moves add column if not exists batch text not null default '';
alter table public.lsh_moves add column if not exists gio_id uuid;
alter table public.lsh_moves drop constraint if exists lsh_moves_type_check;
alter table public.lsh_moves add constraint lsh_moves_type_check check (type in ('receive', 'invoice', 'load', 'fail_back', 'reversal', 'redeliver', 'return',
  'to_bs', 'transfer_out', 'correction', 'reset', 'batch_fix'));
create index if not exists lsh_moves_branch_code_batch on public.lsh_moves (branch, code, batch);
create index if not exists lsh_moves_gio on public.lsh_moves (gio_id);

alter table public.lsh_recon add column if not exists expected numeric not null default 0;  -- invoiced in SAP, not picked yet (pcs)
alter table public.lsh_recon drop constraint if exists lsh_recon_reason_check;
alter table public.lsh_recon add constraint lsh_recon_reason_check check (reason in ('sap', 'lsh_error', 'not_recorded', 'physical', 'invoiced'));

create table if not exists public.lsh_invoices (
  branch text not null references public.branches(name) on update cascade on delete cascade,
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
create index if not exists lsh_invoices_status on public.lsh_invoices (branch, status);

create table if not exists public.lsh_invoice_lines (
  branch text not null, doc_no text not null,
  code text not null,
  qty numeric not null,                          -- pcs, always positive (a credit note's minus is in kind = return)
  uom text not null default '', uom_qty numeric, sloc text not null default '',
  primary key (branch, doc_no, code),
  foreign key (branch, doc_no) references public.lsh_invoices (branch, doc_no) on update cascade on delete cascade
);

create table if not exists public.lsh_gios (
  id uuid primary key default gen_random_uuid(),
  branch text not null references public.branches(name) on update cascade on delete cascade,
  doc_no text not null unique,                   -- SA/03122026/001, the same number on the GIO and the IR
  day date not null,
  vehicle text not null default '', lorry_type text not null default '', driver text not null default '', helper text not null default '',
  status text not null default 'draft' check (status in ('draft', 'picked', 'loaded', 'back', 'cancelled')),
  printed_at timestamptz, picked_at timestamptz, loaded_at timestamptz, back_at timestamptz,
  km_start numeric, km_end numeric,
  created_by text not null default '', created_at timestamptz not null default now()
);
create index if not exists lsh_gios_branch_day on public.lsh_gios (branch, day);

-- batch choices made on the preview: for one SKU, the whole line (for_doc '') or one invoice's quantity
create table if not exists public.lsh_gio_choice (
  gio_id uuid not null references public.lsh_gios(id) on delete cascade,
  code text not null, for_doc text not null default '', batch text not null, reason text not null,
  by_name text not null default '', at timestamptz not null default now(),
  primary key (gio_id, code, for_doc)
);

-- the pick list as printed: SKU, batch, quantity (pcs); for_doc set when the line is for one invoice only
create table if not exists public.lsh_gio_lines (
  gio_id uuid not null references public.lsh_gios(id) on delete cascade,
  code text not null, batch text not null default '', for_doc text not null default '', qty numeric not null,
  reason text not null default '', short numeric not null default 0,   -- short: not enough stock in that batch when planned
  primary key (gio_id, code, batch, for_doc)
);

do $$ declare t text; begin
  foreach t in array array['lsh_invoices', 'lsh_invoice_lines', 'lsh_gios', 'lsh_gio_choice', 'lsh_gio_lines'] loop
    execute format('alter table public.%I enable row level security', t);
    execute format('revoke all on public.%I from anon, authenticated', t);
  end loop;
end $$;

------------------------------------------------------------------ batch helpers
create or replace function private.batch_key(b text)
returns text language sql immutable set search_path = '' as $$
  -- FEFO order: known expiry months first, earliest first; unknown batches last
  select case when coalesce(b, '') ~ '^\d{4}-\d{2}' then left(b, 7) else '9999-99' end
$$;

create or replace function private.months_left(b text, d date)
returns int language sql immutable set search_path = '' as $$
  select case when coalesce(b, '') ~ '^\d{4}-\d{2}' then
    (substr(b, 1, 4)::int - extract(year from d)::int) * 12 + substr(b, 6, 2)::int - extract(month from d)::int end
$$;

-- balance per SKU, batch and area at a moment (ok rows only)
create or replace function private.lsh_bal_b(p_branch text, p_at timestamptz)
returns table (code text, batch text, area text, qty numeric) language sql stable set search_path = '' as $$
  select code, batch, area, sum(q) from (
    select code, batch, to_area as area, qty as q from public.lsh_moves where branch = p_branch and status = 'ok' and happened_at <= p_at and to_area in ('gs', 'stg', 'bs')
    union all
    select code, batch, from_area, -qty from public.lsh_moves where branch = p_branch and status = 'ok' and happened_at <= p_at and from_area in ('gs', 'stg', 'bs')
  ) x group by code, batch, area having sum(q) <> 0
$$;

-- good stock promised to GIOs that are not picked yet, per SKU and batch
create or replace function private.lsh_reserved(p_branch text, p_skip uuid)
returns table (code text, batch text, qty numeric) language sql stable set search_path = '' as $$
  select l.code, l.batch, sum(l.qty) from public.lsh_gio_lines l join public.lsh_gios g on g.id = l.gio_id
  where g.branch = p_branch and g.status = 'draft' and g.id is distinct from p_skip group by l.code, l.batch
$$;

-- take p_qty of a SKU out of an area, FEFO, from what is free (not promised to other GIOs when p_free).
-- Whatever no batch covers comes back with batch '' (unknown) so a movement is never refused for want of a batch.
create or replace function private.fefo(p_branch text, p_code text, p_area text, p_qty numeric, p_free boolean default true, p_skip uuid default null)
returns table (batch text, qty numeric) language plpgsql stable set search_path = '' as $$
declare r record; left_q numeric := p_qty; take numeric;
begin
  for r in
    select b.batch, b.qty - case when p_free and p_area = 'gs' then coalesce((select x.qty from private.lsh_reserved(p_branch, p_skip) x where x.code = p_code and x.batch = b.batch), 0) else 0 end as free
    from private.lsh_bal_b(p_branch, private.mw_now() + interval '1 second') b
    where b.code = p_code and b.area = p_area and b.qty > 0
    order by private.batch_key(b.batch), b.batch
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
create or replace function private.lsh_stg_b(p_branch text)
returns table (doc_no text, code text, batch text, waiting numeric, failed numeric, out_q numeric) language sql stable set search_path = '' as $$
  select doc_no, code, batch,
    sum(case when type = 'invoice' then qty when type = 'load' then -qty else 0 end),
    sum(case when type = 'fail_back' then qty when type in ('reversal', 'redeliver') then -qty else 0 end),
    sum(case when type = 'load' then qty when type = 'fail_back' then -qty when type = 'redeliver' then qty else 0 end)
  from public.lsh_moves where branch = p_branch and status = 'ok' and type in ('invoice', 'load', 'fail_back', 'reversal', 'redeliver')
  group by doc_no, code, batch
$$;

-- GIO / IR number: branch prefix / DDMMYYYY / running number of the day
create or replace function private.gio_prefix(p_branch text)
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
create or replace function public.lsh_add(p_token text, p jsonb)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare me public.people := private.need_person(p_token, array['lo', 'om']); b public.branches; e uuid := gen_random_uuid();
        ty text := p ->> 'type'; doc text := trim(coalesce(p ->> 'doc', '')); ref text := trim(coalesce(p ->> 'ref', ''));
        rsn text := nullif(trim(coalesce(p ->> 'reason', '')), ''); nt text := nullif(trim(coalesce(p ->> 'note', '')), '');
        d date; hat timestamptz := private.mw_now(); l jsonb; fa text; ta text; q numeric; c text; bt text; avail numeric; dev uuid; warn jsonb := '[]'::jsonb; nb numeric;
        r record; rest numeric; inv public.lsh_invoices;
begin
  b := private.lsh_branch_ok(me.branch);
  d := private.lsh_day(me.branch);
  select device_id into dev from public.tokens where token = p_token;
  if ty not in ('receive', 'invoice', 'fail_back', 'reversal', 'redeliver', 'return', 'to_bs', 'transfer_out') then raise exception 'Unknown movement'; end if;
  if ty = 'to_bs' then
    if doc = '' and nt is null then raise exception 'Enter a reference or a note'; end if;
  elsif doc = '' then raise exception 'Enter the document number'; end if;
  if ty = 'fail_back' and (rsn is null or rsn not in ('outlet_closed', 'refused', 'wrong_item', 'no_time', 'other')) then raise exception 'Pick why it came back'; end if;
  if ty = 'reversal' and ref = '' then raise exception 'Enter the SAP reversal number'; end if;
  if jsonb_array_length(coalesce(p -> 'lines', '[]'::jsonb)) = 0 then raise exception 'Add at least one SKU'; end if;
  if p ->> 'happenedAt' is not null and d = private.today() then
    hat := least(private.mw_now(), greatest((p ->> 'happenedAt')::timestamptz, (d::timestamp at time zone 'Asia/Kuala_Lumpur')));
  end if;
  for l in select * from jsonb_array_elements(p -> 'lines') loop
    c := trim(coalesce(l ->> 'code', '')); q := (l ->> 'qty')::numeric; bt := private.month_of(trim(coalesce(l ->> 'batch', '')));
    if not exists (select 1 from public.skus where code = c) then raise exception 'Unknown SKU %', c; end if;
    if q is null or q <= 0 then raise exception 'Quantity must be more than 0 (%)', c; end if;
    if ty in ('receive', 'return') and bt !~ '^\d{4}-\d{2}$' then raise exception 'Pick the expiry month (batch) for %', c; end if;
    fa := case ty when 'receive' then 'in' when 'return' then 'in' when 'invoice' then 'gs' when 'to_bs' then 'gs' when 'transfer_out' then 'gs'
                  when 'fail_back' then 'out' else 'stg' end;
    ta := case ty when 'receive' then case when l ->> 'area' = 'bs' then 'bs' else 'gs' end
                  when 'return' then case when l ->> 'area' = 'gs' then 'gs' else 'bs' end
                  when 'invoice' then 'stg' when 'to_bs' then 'bs' when 'transfer_out' then 'out'
                  when 'fail_back' then 'stg' when 'reversal' then 'gs' else 'out' end;
    if ty = 'fail_back' then
      select coalesce(sum(out_q), 0) into avail from private.lsh_stg_b(me.branch) s where s.doc_no = doc and s.code = c;
      if q > avail then raise exception 'Only % pcs of % went out on this invoice', avail, c; end if;
      rest := q;
      for r in select s.batch, s.out_q from private.lsh_stg_b(me.branch) s where s.doc_no = doc and s.code = c and s.out_q > 0 order by private.batch_key(s.batch) desc loop
        exit when rest <= 0;
        insert into public.lsh_moves (entry_id, branch, day, type, code, batch, qty, from_area, to_area, doc_no, ref_no, reason, note, by_person, by_name, device_id, happened_at)
        values (e, me.branch, d, ty, c, r.batch, least(rest, r.out_q), fa, ta, doc, ref, rsn, nt, me.id, me.name, dev, hat);
        rest := rest - least(rest, r.out_q);
      end loop;
    elsif ty in ('reversal', 'redeliver') then
      select coalesce(sum(failed), 0) into avail from private.lsh_stg_b(me.branch) s where s.doc_no = doc and s.code = c;
      if q > avail then raise exception 'Only % pcs of % are waiting on this invoice', avail, c; end if;
      rest := q;
      for r in select s.batch, s.failed from private.lsh_stg_b(me.branch) s where s.doc_no = doc and s.code = c and s.failed > 0 order by private.batch_key(s.batch) loop
        exit when rest <= 0;
        insert into public.lsh_moves (entry_id, branch, day, type, code, batch, qty, from_area, to_area, doc_no, ref_no, reason, note, by_person, by_name, device_id, happened_at)
        values (e, me.branch, d, ty, c, r.batch, least(rest, r.failed), fa, ta, doc, ref, rsn, nt, me.id, me.name, dev, hat);
        rest := rest - least(rest, r.failed);
      end loop;
    elsif fa in ('gs', 'bs') and bt = '' then
      -- out of stock without a batch: FEFO
      for r in select * from private.fefo(me.branch, c, fa, q, false) loop
        insert into public.lsh_moves (entry_id, branch, day, type, code, batch, qty, from_area, to_area, doc_no, ref_no, reason, note, by_person, by_name, device_id, happened_at)
        values (e, me.branch, d, ty, c, r.batch, r.qty, fa, ta, doc, ref, rsn, nt, me.id, me.name, dev, hat);
      end loop;
    else
      insert into public.lsh_moves (entry_id, branch, day, type, code, batch, qty, from_area, to_area, doc_no, ref_no, reason, note, by_person, by_name, device_id, happened_at)
      values (e, me.branch, d, ty, c, bt, q, fa, ta, doc, ref, rsn, nt, me.id, me.name, dev, hat);
    end if;
    if fa in ('gs', 'bs') then
      select coalesce(sum(qty), 0) into nb from private.lsh_bal(me.branch, private.mw_now() + interval '1 second') x where x.code = c and x.area = fa;
      if nb < 0 then warn := warn || jsonb_build_object('code', c, 'area', fa, 'qty', nb); end if;
    end if;
  end loop;
  -- a credit note from the sales report is received; a manual invoice entry marks that invoice picked
  if ty = 'return' then update public.lsh_invoices set status = 'received' where branch = me.branch and doc_no = doc and kind = 'return' and status = 'expected'; end if;
  if ty = 'invoice' then update public.lsh_invoices set status = 'picked' where branch = me.branch and doc_no = doc and kind = 'sale' and status in ('waiting', 'gio'); end if;
  return jsonb_build_object('ok', true, 'entry', e, 'day', d, 'negative', warn);
end $$;

-- loading by invoice (manual staging screen): per batch
create or replace function public.lsh_load(p_token text, p_docs text[], p_qty jsonb default null)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare me public.people := private.need_person(p_token, array['lo', 'om']); e uuid := gen_random_uuid(); d date; r record; q numeric; n int := 0; dev uuid; want jsonb := '{}'::jsonb; k text; w numeric;
begin
  perform private.lsh_branch_ok(me.branch);
  d := private.lsh_day(me.branch);
  select device_id into dev from public.tokens where token = p_token;
  for r in select * from private.lsh_stg_b(me.branch) s where s.doc_no = any (p_docs) and s.waiting > 0 order by s.doc_no, s.code, private.batch_key(s.batch) loop
    k := r.doc_no || '|' || r.code;
    if not (want ? k) then
      w := coalesce((p_qty -> r.doc_no ->> r.code)::numeric, (select sum(waiting) from private.lsh_stg_b(me.branch) x where x.doc_no = r.doc_no and x.code = r.code));
      if w > (select sum(waiting) from private.lsh_stg_b(me.branch) x where x.doc_no = r.doc_no and x.code = r.code) then raise exception 'Only % pcs of % wait on invoice %', r.waiting, r.code, r.doc_no; end if;
      want := want || jsonb_build_object(k, w);
    end if;
    q := least(r.waiting, (want ->> k)::numeric);
    if q > 0 then
      insert into public.lsh_moves (entry_id, branch, day, type, code, batch, qty, from_area, to_area, doc_no, by_person, by_name, device_id, happened_at)
      values (e, me.branch, d, 'load', r.code, r.batch, q, 'stg', 'out', r.doc_no, me.id, me.name, dev, private.mw_now());
      want := want || jsonb_build_object(k, (want ->> k)::numeric - q);
      n := n + 1;
    end if;
  end loop;
  if n = 0 then raise exception 'Nothing waits to be loaded on these invoices'; end if;
  update public.lsh_invoices set status = 'loaded' where branch = me.branch and doc_no = any (p_docs) and kind = 'sale' and status in ('waiting', 'gio', 'picked');
  return jsonb_build_object('ok', true, 'entry', e, 'lines', n);
end $$;

-- corrections may name a batch (optional)
create or replace function public.lsh_correct(p_token text, p jsonb)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare me public.people := private.need_person(p_token, array['lo', 'om', 'sup', 'admin']); e uuid := gen_random_uuid(); d date; l jsonb; q numeric; a text; c text; dev uuid;
        rsn text := nullif(trim(coalesce(p ->> 'reason', '')), ''); fx uuid := nullif(p ->> 'fixes', '')::uuid;
begin
  perform private.lsh_branch_ok(me.branch);
  if rsn is null then raise exception 'Say why it needs correcting'; end if;
  if jsonb_array_length(coalesce(p -> 'lines', '[]'::jsonb)) = 0 then raise exception 'Add at least one line'; end if;
  if fx is not null and not exists (select 1 from public.lsh_moves where entry_id = fx and branch = me.branch) then raise exception 'Entry not found'; end if;
  d := private.lsh_day(me.branch);
  select device_id into dev from public.tokens where token = p_token;
  for l in select * from jsonb_array_elements(p -> 'lines') loop
    c := trim(coalesce(l ->> 'code', '')); q := (l ->> 'qty')::numeric; a := l ->> 'area';
    if not exists (select 1 from public.skus where code = c) then raise exception 'Unknown SKU %', c; end if;
    if a not in ('gs', 'stg', 'bs') or q is null or q = 0 then raise exception 'Each line needs an area and a quantity'; end if;
    insert into public.lsh_moves (entry_id, branch, day, type, code, batch, qty, from_area, to_area, doc_no, reason, by_person, by_name, device_id, happened_at, status, fixes_entry)
    values (e, me.branch, d, 'correction', c, private.month_of(trim(coalesce(l ->> 'batch', ''))), abs(q), case when q > 0 then 'in' else a end, case when q > 0 then a else 'out' end,
            coalesce(nullif(trim(p ->> 'doc'), ''), ''), rsn, me.id, me.name, dev, private.mw_now(), 'pending', fx);
  end loop;
  return jsonb_build_object('ok', true, 'entry', e);
end $$;

------------------------------------------------------------------ sales report
-- rows: [{doc, billType, cancel, branch, custCode, custName, shipTo, channel, delivery, so, ref, salesman, reason, date,
--         lines: [{code, desc, qty, uom, ctnQty, sloc}]}] (one per billing number; the app groups the Excel lines)
-- Lines are stored in pcs: KAR x pcs/carton, BOX x pcs/box, PC as is; when the master has no pack size, CTN Qty x pcs/carton.
create or replace function private.sales_upload(p_branches text[], p_rows jsonb, p_by text)
returns jsonb language plpgsql set search_path = '' as $$
declare r jsonb; l jsonb; br text; dc text; kd text; cnt jsonb := '{}'::jsonb; k text; q numeric; s public.skus; u text; uq numeric; cq numeric; st text;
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
      update public.lsh_invoices set status = 'cancelled' where branch = br and doc_no = dc and status in ('waiting', 'expected');
      cnt := jsonb_set(cnt, array[k, 'cancelled'], to_jsonb((cnt -> k ->> 'cancelled')::int + 1));
      continue;
    end if;
    if exists (select 1 from public.lsh_invoices where branch = br and doc_no = dc) then
      cnt := jsonb_set(cnt, array[k, 'old'], to_jsonb((cnt -> k ->> 'old')::int + 1)); continue;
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

-- the warehouse uploads for its own warehouse; other warehouses' lines in the same file are skipped
create or replace function public.lsh_upload_sales(p_token text, p_rows jsonb)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare me public.people := private.need_person(p_token, array['lo', 'om']);
begin
  perform private.lsh_branch_ok(me.branch);
  return private.sales_upload(array[me.branch], p_rows, me.name);
end $$;

-- HQ uploads once for every warehouse with LSH switched on
create or replace function public.admin_upload_sales(p_token text, p_rows jsonb)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare u public.hq_users := private.hq_of(p_token);
begin
  perform private.need_owner(p_token);
  return private.sales_upload(array(select name from public.branches where lsh_enabled), p_rows, coalesce(u.name, 'HQ'));
end $$;

create or replace function private.inv_json(p_branch text, p_where text)
returns jsonb language sql stable set search_path = '' as $$
  select coalesce(jsonb_agg(jsonb_build_object('doc', i.doc_no, 'kind', i.kind, 'status', i.status, 'billType', i.bill_type,
      'custCode', i.cust_code, 'cust', i.cust_name, 'channel', i.channel, 'date', i.posting_date, 'reason', i.reason, 'gio', i.gio_id,
      'uploadedAt', i.uploaded_at,
      'lines', (select coalesce(jsonb_agg(jsonb_build_object('code', l.code, 'qty', l.qty) order by l.code), '[]'::jsonb) from public.lsh_invoice_lines l where l.branch = i.branch and l.doc_no = i.doc_no),
      'ctn', (select round(sum(l.qty / nullif(s.per, 0)), 1) from public.lsh_invoice_lines l join public.skus s on s.code = l.code where l.branch = i.branch and l.doc_no = i.doc_no))
    order by i.posting_date, i.doc_no), '[]'::jsonb)
  from public.lsh_invoices i where i.branch = p_branch and i.status = p_where
$$;

-- invoices waiting for a lorry and credit notes waiting to be received
create or replace function public.lsh_sales(p_token text)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare me public.people := private.need_person(p_token);
begin
  return jsonb_build_object('waiting', private.inv_json(me.branch, 'waiting'), 'returns', private.inv_json(me.branch, 'expected'),
    'lastUpload', (select max(uploaded_at) from public.lsh_invoices where branch = me.branch));
end $$;

------------------------------------------------------------------ GIO
-- plan the pick list: per SKU the total of its invoices; choices first (one invoice, then the whole line), the rest FEFO
create or replace function private.gio_plan(p_gio uuid)
returns void language plpgsql set search_path = '' as $$
declare g public.lsh_gios; r record; ch record; need numeric; f record; free numeric; take numeric;
begin
  select * into g from public.lsh_gios where id = p_gio;
  delete from public.lsh_gio_lines where gio_id = p_gio;
  for r in select l.code, sum(l.qty) as qty from public.lsh_invoice_lines l join public.lsh_invoices i on i.branch = l.branch and i.doc_no = l.doc_no
           where i.gio_id = p_gio group by l.code loop
    need := r.qty;
    -- one invoice gets the chosen batch for its own quantity of this SKU
    for ch in select c.*, (select sum(l.qty) from public.lsh_invoice_lines l where l.branch = g.branch and l.doc_no = c.for_doc and l.code = c.code) as q
              from public.lsh_gio_choice c where c.gio_id = p_gio and c.code = r.code and c.for_doc <> '' loop
      if ch.q is null then continue; end if;
      select coalesce(sum(b.qty), 0) - coalesce((select x.qty from private.lsh_reserved(g.branch, p_gio) x where x.code = r.code and x.batch = ch.batch), 0)
             - coalesce((select sum(x.qty) from public.lsh_gio_lines x where x.gio_id = p_gio and x.code = r.code and x.batch = ch.batch), 0)
        into free from private.lsh_bal_b(g.branch, private.mw_now() + interval '1 second') b where b.code = r.code and b.batch = ch.batch and b.area = 'gs';
      insert into public.lsh_gio_lines (gio_id, code, batch, for_doc, qty, reason, short) values (p_gio, r.code, ch.batch, ch.for_doc, ch.q, ch.reason, greatest(ch.q - greatest(free, 0), 0))
      on conflict (gio_id, code, batch, for_doc) do update set qty = public.lsh_gio_lines.qty + excluded.qty;
      need := need - ch.q;
    end loop;
    if need <= 0 then continue; end if;
    -- the whole line on one batch
    select * into ch from public.lsh_gio_choice c where c.gio_id = p_gio and c.code = r.code and c.for_doc = '';
    if ch.gio_id is not null then
      select coalesce(sum(b.qty), 0) - coalesce((select x.qty from private.lsh_reserved(g.branch, p_gio) x where x.code = r.code and x.batch = ch.batch), 0)
             - coalesce((select sum(x.qty) from public.lsh_gio_lines x where x.gio_id = p_gio and x.code = r.code and x.batch = ch.batch), 0)
        into free from private.lsh_bal_b(g.branch, private.mw_now() + interval '1 second') b where b.code = r.code and b.batch = ch.batch and b.area = 'gs';
      insert into public.lsh_gio_lines (gio_id, code, batch, for_doc, qty, reason, short) values (p_gio, r.code, ch.batch, '', need, ch.reason, greatest(need - greatest(free, 0), 0))
      on conflict (gio_id, code, batch, for_doc) do update set qty = public.lsh_gio_lines.qty + excluded.qty;
      continue;
    end if;
    -- FEFO from what is free (other GIOs' plans and this GIO's chosen lines set aside)
    for f in
      select b.batch, b.qty - coalesce((select x.qty from private.lsh_reserved(g.branch, p_gio) x where x.code = r.code and x.batch = b.batch), 0)
                            - coalesce((select sum(x.qty) from public.lsh_gio_lines x where x.gio_id = p_gio and x.code = r.code and x.batch = b.batch), 0) as free
      from private.lsh_bal_b(g.branch, private.mw_now() + interval '1 second') b where b.code = r.code and b.area = 'gs' and b.qty > 0
      order by private.batch_key(b.batch), b.batch loop
      exit when need <= 0;
      if f.free <= 0 then continue; end if;
      take := least(f.free, need);
      insert into public.lsh_gio_lines (gio_id, code, batch, for_doc, qty) values (p_gio, r.code, f.batch, '', take)
      on conflict (gio_id, code, batch, for_doc) do update set qty = public.lsh_gio_lines.qty + excluded.qty;
      need := need - take;
    end loop;
    -- not enough good stock in the app: the rest is planned without a batch and shown as short
    if need > 0 then
      insert into public.lsh_gio_lines (gio_id, code, batch, for_doc, qty, short) values (p_gio, r.code, '', '', need, need)
      on conflict (gio_id, code, batch, for_doc) do update set qty = public.lsh_gio_lines.qty + excluded.qty, short = public.lsh_gio_lines.short + excluded.short;
    end if;
  end loop;
end $$;

create or replace function private.gio_mine(p_token text, p_gio uuid)
returns public.lsh_gios language plpgsql stable set search_path = '' as $$
declare me public.people := private.need_person(p_token, array['lo', 'om']); g public.lsh_gios;
begin
  select * into g from public.lsh_gios where id = p_gio and branch = me.branch;
  if g.id is null then raise exception 'GIO not found'; end if;
  return g;
end $$;

-- p: {docs: [...], vehicle, lorryType, driver, helper}
create or replace function public.lsh_gio_create(p_token text, p jsonb)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare me public.people := private.need_person(p_token, array['lo', 'om']); g uuid; d date; n int; no text; docs text[];
begin
  perform private.lsh_branch_ok(me.branch);
  docs := array(select jsonb_array_elements_text(coalesce(p -> 'docs', '[]'::jsonb)));
  if coalesce(array_length(docs, 1), 0) = 0 then raise exception 'Tick at least one invoice'; end if;
  if trim(coalesce(p ->> 'vehicle', '')) = '' then raise exception 'Enter the lorry number'; end if;
  if trim(coalesce(p ->> 'driver', '')) = '' then raise exception 'Enter the driver'; end if;
  if exists (select 1 from unnest(docs) x where not exists (select 1 from public.lsh_invoices i where i.branch = me.branch and i.doc_no = x and i.kind = 'sale' and i.status = 'waiting')) then
    raise exception 'An invoice is no longer waiting for routing. Refresh and try again.';
  end if;
  d := private.today();
  perform pg_advisory_xact_lock(hashtext('gio:' || me.branch || d));
  select count(*) + 1 into n from public.lsh_gios where branch = me.branch and day = d;
  no := private.gio_prefix(me.branch) || '/' || to_char(d, 'DDMMYYYY') || '/' || lpad(n::text, 3, '0');
  insert into public.lsh_gios (branch, doc_no, day, vehicle, lorry_type, driver, helper, created_by)
  values (me.branch, no, d, upper(trim(p ->> 'vehicle')), trim(coalesce(p ->> 'lorryType', '')), trim(p ->> 'driver'), trim(coalesce(p ->> 'helper', '')), me.name)
  returning id into g;
  update public.lsh_invoices set status = 'gio', gio_id = g where branch = me.branch and doc_no = any (docs);
  perform private.gio_plan(g);
  return jsonb_build_object('ok', true, 'id', g, 'docNo', no);
end $$;

-- add or take out invoices while the GIO is not picked
create or replace function public.lsh_gio_edit(p_token text, p_gio uuid, p_add text[], p_remove text[])
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare g public.lsh_gios := private.gio_mine(p_token, p_gio);
begin
  if g.status <> 'draft' then raise exception 'NOT ALLOWED: this GIO is already picked'; end if;
  update public.lsh_invoices set status = 'waiting', gio_id = null where gio_id = g.id and doc_no = any (coalesce(p_remove, '{}'));
  delete from public.lsh_gio_choice where gio_id = g.id and for_doc = any (coalesce(p_remove, '{}'));
  update public.lsh_invoices set status = 'gio', gio_id = g.id where branch = g.branch and kind = 'sale' and status = 'waiting' and doc_no = any (coalesce(p_add, '{}'));
  if not exists (select 1 from public.lsh_invoices where gio_id = g.id) then raise exception 'A GIO needs at least one invoice. Cancel it instead.'; end if;
  update public.lsh_gios set printed_at = null where id = g.id;
  perform private.gio_plan(g.id);
  return jsonb_build_object('ok', true);
end $$;

-- change the batch on the preview: for the whole SKU line (p_doc '') or for one invoice; p_batch null = back to FEFO
create or replace function public.lsh_gio_batch(p_token text, p_gio uuid, p_code text, p_doc text, p_batch text, p_reason text)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare me public.people := private.need_person(p_token, array['lo', 'om']); g public.lsh_gios := private.gio_mine(p_token, p_gio); bt text := private.month_of(trim(coalesce(p_batch, '')));
begin
  if g.status <> 'draft' then raise exception 'NOT ALLOWED: this GIO is already picked'; end if;
  if p_batch is null then
    delete from public.lsh_gio_choice where gio_id = g.id and code = p_code and for_doc = coalesce(p_doc, '');
  else
    if coalesce(p_reason, '') not in ('store', 'reach', 'damaged', 'other') then raise exception 'Pick why the batch changes'; end if;
    if bt !~ '^\d{4}-\d{2}$' then raise exception 'Pick a batch'; end if;
    if coalesce(p_doc, '') <> '' and not exists (select 1 from public.lsh_invoice_lines l join public.lsh_invoices i on i.branch = l.branch and i.doc_no = l.doc_no
        where i.gio_id = g.id and l.doc_no = p_doc and l.code = p_code) then raise exception 'That invoice has no % on this GIO', p_code; end if;
    insert into public.lsh_gio_choice (gio_id, code, for_doc, batch, reason, by_name) values (g.id, p_code, coalesce(p_doc, ''), bt, p_reason, me.name)
    on conflict (gio_id, code, for_doc) do update set batch = excluded.batch, reason = excluded.reason, by_name = excluded.by_name, at = now();
  end if;
  update public.lsh_gios set printed_at = null where id = g.id;
  perform private.gio_plan(g.id);
  return jsonb_build_object('ok', true);
end $$;

create or replace function public.lsh_gio_cancel(p_token text, p_gio uuid)
returns void language plpgsql volatile security definer set search_path = '' as $$
declare g public.lsh_gios := private.gio_mine(p_token, p_gio);
begin
  if g.status <> 'draft' then raise exception 'NOT ALLOWED: this GIO is already picked'; end if;
  update public.lsh_invoices set status = 'waiting', gio_id = null where gio_id = g.id;
  delete from public.lsh_gio_lines where gio_id = g.id;
  update public.lsh_gios set status = 'cancelled' where id = g.id;
end $$;

create or replace function public.lsh_gio_printed(p_token text, p_gio uuid)
returns void language plpgsql volatile security definer set search_path = '' as $$
declare g public.lsh_gios := private.gio_mine(p_token, p_gio);
begin
  if g.status <> 'draft' then raise exception 'NOT ALLOWED: this GIO is already picked'; end if;
  if g.printed_at is null then perform private.gio_plan(g.id); end if;
  if exists (select 1 from public.lsh_gio_lines where gio_id = g.id and short > 0) then raise exception 'Some lines have not enough stock in their batch. Change the batch first.'; end if;
  update public.lsh_gios set printed_at = coalesce(printed_at, now()) where id = g.id;
end $$;

-- picking done: good stock to staging per invoice and batch, following the printed lines
create or replace function public.lsh_gio_pick(p_token text, p_gio uuid)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare me public.people := private.need_person(p_token, array['lo', 'om']); g public.lsh_gios := private.gio_mine(p_token, p_gio);
        e uuid := gen_random_uuid(); d date; dev uuid; il record; pl record; need numeric; take numeric; pool jsonb := '{}'::jsonb; k text; avail numeric;
begin
  if g.status <> 'draft' then raise exception 'NOT ALLOWED: this GIO is already picked'; end if;
  if g.printed_at is null then raise exception 'Print the GIO first: the picker takes the batch printed on each line'; end if;
  d := private.lsh_day(g.branch);
  select device_id into dev from public.tokens where token = p_token;
  -- stock still there for every printed line?
  for pl in select code, batch, sum(qty) as q from public.lsh_gio_lines where gio_id = g.id group by code, batch loop
    select coalesce(sum(qty), 0) into avail from private.lsh_bal_b(g.branch, private.mw_now() + interval '1 second') b where b.code = pl.code and b.batch = pl.batch and b.area = 'gs';
    if pl.batch <> '' and avail < pl.q then raise exception 'Batch % of % has only % pcs left. Change it on the preview and print again.', pl.batch, pl.code, greatest(avail, 0); end if;
  end loop;
  -- general lines are a pool per SKU, shared by the invoices in invoice order; invoice-only lines go to their invoice
  for pl in select * from public.lsh_gio_lines where gio_id = g.id and for_doc = '' loop
    pool := jsonb_set(pool, array[pl.code], coalesce(pool -> pl.code, '{}'::jsonb) || jsonb_build_object(pl.batch, pl.qty));
  end loop;
  for il in select l.doc_no, l.code, l.qty from public.lsh_invoice_lines l join public.lsh_invoices i on i.branch = l.branch and i.doc_no = l.doc_no
            where i.gio_id = g.id order by l.doc_no, l.code loop
    need := il.qty;
    for pl in select * from public.lsh_gio_lines where gio_id = g.id and for_doc = il.doc_no and code = il.code loop
      take := least(need, pl.qty);
      insert into public.lsh_moves (entry_id, branch, day, type, code, batch, qty, from_area, to_area, doc_no, note, by_person, by_name, device_id, happened_at, gio_id)
      values (e, g.branch, d, 'invoice', il.code, pl.batch, take, 'gs', 'stg', il.doc_no, g.doc_no, me.id, me.name, dev, private.mw_now(), g.id);
      need := need - take;
    end loop;
    for k in select key from jsonb_each(coalesce(pool -> il.code, '{}'::jsonb)) order by private.batch_key(key), key loop
      exit when need <= 0;
      take := least(need, (pool -> il.code ->> k)::numeric);
      if take <= 0 then continue; end if;
      insert into public.lsh_moves (entry_id, branch, day, type, code, batch, qty, from_area, to_area, doc_no, note, by_person, by_name, device_id, happened_at, gio_id)
      values (e, g.branch, d, 'invoice', il.code, k, take, 'gs', 'stg', il.doc_no, g.doc_no, me.id, me.name, dev, private.mw_now(), g.id);
      pool := jsonb_set(pool, array[il.code, k], to_jsonb((pool -> il.code ->> k)::numeric - take));
      need := need - take;
    end loop;
  end loop;
  update public.lsh_gios set status = 'picked', picked_at = private.mw_now() where id = g.id;
  update public.lsh_invoices set status = 'picked' where gio_id = g.id;
  return jsonb_build_object('ok', true, 'entry', e);
end $$;

-- the lorry leaves with the whole GIO
create or replace function public.lsh_gio_load(p_token text, p_gio uuid)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare me public.people := private.need_person(p_token, array['lo', 'om']); g public.lsh_gios := private.gio_mine(p_token, p_gio);
        e uuid := gen_random_uuid(); d date; dev uuid; r record; n int := 0;
begin
  if g.status <> 'picked' then raise exception 'NOT ALLOWED: confirm picking first'; end if;
  d := private.lsh_day(g.branch);
  select device_id into dev from public.tokens where token = p_token;
  for r in select s.* from private.lsh_stg_b(g.branch) s join public.lsh_invoices i on i.branch = g.branch and i.doc_no = s.doc_no
           where i.gio_id = g.id and s.waiting > 0 loop
    insert into public.lsh_moves (entry_id, branch, day, type, code, batch, qty, from_area, to_area, doc_no, note, by_person, by_name, device_id, happened_at, gio_id)
    values (e, g.branch, d, 'load', r.code, r.batch, r.waiting, 'stg', 'out', r.doc_no, g.doc_no, me.id, me.name, dev, private.mw_now(), g.id);
    n := n + 1;
  end loop;
  update public.lsh_gios set status = 'loaded', loaded_at = private.mw_now() where id = g.id;
  update public.lsh_invoices set status = 'loaded' where gio_id = g.id;
  return jsonb_build_object('ok', true, 'lines', n);
end $$;

-- the itinerary result. p: {kmStart, kmEnd, results: [{doc, status: delivered|failed|partial, reason, lines: [{code, qty}] (partial: what came back)}]}
create or replace function public.lsh_gio_back(p_token text, p_gio uuid, p jsonb)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare me public.people := private.need_person(p_token, array['lo', 'om']); g public.lsh_gios := private.gio_mine(p_token, p_gio);
        e uuid := gen_random_uuid(); d date; dev uuid; x jsonb; l jsonb; st text; rsn text; r record; rest numeric; q numeric; failed int := 0; tot int := 0;
begin
  if g.status <> 'loaded' then raise exception 'NOT ALLOWED: the lorry has not left yet'; end if;
  if (p ->> 'kmStart') is not null and (p ->> 'kmEnd') is not null and (p ->> 'kmEnd')::numeric < (p ->> 'kmStart')::numeric then raise exception 'KM end is lower than KM start'; end if;
  d := private.lsh_day(g.branch);
  select device_id into dev from public.tokens where token = p_token;
  for x in select * from jsonb_array_elements(coalesce(p -> 'results', '[]'::jsonb)) loop
    st := x ->> 'status'; rsn := nullif(x ->> 'reason', '');
    if not exists (select 1 from public.lsh_invoices where gio_id = g.id and doc_no = x ->> 'doc') then raise exception 'Invoice % is not on this GIO', x ->> 'doc'; end if;
    if st not in ('delivered', 'failed', 'partial') then raise exception 'Pick a result for invoice %', x ->> 'doc'; end if;
    if st <> 'delivered' and (rsn is null or rsn not in ('outlet_closed', 'refused', 'wrong_item', 'no_time', 'other')) then raise exception 'Pick why invoice % came back', x ->> 'doc'; end if;
    tot := tot + 1;
    if st = 'failed' then
      failed := failed + 1;
      for r in select s.* from private.lsh_stg_b(g.branch) s where s.doc_no = x ->> 'doc' and s.out_q > 0 loop
        insert into public.lsh_moves (entry_id, branch, day, type, code, batch, qty, from_area, to_area, doc_no, reason, note, by_person, by_name, device_id, happened_at, gio_id)
        values (e, g.branch, d, 'fail_back', r.code, r.batch, r.out_q, 'out', 'stg', r.doc_no, rsn, g.doc_no, me.id, me.name, dev, private.mw_now(), g.id);
      end loop;
    elsif st = 'partial' then
      for l in select * from jsonb_array_elements(coalesce(x -> 'lines', '[]'::jsonb)) loop
        q := (l ->> 'qty')::numeric; rest := q;
        if q is null or q <= 0 then continue; end if;
        if q > (select coalesce(sum(out_q), 0) from private.lsh_stg_b(g.branch) s where s.doc_no = x ->> 'doc' and s.code = l ->> 'code') then
          raise exception 'More of % came back than went out on invoice %', l ->> 'code', x ->> 'doc';
        end if;
        for r in select s.* from private.lsh_stg_b(g.branch) s where s.doc_no = x ->> 'doc' and s.code = l ->> 'code' and s.out_q > 0 order by private.batch_key(s.batch) desc loop
          exit when rest <= 0;
          insert into public.lsh_moves (entry_id, branch, day, type, code, batch, qty, from_area, to_area, doc_no, reason, note, by_person, by_name, device_id, happened_at, gio_id)
          values (e, g.branch, d, 'fail_back', r.code, r.batch, least(rest, r.out_q), 'out', 'stg', r.doc_no, rsn, g.doc_no, me.id, me.name, dev, private.mw_now(), g.id);
          rest := rest - least(rest, r.out_q);
        end loop;
      end loop;
    end if;
    update public.lsh_invoices set status = st, result_note = rsn where gio_id = g.id and doc_no = x ->> 'doc';
  end loop;
  if exists (select 1 from public.lsh_invoices where gio_id = g.id and status = 'loaded') then raise exception 'Give a result for every invoice on this GIO'; end if;
  update public.lsh_gios set status = 'back', back_at = private.mw_now(), km_start = nullif(p ->> 'kmStart', '')::numeric, km_end = nullif(p ->> 'kmEnd', '')::numeric where id = g.id;
  return jsonb_build_object('ok', true, 'invoices', tot, 'failed', failed);
end $$;

-- everything one GIO needs on screen and on paper
create or replace function private.gio_json(p_gio uuid)
returns jsonb language sql stable set search_path = '' as $$
  select jsonb_build_object('id', g.id, 'docNo', g.doc_no, 'branch', g.branch, 'day', g.day, 'status', g.status,
    'vehicle', g.vehicle, 'lorryType', g.lorry_type, 'driver', g.driver, 'helper', g.helper, 'createdBy', g.created_by,
    'printedAt', g.printed_at, 'pickedAt', g.picked_at, 'loadedAt', g.loaded_at, 'backAt', g.back_at, 'kmStart', g.km_start, 'kmEnd', g.km_end,
    'today', private.today(),
    'skus', (select coalesce(jsonb_object_agg(k.code, jsonb_build_object('desc', k.descr, 'per', k.per, 'perBox', k.per_box)), '{}'::jsonb) from public.skus k
             where k.code in (select l.code from public.lsh_gio_lines l where l.gio_id = g.id
                              union select il.code from public.lsh_invoice_lines il join public.lsh_invoices i on i.branch = il.branch and i.doc_no = il.doc_no where i.gio_id = g.id)),
    'invoices', (select coalesce(jsonb_agg(jsonb_build_object('doc', i.doc_no, 'custCode', i.cust_code, 'cust', i.cust_name, 'channel', i.channel, 'status', i.status, 'reason', i.result_note,
        'lines', (select coalesce(jsonb_agg(jsonb_build_object('code', l.code, 'qty', l.qty, 'uom', l.uom, 'uomQty', l.uom_qty) order by l.code), '[]'::jsonb)
                  from public.lsh_invoice_lines l where l.branch = i.branch and l.doc_no = i.doc_no)) order by i.doc_no), '[]'::jsonb)
      from public.lsh_invoices i where i.gio_id = g.id),
    'lines', (select coalesce(jsonb_agg(jsonb_build_object('code', l.code, 'batch', l.batch, 'forDoc', l.for_doc, 'qty', l.qty, 'reason', l.reason, 'short', l.short,
        'monthsLeft', private.months_left(l.batch, private.today())) order by l.code, private.batch_key(l.batch), l.for_doc), '[]'::jsonb)
      from public.lsh_gio_lines l where l.gio_id = g.id),
    -- batches the preview can choose from: good stock per batch, minus other GIOs' plans
    'batches', (select coalesce(jsonb_object_agg(code, bs), '{}'::jsonb) from (
        select b.code, jsonb_agg(jsonb_build_object('batch', b.batch, 'qty', b.qty - coalesce(rs.qty, 0), 'monthsLeft', private.months_left(b.batch, private.today()))
                 order by private.batch_key(b.batch)) as bs
        from private.lsh_bal_b(g.branch, private.mw_now() + interval '1 second') b
        left join private.lsh_reserved(g.branch, g.id) rs on rs.code = b.code and rs.batch = b.batch
        where b.area = 'gs' and b.qty - coalesce(rs.qty, 0) > 0 and b.batch <> '' and b.code in (select l.code from public.lsh_gio_lines l where l.gio_id = g.id)
        group by b.code) z))
  from public.lsh_gios g where g.id = p_gio
$$;

-- a GIO not printed yet is planned again on every open, so the preview follows the stock as it is now
create or replace function public.lsh_gio(p_token text, p_gio uuid)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare g public.lsh_gios := private.gio_mine(p_token, p_gio);
begin
  if g.status = 'draft' and g.printed_at is null then perform private.gio_plan(g.id); end if;
  return private.gio_json(g.id);
end $$;

-- HQ opens any GIO (to print it again from the delivery summary)
create or replace function public.admin_lsh_gio(p_token text, p_gio uuid)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
begin
  perform private.need_admin(p_token);
  if not exists (select 1 from public.lsh_gios where id = p_gio) then raise exception 'GIO not found'; end if;
  return private.gio_json(p_gio);
end $$;

-- GIOs still moving plus the last 7 days on the warehouse device
create or replace function private.gios_json(p_branch text)
returns jsonb language sql stable set search_path = '' as $$
  select coalesce(jsonb_agg(jsonb_build_object('id', g.id, 'docNo', g.doc_no, 'day', g.day, 'status', g.status, 'vehicle', g.vehicle, 'driver', g.driver,
      'printed', g.printed_at is not null, 'short', exists (select 1 from public.lsh_gio_lines l where l.gio_id = g.id and l.short > 0),
      'invoices', (select count(*) from public.lsh_invoices i where i.gio_id = g.id),
      'failed', (select count(*) from public.lsh_invoices i where i.gio_id = g.id and i.status in ('failed', 'partial')),
      'ctn', (select round(sum(l.qty / nullif(s.per, 0)), 1) from public.lsh_gio_lines l join public.skus s on s.code = l.code where l.gio_id = g.id))
    order by g.status = 'back', g.created_at desc), '[]'::jsonb)
  from public.lsh_gios g where g.branch = p_branch and g.status <> 'cancelled' and (g.status <> 'back' or g.day >= private.today() - 7)
$$;

------------------------------------------------------------------ aging (expiry) and trips
create or replace function private.aging_json(p_branch text)
returns jsonb language sql stable set search_path = '' as $$
  with b as (select * from private.lsh_bal_b(p_branch, private.mw_now()) where qty > 0),
       cost as (select distinct on (s.code) s.code, s.unit_cost from public.snap_stock s join public.snapshots n on n.id = s.snap_id
                where s.branch = p_branch and s.unit_cost > 0 order by s.code, n.snap_date desc)
  select coalesce(jsonb_agg(jsonb_build_object('code', b.code, 'descr', s.descr, 'per', s.per, 'batch', b.batch, 'area', b.area, 'qty', b.qty,
      'monthsLeft', private.months_left(b.batch, private.today()), 'value', round(b.qty * coalesce(c.unit_cost, 0), 2))
    order by private.batch_key(b.batch), b.code), '[]'::jsonb)
  from b left join public.skus s on s.code = b.code left join cost c on c.code = b.code
$$;

create or replace function public.lsh_aging(p_token text)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare me public.people := private.need_person(p_token);
begin
  return jsonb_build_object('branch', me.branch, 'today', private.today(), 'rows', private.aging_json(me.branch));
end $$;

create or replace function public.admin_lsh_aging(p_token text, p_branch text)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
begin
  perform private.need_admin(p_token);
  return jsonb_build_object('branch', p_branch, 'today', private.today(), 'rows', private.aging_json(p_branch));
end $$;

-- trips of a month (the monthly delivery summary)
create or replace function public.admin_lsh_trips(p_token text, p_branch text, p_month date)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare m date := date_trunc('month', coalesce(p_month, private.today()))::date;
begin
  perform private.need_admin(p_token);
  return jsonb_build_object('branch', p_branch, 'month', m, 'trips', (select coalesce(jsonb_agg(jsonb_build_object('id', g.id, 'docNo', g.doc_no, 'day', g.day, 'status', g.status,
      'vehicle', g.vehicle, 'lorryType', g.lorry_type, 'driver', g.driver, 'kmStart', g.km_start, 'kmEnd', g.km_end,
      'outlets', (select count(distinct coalesce(nullif(i.cust_code, ''), i.doc_no)) from public.lsh_invoices i where i.gio_id = g.id),
      'invoices', (select count(*) from public.lsh_invoices i where i.gio_id = g.id),
      'undelivered', (select count(*) from public.lsh_invoices i where i.gio_id = g.id and i.status = 'failed'),
      'partial', (select count(*) from public.lsh_invoices i where i.gio_id = g.id and i.status = 'partial'),
      'ctn', (select round(sum(l.qty / nullif(s.per, 0)), 1) from public.lsh_gio_lines l join public.skus s on s.code = l.code where l.gio_id = g.id))
    order by g.day, g.doc_no), '[]'::jsonb)
    from public.lsh_gios g where g.branch = p_branch and g.status <> 'cancelled' and g.day >= m and g.day < (m + interval '1 month')::date));
end $$;

------------------------------------------------------------------ daily counts keep the batches honest
-- After a daily count, where the shelf shows a different split over batches than LSH (same SKU), stock is moved
-- between batches in good stock (type batch_fix). Totals don't change here; a total difference stays a difference.
create or replace function private.lsh_batch_sync(p_take uuid)
returns void language plpgsql set search_path = '' as $$
declare t public.stock_takes; br text; at timestamptz; e uuid := gen_random_uuid(); d date; r record; sk text; give record; need numeric; mv numeric;
begin
  select * into t from public.stock_takes where id = p_take;
  if t.kind <> 'daily' then return; end if;
  for br in select distinct cs.branch from public.count_sessions cs join public.branches b on b.name = cs.branch
            where cs.take_id = p_take and cs.status = 'submitted' and b.lsh_enabled and b.lsh_start is not null loop
    select max(submitted_at) into at from public.count_sessions where take_id = p_take and branch = br;
    d := private.lsh_day(br);
    for sk in select distinct v.code from private.variance(p_take) v where v.branch = br and v.phys is not null loop
      -- per batch: counted minus LSH at the count; plus = LSH has too little in that batch
      create temp table if not exists _bs (batch text, delta numeric, bal numeric) on commit drop;
      delete from pg_temp._bs where true;
      insert into pg_temp._bs
      select coalesce(c.batch, l.batch), coalesce(c.q, 0) - coalesce(l.q, 0), coalesce(n.q, 0)
      from (select v.batch, sum(v.phys) q from private.variance(p_take) v where v.branch = br and v.code = sk group by v.batch) c
      full join (select x.batch, sum(x.qty) q from private.lsh_bal_b(br, at) x where x.code = sk and x.area = 'gs' group by x.batch) l on l.batch = c.batch
      left join (select x.batch, sum(x.qty) q from private.lsh_bal_b(br, private.mw_now() + interval '1 second') x where x.code = sk and x.area = 'gs' group by x.batch) n
        on n.batch = coalesce(c.batch, l.batch);
      for r in select * from pg_temp._bs where delta > 0 order by private.batch_key(batch) loop
        need := r.delta;
        for give in select * from pg_temp._bs where delta < 0 and bal > 0 order by private.batch_key(batch) loop
          exit when need <= 0;
          mv := least(need, -give.delta, give.bal);
          if mv <= 0 then continue; end if;
          insert into public.lsh_moves (entry_id, branch, day, type, code, batch, qty, from_area, to_area, doc_no, reason, by_name, happened_at)
          values (e, br, d, 'batch_fix', sk, give.batch, mv, 'gs', 'out', 'Daily count ' || to_char(t.count_date, 'DD Mon'), 'count', 'App', private.mw_now()),
                 (e, br, d, 'batch_fix', sk, r.batch, mv, 'in', 'gs', 'Daily count ' || to_char(t.count_date, 'DD Mon'), 'count', 'App', private.mw_now());
          update pg_temp._bs set delta = delta + mv, bal = bal - mv where batch = give.batch;
          need := need - mv;
        end loop;
      end loop;
    end loop;
  end loop;
end $$;

-- 014's log_take, plus the batch sync for warehouses with LSH
create or replace function private.log_take(p_take uuid)
returns void language plpgsql set search_path = '' as $$
declare t public.stock_takes;
begin
  select * into t from public.stock_takes where id = p_take;
  delete from public.count_log where take_id = p_take;
  insert into public.count_log (take_id, branch, code, count_date, kind, sys_q, phys_q, var_q, var_rm, flag)
  select p_take, v.branch, v.code,
         coalesce(t.count_date, (coalesce(t.closed_at, now()) at time zone 'Asia/Kuala_Lumpur')::date), t.kind,
         v.sys_q, v.phys_q, v.var_q, v.var_rm, v.flag
  from private.sku_var(p_take) v;
  -- never let the batch sync stop a daily count from being logged
  if t.kind = 'daily' then
    begin perform private.lsh_batch_sync(p_take);
    exception when others then raise warning 'lsh_batch_sync %: %', p_take, sqlerrm;
    end;
  end if;
end $$;

------------------------------------------------------------------ opening / reset per batch
create or replace function public.admin_lsh_reset(p_token text, p_branch text, p_source text, p_ref uuid, p_at timestamptz default null)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare b public.branches; e uuid := gen_random_uuid(); at timestamptz := coalesce(p_at, private.mw_now()); d date; r record; nm text; lbl text; n int := 0; u public.hq_users := private.hq_of(p_token);
        tk public.stock_takes;
begin
  perform private.need_owner(p_token);
  b := private.lsh_branch_ok(p_branch);
  nm := coalesce(u.name, 'HQ');
  if p_source = 'take' then
    select * into tk from public.stock_takes where id = p_ref and status = 'closed';
    if tk.id is null then raise exception 'Pick a closed stock take'; end if;
    lbl := 'Reset to stock take: ' || tk.name;
  elsif p_source = 'snapshot' then
    select 'Opening from MB52 of ' || to_char(snap_date, 'DD Mon YYYY') into lbl from public.snapshots where id = p_ref;
    if lbl is null then raise exception 'Pick an MB52 upload'; end if;
  else raise exception 'Unknown source'; end if;
  if b.lsh_start is null then update public.branches set lsh_start = private.kl_date(at) where name = p_branch; end if;
  d := private.lsh_day(p_branch);
  for r in
    with tgt as (
      select v.code, v.batch, case when tk.stock_type = 'bad' then 'bs' else 'gs' end as area, sum(v.phys) as q
        from private.variance(p_ref) v where p_source = 'take' and v.branch = p_branch and v.phys is not null group by v.code, v.batch
      union all
      -- a take without count lines per batch (imported): per SKU, batch unknown
      select l.code, '', case when tk.stock_type = 'bad' then 'bs' else 'gs' end, l.phys_q
        from public.count_log l where p_source = 'take' and l.take_id = p_ref and l.branch = p_branch and l.phys_q is not null
          and not exists (select 1 from private.variance(p_ref) v where v.branch = p_branch and v.phys is not null)
      union all
      select code, private.month_of(batch), case when stype = 'bad' then 'bs' else 'gs' end, sum(qty)
        from public.snap_stock where p_source = 'snapshot' and snap_id = p_ref and branch = p_branch group by code, private.month_of(batch), stype),
    now_b as (select code, batch, area, qty from private.lsh_bal_b(p_branch, at))
    select coalesce(t.code, n2.code) as code, coalesce(t.batch, n2.batch) as batch, coalesce(t.area, n2.area) as area, coalesce(t.q, 0) - coalesce(n2.qty, 0) as delta
    from tgt t full join now_b n2 on n2.code = t.code and n2.batch = t.batch and n2.area = t.area
    where (p_source = 'snapshot' and coalesce(t.area, n2.area) in ('gs', 'bs'))
       or (p_source = 'take' and coalesce(t.area, n2.area) = case when tk.stock_type = 'bad' then 'bs' else 'gs' end
           and coalesce(t.code, n2.code) in (select v.code from private.variance(p_ref) v where v.branch = p_branch and v.phys is not null
                                             union select l.code from public.count_log l where l.take_id = p_ref and l.branch = p_branch and l.phys_q is not null))
  loop
    if r.delta <> 0 then
      insert into public.lsh_moves (entry_id, branch, day, type, code, batch, qty, from_area, to_area, doc_no, by_hq, by_name, happened_at)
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
create or replace function private.lsh_build_recon(p_snap uuid)
returns void language plpgsql set search_path = '' as $$
declare s public.snapshots; b public.branches; dy public.lsh_days; r record; prev public.lsh_recon; ex numeric; st text; rs text;
begin
  select * into s from public.snapshots where id = p_snap;
  if s.id is null then return; end if;
  for b in select * from public.branches where lsh_enabled loop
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

create or replace function private.lsh_recon_json(p_branch text, p_day date, p_all boolean)
returns jsonb language sql stable set search_path = '' as $$
  select coalesce(jsonb_agg(jsonb_build_object('code', r.code, 'area', r.area, 'lsh', r.lsh_q, 'sap', r.sap_q, 'diff', r.diff, 'expected', r.expected,
      'status', r.status, 'reason', r.reason, 'note', r.note, 'setBy', r.set_by_name, 'dueAt', r.due_at, 'since', r.since_day,
      'descr', (select descr from public.skus where code = r.code), 'per', (select per from public.skus where code = r.code))
    order by r.status = 'match', abs(r.diff) desc), '[]'::jsonb)
  from public.lsh_recon r where r.branch = p_branch and r.day = p_day and (p_all or r.status <> 'match')
$$;

------------------------------------------------------------------ the warehouse home gets the delivery work
create or replace function public.lsh_today(p_token text)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare me public.people := private.need_person(p_token); b public.branches; d date; last date; cday public.lsh_days;
begin
  select * into b from public.branches where name = me.branch;
  if not b.lsh_enabled then return jsonb_build_object('enabled', false); end if;
  d := private.lsh_day(me.branch);
  select max(day) into last from public.lsh_recon where branch = me.branch;
  select * into cday from public.lsh_days where branch = me.branch and day = private.today();
  return jsonb_build_object('enabled', true, 'branch', me.branch, 'day', d, 'today', private.today(), 'now', private.mw_now(),
    'cutoff', to_char(b.lsh_cutoff, 'HH24:MI'), 'started', b.lsh_start is not null,
    'todayClosed', cday.status = 'closed', 'closedAt', cday.closed_at, 'closedBy', cday.closed_by_name, 'closedLate', cday.late,
    'balance', (select coalesce(jsonb_object_agg(area, q), '{}'::jsonb) from (select area, sum(qty) q from private.lsh_bal(me.branch, private.mw_now()) group by area) x),
    'byCode', private.lsh_closing(me.branch, private.mw_now()),
    'staging', private.lsh_stg_json(me.branch),
    'warnings', private.lsh_warnings(me.branch),
    'sales', jsonb_build_object(
       'waiting', (select count(*) from public.lsh_invoices where branch = me.branch and status = 'waiting'),
       'waitingCtn', (select round(sum(l.qty / nullif(s.per, 0)), 0) from public.lsh_invoice_lines l join public.lsh_invoices i on i.branch = l.branch and i.doc_no = l.doc_no
                      join public.skus s on s.code = l.code where i.branch = me.branch and i.status = 'waiting'),
       'returns', (select count(*) from public.lsh_invoices where branch = me.branch and status = 'expected'),
       'lastUpload', (select max(uploaded_at) from public.lsh_invoices where branch = me.branch)),
    'gios', private.gios_json(me.branch),
    'entries', (select coalesce(jsonb_agg(e order by e ->> 'at' desc), '[]'::jsonb) from (
        select jsonb_build_object('entry', entry_id, 'type', min(type), 'doc', case when bool_or(gio_id is not null) then min(note) else min(doc_no) end, 'ref', min(ref_no), 'reason', min(reason), 'note', min(note),
          'by', min(by_name), 'mine', bool_and(by_person = me.id), 'at', max(happened_at), 'recordedAt', max(recorded_at), 'status', min(status),
          'canUndo', bool_and(by_person = me.id and status = 'ok' and recorded_at > now() - interval '10 minutes' and gio_id is null),
          'gio', bool_or(gio_id is not null),
          'lines', jsonb_agg(jsonb_build_object('code', code, 'qty', qty, 'from', from_area, 'to', to_area, 'batch', batch) order by code)) e
        from public.lsh_moves where branch = me.branch and (day = d or day = private.today()) and type <> 'reset' group by entry_id) z),
    'pending', (select coalesce(jsonb_agg(e), '[]'::jsonb) from (
        select jsonb_build_object('entry', entry_id, 'by', min(by_name), 'byOm', bool_or('om' = any (coalesce((select roles from public.people where id = by_person), '{}'))),
          'mine', bool_and(by_person = me.id), 'reason', min(reason), 'at', max(recorded_at), 'fixes', min(fixes_entry::text),
          'lines', jsonb_agg(jsonb_build_object('code', code, 'qty', qty, 'from', from_area, 'to', to_area, 'batch', batch))) e
        from public.lsh_moves where branch = me.branch and status = 'pending' group by entry_id) z),
    'reconDay', last,
    'diffs', case when last is null then '[]'::jsonb else private.lsh_recon_json(me.branch, last, false) end);
end $$;

-- GIO moves are undone only through the GIO (cancel before picking); keep 023's rule for the rest
create or replace function public.lsh_undo(p_token text, p_entry uuid)
returns void language plpgsql volatile security definer set search_path = '' as $$
declare me public.people := private.need_person(p_token); m public.lsh_moves;
begin
  select * into m from public.lsh_moves where entry_id = p_entry limit 1;
  if m.id is null then raise exception 'Entry not found'; end if;
  if m.gio_id is not null then raise exception 'NOT ALLOWED: this came from a GIO. Ask for a correction.'; end if;
  if m.by_person is distinct from me.id then raise exception 'NOT ALLOWED: only who saved it can undo it. Ask for a correction.'; end if;
  if m.status <> 'ok' or m.recorded_at < now() - interval '10 minutes' then raise exception 'NOT ALLOWED: undo works for 10 minutes. Ask for a correction.'; end if;
  if exists (select 1 from public.lsh_days where branch = m.branch and day = m.day and status = 'closed') then raise exception 'NOT ALLOWED: the day is closed. Ask for a correction.'; end if;
  if m.type in ('invoice') and exists (select 1 from public.lsh_moves where branch = m.branch and doc_no = m.doc_no and type = 'load' and status = 'ok') then
    raise exception 'NOT ALLOWED: this invoice is already loaded. Ask for a correction.';
  end if;
  update public.lsh_moves set status = 'undone', decided_at = now(), decided_by_name = me.name where entry_id = p_entry;
  if m.type = 'return' then update public.lsh_invoices set status = 'expected' where branch = m.branch and doc_no = m.doc_no and kind = 'return' and status = 'received'; end if;
  if m.type = 'invoice' then update public.lsh_invoices set status = 'waiting' where branch = m.branch and doc_no = m.doc_no and kind = 'sale' and status = 'picked' and gio_id is null; end if;
end $$;

------------------------------------------------------------------ grants
revoke all on function private.batch_key(text), private.months_left(text, date), private.lsh_bal_b(text, timestamptz), private.lsh_reserved(text, uuid),
  private.fefo(text, text, text, numeric, boolean, uuid), private.lsh_stg_b(text), private.gio_prefix(text), private.sales_upload(text[], jsonb, text),
  private.inv_json(text, text), private.gio_plan(uuid), private.gio_mine(text, uuid), private.gio_json(uuid), private.gios_json(text),
  private.aging_json(text), private.lsh_batch_sync(uuid) from public, anon, authenticated;
do $$ declare f text; begin
  foreach f in array array[
    'lsh_add(text, jsonb)', 'lsh_load(text, text[], jsonb)', 'lsh_correct(text, jsonb)', 'lsh_undo(text, uuid)', 'lsh_today(text)',
    'lsh_upload_sales(text, jsonb)', 'admin_upload_sales(text, jsonb)', 'lsh_sales(text)',
    'lsh_gio_create(text, jsonb)', 'lsh_gio_edit(text, uuid, text[], text[])', 'lsh_gio_batch(text, uuid, text, text, text, text)', 'lsh_gio_cancel(text, uuid)',
    'lsh_gio_printed(text, uuid)', 'lsh_gio_pick(text, uuid)', 'lsh_gio_load(text, uuid)', 'lsh_gio_back(text, uuid, jsonb)', 'lsh_gio(text, uuid)',
    'lsh_aging(text)', 'admin_lsh_aging(text, text)', 'admin_lsh_gio(text, uuid)', 'admin_lsh_trips(text, text, date)', 'admin_lsh_reset(text, text, text, uuid, timestamptz)'] loop
    execute format('revoke all on function public.%s from public', f);
    execute format('grant execute on function public.%s to anon, authenticated', f);
  end loop;
end $$;
