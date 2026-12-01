-- TEST environment door: the app (opened with ?env=test) calls /rpc/test_rpc {p_fn, p_args}
-- instead of /rpc/<fn>. It runs test.<fn> with the same arguments, and only functions that
-- the anon role may run (the same ones the live API exposes). Remove with the test env:
--   drop function public.test_rpc(text, jsonb);
create or replace function public.test_rpc(p_fn text, p_args jsonb default '{}'::jsonb)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  f record; best oid; bestn int; a jsonb := coalesce(p_args, '{}'::jsonb); keys text[];
  parts text[] := '{}'; i int; nm text; ty text; sq text; r jsonb; isvoid boolean;
begin
  if p_fn !~ '^[a-z_][a-z0-9_]*$' then raise exception 'Unknown function'; end if;
  select coalesce(array_agg(k), '{}') into keys from jsonb_object_keys(a) k;
  for f in
    select p.oid, coalesce(p.proargnames, '{}') as names, p.pronargs, p.pronargdefaults
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'test' and p.proname = p_fn and has_function_privilege('anon', p.oid, 'execute')
  loop
    -- every given key is a parameter, and every parameter without a default is given
    if keys <@ f.names[1:f.pronargs] and f.names[1:f.pronargs - f.pronargdefaults] <@ keys then
      if best is null or f.pronargs < bestn then best := f.oid; bestn := f.pronargs; end if;
    end if;
  end loop;
  if best is null then raise exception 'Could not find the function test.%', p_fn; end if;
  select p.prorettype = 'void'::regtype into isvoid from pg_proc p where p.oid = best;
  for i in 1 .. (select pronargs from pg_proc where oid = best) loop
    select (select proargnames[i] from pg_proc where oid = best), format_type((select proargtypes[i - 1] from pg_proc where oid = best), null) into nm, ty;
    if not (nm = any (keys)) then continue; end if;
    if ty in ('jsonb', 'json') then
      parts := parts || format('%I => ($1 -> %L)::%s', nm, nm, ty);
    elsif ty like '%[]' then
      parts := parts || format('%I => case when jsonb_typeof($1 -> %L) = ''array'' then coalesce((select array_agg(x) from jsonb_array_elements_text($1 -> %L) x), ''{}'')::%s end', nm, nm, nm, ty);
    else
      parts := parts || format('%I => ($1 ->> %L)::%s', nm, nm, ty);
    end if;
  end loop;
  sq := format('test.%I(%s)', p_fn, array_to_string(parts, ', '));
  if isvoid then execute 'select ' || sq using a; return null; end if;
  execute 'select to_jsonb(' || sq || ')' using a into r;
  return r;
end $$;
revoke all on function public.test_rpc(text, jsonb) from public;
grant execute on function public.test_rpc(text, jsonb) to anon, authenticated, service_role;
