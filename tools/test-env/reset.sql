-- TEST environment: "Reset test data". Load once into Supabase (after schema.sql, before seed.sql).
-- seed.sql ends with test_private.seed_save(day, tables): a copy of the dummy data goes to schema test_seed.
-- test_private.seed_restore() puts that copy back, moved in time so the seed's last day becomes today:
--   rows of the seed's last day move to today; older rows move by whole weeks (weekdays stay right);
--   the days in between are simply empty (no MB52 uploaded, so no daily list).
-- Called by the reset-test edge function (a test login is needed). Nothing here touches the live schema.
-- Remove with the test env: drop schema test_seed cascade; drop function test_private.seed_save(date, text[]), test_private.seed_restore();

create schema if not exists test_seed;
revoke all on schema test_seed from public, anon, authenticated;
create table if not exists test_seed.meta (k text primary key, v text not null);
revoke all on test_seed.meta from public, anon, authenticated;

create or replace function test_private.seed_save(p_day date, p_order text[])
returns jsonb language plpgsql security definer set search_path = '' as $$
declare t text; n int := 0;
begin
  foreach t in array p_order loop
    execute format('drop table if exists test_seed.%I', t);
    execute format('create table test_seed.%I as table test.%I', t, t);
    n := n + 1;
  end loop;
  drop table if exists test_seed._secrets;
  create table test_seed._secrets as table test_private.secrets;
  insert into test_seed.meta (k, v) values ('seed_day', p_day::text), ('order', array_to_string(p_order, ',')), ('saved_at', now()::text)
  on conflict (k) do update set v = excluded.v;
  return jsonb_build_object('tables', n, 'day', p_day);
end $$;

create or replace function test_private.seed_restore()
returns jsonb language plpgsql security definer set search_path = '' set statement_timeout = '120s' as $$
declare
  sd date := (select v::date from test_seed.meta where k = 'seed_day');
  ord text[] := string_to_array((select v from test_seed.meta where k = 'order'), ',');
  td date := (now() at time zone 'Asia/Kuala_Lumpur')::date;
  dall int; d7 int; t text; c record; cols text[]; exprs text[]; e text; n int := 0; rows bigint := 0; rc bigint;
  last timestamptz := (select v::timestamptz from test_seed.meta where k = 'last_reset');
begin
  if sd is null then raise exception 'No saved test data. Load seed.sql first.'; end if;
  if last is not null and last > now() - interval '30 seconds' then raise exception 'Test data was reset a moment ago. Wait 30 seconds.'; end if;
  perform pg_advisory_xact_lock(hashtext('test-reset'));
  dall := td - sd; d7 := floor(dall / 7.0)::int * 7;
  -- empty the test tables (product master and barcodes stay: they are copies of live)
  execute (select 'truncate ' || string_agg(format('test.%I', c2.relname), ', ') || ' cascade'
           from pg_class c2 join pg_namespace s on s.oid = c2.relnamespace
           where s.nspname = 'test' and c2.relkind = 'r' and c2.relname not in ('skus', 'barcodes'));
  delete from test_private.secrets where true;
  insert into test_private.secrets select * from test_seed._secrets;
  foreach t in array ord loop
    cols := '{}'; exprs := '{}';
    for c in select a.attname, format_type(a.atttypid, null) ty from pg_attribute a
             where a.attrelid = format('test.%I', t)::regclass and a.attnum > 0 and not a.attisdropped
               and exists (select 1 from pg_attribute b where b.attrelid = format('test_seed.%I', t)::regclass and b.attname = a.attname and not b.attisdropped)
             order by a.attnum loop
      e := format('%I', c.attname);
      if c.ty = 'date' then
        e := format('case when %1$I >= %2$L::date then %1$I + %3$s else %1$I + %4$s end', c.attname, sd, dall, d7);
        if t = 'stock_takes' and c.attname = 'kpi_month' then e := format('date_trunc(''month'', %s)::date', e); end if;
      elsif c.ty = 'timestamp with time zone' then
        e := format('case when (%1$I at time zone ''Asia/Kuala_Lumpur'')::date >= %2$L::date then %1$I + interval ''%3$s days'' else %1$I + interval ''%4$s days'' end', c.attname, sd, dall, d7);
      end if;
      cols := cols || format('%I', c.attname); exprs := exprs || e;
    end loop;
    execute format('insert into test.%I (%s) select %s from test_seed.%I', t, array_to_string(cols, ', '), array_to_string(exprs, ', '), t);
    get diagnostics rc = row_count; rows := rows + rc; n := n + 1;
  end loop;
  -- GIO / IR numbers carry their date: follow the move
  update test.lsh_gios set doc_no = '~' || regexp_replace(doc_no, '/\d{8}/', '/' || to_char(day, 'DDMMYYYY') || '/') where doc_no ~ '/\d{8}/';
  update test.lsh_gios set doc_no = substr(doc_no, 2) where doc_no like '~%';
  update test.lsh_moves m set note = g.doc_no from test.lsh_gios g where m.gio_id = g.id and m.note ~ '^(\d{4}/)?[A-Z]+/\d{8}/\d{3}$';
  -- serial ids continue after the restored rows
  for c in select table_name t, column_name col from information_schema.columns where table_schema = 'test' and column_default like 'nextval%' loop
    execute format('select setval(pg_get_serial_sequence(%L, %L), coalesce((select max(%I) from test.%I), 1))', 'test.' || c.t, c.col, c.col, c.t);
  end loop;
  insert into test_seed.meta (k, v) values ('last_reset', now()::text) on conflict (k) do update set v = excluded.v;
  return jsonb_build_object('ok', true, 'tables', n, 'rows', rows, 'seedDay', sd, 'today', td, 'shiftDays', dall, 'historyShift', d7);
end $$;

revoke all on function test_private.seed_save(date, text[]), test_private.seed_restore() from public, anon, authenticated;
