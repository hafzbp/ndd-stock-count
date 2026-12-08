-- 033: the GIO number starts with the warehouse's SAP plant code, so a GIO can be traced to its warehouse from the
-- number alone: 1503/SA/01122026/001 (plant / warehouse / date / trip of the day). Warehouses without a plant code
-- keep SA/01122026/001. Existing GIOs are renumbered the same way (also the GIO number kept in movement notes).
create or replace function private.gio_prefix(p_branch text)
returns text language sql stable set search_path = '' as $$
  select coalesce((select nullif(b.plants[1], '') || '/' from public.branches b where b.name = p_branch), '') ||
    case upper(regexp_replace(p_branch, '^NDD\s+', '', 'i'))
    when 'SHAH ALAM' then 'SA' when 'SEMENYIH' then 'SEM' when 'MELAKA' then 'ME' when 'PERAK' then 'PER' when 'PENANG' then 'PEN'
    when 'JOHOR' then 'JOH' when 'SABAH' then 'KK' when 'KENINGAU' then 'KEN' when 'KELANTAN' then 'KEL' when 'TERENGGANU' then 'TE'
    when 'KUCHING' then 'KU' when 'MIRI' then 'MI' when 'SIBU' then 'SI'
    else left(upper(regexp_replace(regexp_replace(p_branch, '^NDD\s+', '', 'i'), '[^A-Za-z]', '', 'g')), 3) end
$$;
revoke all on function private.gio_prefix(text) from public, anon, authenticated;

update public.lsh_moves m set note = b.plants[1] || '/' || m.note
from public.lsh_gios g join public.branches b on b.name = g.branch
where m.gio_id = g.id and m.note = g.doc_no and g.doc_no !~ '^\d{4}/' and nullif(b.plants[1], '') is not null;
update public.lsh_gios g set doc_no = b.plants[1] || '/' || g.doc_no
from public.branches b where b.name = g.branch and g.doc_no !~ '^\d{4}/' and nullif(b.plants[1], '') is not null;
