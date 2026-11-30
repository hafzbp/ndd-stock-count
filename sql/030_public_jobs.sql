-- v2.24: the first page asks "what are you working on?" and shows each job's status for the warehouse this device
-- last logged in to. Read only, no login: only what the job tiles show (no quantities, no names).
create or replace function public.public_jobs(p_branch text)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare b public.branches; d public.stock_takes; m public.stock_takes; td date := private.today();
begin
  select * into b from public.branches where name = p_branch and active;
  if b.name is null then return null; end if;
  select * into d from public.stock_takes where kind = 'daily' and branch = p_branch and count_date = td;
  m := private.cur();
  return jsonb_build_object(
    'branch', b.name,
    'daily', case when d.id is null then jsonb_build_object('status', 'none', 'wait', private.daily_wait(p_branch, td))
      else jsonb_build_object('status', d.status, 'skus', coalesce(array_length(d.skus, 1), 0),
        'countTo', coalesce(to_char(d.due_to, 'HH24:MI'), to_char(b.count_to, 'HH24:MI')),
        'counted', (select count(distinct e.value ->> 'code') from public.count_sessions s
                    cross join lateral jsonb_each(coalesce(s.data -> 'lines', '{}'::jsonb)) e
                    where s.take_id = d.id and s.branch = p_branch and private.line_has_qty(e.value)),
        'submitted', exists (select 1 from public.count_sessions s where s.take_id = d.id and s.branch = p_branch and s.status = 'submitted')) end,
    'monthly', case when m.id is null or m.kind is distinct from 'monthly' then jsonb_build_object('status', 'none')
      else jsonb_build_object('status', m.status, 'name', m.name) end,
    'lsh', jsonb_build_object('enabled', b.lsh_enabled, 'cutoff', to_char(b.lsh_cutoff, 'HH24:MI'),
      'closed', exists (select 1 from public.lsh_days x where x.branch = p_branch and x.day = td and x.status = 'closed')));
end $$;
revoke execute on function public.public_jobs(text) from public;
grant execute on function public.public_jobs(text) to anon, authenticated;
