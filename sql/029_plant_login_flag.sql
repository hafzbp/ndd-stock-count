-- v2.23: the login page shows "NDD still on the plant code" only while some warehouse still logs in that way.
create or replace function public.public_config()
returns jsonb language sql stable security definer set search_path = '' as $$
  select jsonb_build_object(
    'title', private.setting('title'),
    'branches', coalesce((select jsonb_agg(b.name order by b.sort, b.name) from public.branches b where b.active), '[]'::jsonb),
    'take', (select private.take_json(t) from public.stock_takes t where t.id = private.cur_take()),
    'photoMin', private.setting('photo_min'), 'photoMax', private.setting('photo_max'),
    'photoRoles', private.setting('photo_roles'),
    'ownerReady', exists (select 1 from private.secrets where key = 'owner_hash'),
    'financeReady', exists (select 1 from private.secrets where key = 'finance_hash'),
    'plantLogin', exists (select 1 from public.branches where active and login_mode = 'plant'))
$$;

-- the app is now called MY Warehouse (title kept if an admin had set their own)
update public.settings set value = '"MY Warehouse"' where key = 'title' and value #>> '{}' in ('My Warehouse', 'NDD Stock Count', '');
