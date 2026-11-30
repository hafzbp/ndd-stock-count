-- v2.22: the superadmin creates a warehouse (name + plant code + login) and its first accounts in one go.
-- Accounts are made by wh_person_save, so the same rules apply (username format, unique, temporary 6-digit PIN).

create or replace function public.admin_branch_create(p_token text, p_name text, p_plant text, p_login_mode text default 'people',
                                                      p_lsh boolean default false, p_people jsonb default '[]'::jsonb)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare nm text := regexp_replace(trim(coalesce(p_name, '')), '\s+', ' ', 'g'); pl text := trim(coalesce(p_plant, ''));
        mx int; x jsonb; r jsonb; out jsonb := '[]'::jsonb; rl text;
begin
  perform private.need_super(p_token);
  if nm = '' then raise exception 'Enter the warehouse name'; end if;
  if pl !~ '^[0-9]{4}$' then raise exception 'Plant code: 4 digits, as in SAP (e.g. 1516)'; end if;
  if exists (select 1 from public.branches where lower(name) = lower(nm)) then raise exception 'There is already a warehouse called %', nm; end if;
  if exists (select 1 from public.branches where pl = any (plants)) then
    raise exception 'Plant % already belongs to %', pl, (select name from public.branches where pl = any (plants) limit 1);
  end if;
  if coalesce(p_login_mode, 'people') not in ('plant', 'people') then raise exception 'Unknown login mode'; end if;
  if coalesce(p_lsh, false) and coalesce(p_login_mode, 'people') <> 'people' then raise exception 'Stock (LSH) needs Username and PIN login'; end if;

  select coalesce(max(sort), 0) + 1 into mx from public.branches;
  insert into public.branches (name, active, sort, pin, plants, login_mode, lsh_enabled, lsh_start)
  values (nm, true, mx, private.new_pin(), array[pl], coalesce(p_login_mode, 'people'), coalesce(p_lsh, false),
          case when coalesce(p_lsh, false) then (now() at time zone 'Asia/Kuala_Lumpur')::date end);

  for x in select * from jsonb_array_elements(coalesce(p_people, '[]'::jsonb)) loop
    rl := x ->> 'role';
    if rl not in ('lo', 'admin', 'sup', 'om') then raise exception 'Unknown role %', rl; end if;
    r := public.wh_person_save(p_token, nm, null, x ->> 'name', x ->> 'username', array[rl], true, null);
    out := out || jsonb_build_array(r);
  end loop;
  return jsonb_build_object('branch', nm, 'plant', pl, 'loginMode', coalesce(p_login_mode, 'people'), 'people', out);
end $$;

revoke execute on function public.admin_branch_create(text, text, text, text, boolean, jsonb) from public;
grant execute on function public.admin_branch_create(text, text, text, text, boolean, jsonb) to anon, authenticated;
