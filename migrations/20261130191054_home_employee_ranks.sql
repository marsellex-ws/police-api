begin;

create function public.pd_home_employee_ranks(p_period text default 'week')
returns jsonb
language sql stable security invoker set search_path = ''
as $$
  with snapshot as (
    select payload
    from public.pd_theft_snapshot
    where id = 1 and p_period in ('day', 'week', 'month')
      and jsonb_typeof(payload->'periods'->p_period->'items') = 'array'
  ), moscow_day as (
    select date_trunc('day', now(), 'Europe/Moscow') as starts_at
  ), leaders as (
    select pos as place, officer->>'nickname' as nickname, officer->'count' as reactions,
      lower(regexp_replace(btrim(officer->>'nickname'), '[[:space:]]+', '_', 'g')) as nickname_key
    from snapshot
    cross join lateral jsonb_array_elements(payload->'periods'->p_period->'items')
      with ordinality as item(officer, pos)
    where pos <= 6
  ), daily as (
    select leader.place,
      case
        when count(event) = 0 then 0
        else sum((event->>'reward')::numeric)
      end as reward
    from snapshot
    cross join moscow_day
    cross join leaders leader
    left join lateral jsonb_array_elements(payload->'periods'->'day'->'items') as day_officer(officer)
      on lower(regexp_replace(btrim(day_officer.officer->>'nickname'), '[[:space:]]+', '_', 'g')) = leader.nickname_key
    left join lateral jsonb_array_elements(day_officer.officer->'events') as response(event)
      on (response.event->>'timestamp')::numeric >= extract(epoch from starts_at)
    where (payload->'periods'->'day'->>'from')::timestamptz <= starts_at
      and (payload->'periods'->'day'->>'to')::timestamptz >= starts_at
    group by leader.place
  ), archive as (
    select leader.place, sum((officer->>'reward')::numeric) filter (
      where (officer->>'reward_count')::int > 0
    ) as reward
    from public.pd_theft_portal_snapshot
    cross join lateral jsonb_array_elements(payload->'weeks') as week(period)
    cross join lateral jsonb_array_elements(week.period->'items') as member(officer)
    join leaders leader
      on lower(regexp_replace(btrim(officer->>'nickname'), '[[:space:]]+', '_', 'g')) = leader.nickname_key
    where section = 'police'
    group by leader.place
  )
  select jsonb_build_object('items', coalesce((
    select jsonb_agg(jsonb_build_object(
      'place', leader.place, 'nickname', leader.nickname, 'count', leader.reactions,
      'today_reward', daily.reward, 'archive_reward', archive.reward
    ) order by leader.place)
    from leaders leader
    left join daily using (place)
    left join archive using (place)
  ), '[]'::jsonb))
  from snapshot
$$;

revoke execute on function public.pd_home_employee_ranks(text) from public;
grant execute on function public.pd_home_employee_ranks(text) to anon, authenticated;

commit;
