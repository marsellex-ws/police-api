create table pd_public_read_private.staff_online_samples (
  sampled_at timestamptz primary key,
  player_count integer not null check (player_count between 0 and 1004)
);

alter table pd_public_read_private.staff_online_samples enable row level security;
revoke all on pd_public_read_private.staff_online_samples from public, anon, authenticated;
grant select,insert on pd_public_read_private.staff_online_samples to service_role;

create function public.pd_record_staff_online(p_token_hash text, p_count integer)
returns void language plpgsql security invoker set search_path = '' as $$
begin
  if not exists (select from public.pd_chief_collector where id=1 and token_hash=p_token_hash) then
    raise sqlstate 'PT401' using message='Ключ сборщика недействителен';
  end if;

  insert into pd_public_read_private.staff_online_samples(sampled_at,player_count)
  values(date_bin(interval '5 minutes',statement_timestamp(),timestamptz '2000-01-01 UTC'),p_count)
  on conflict do nothing;
end;
$$;

revoke execute on function public.pd_record_staff_online(text,integer) from public, anon, authenticated;
grant execute on function public.pd_record_staff_online(text,integer) to service_role;

create function public.pd_public_staff_online()
returns jsonb language sql stable security definer set search_path = '' as $$
  with clock as (
    select date_trunc('day',now() at time zone 'Europe/Moscow') as today
  ), known as (
    select s.player_count, s.sampled_at at time zone 'Europe/Moscow' as local_time
    from pd_public_read_private.staff_online_samples s, clock c
    where s.sampled_at >= ((c.today-interval '29 days') at time zone 'Europe/Moscow')
  ), days as (
    select local_time::date as day,max(player_count) as peak
    from known group by local_time::date
  ), hours as (
    select extract(hour from k.local_time)::integer as hour,max(k.player_count) as peak
    from known k, clock c where k.local_time>=c.today
    group by 1
  ), latest as (
    select sampled_at,player_count
    from pd_public_read_private.staff_online_samples
    order by sampled_at desc limit 1
  )
  select jsonb_build_object(
    'count',(select player_count from latest where sampled_at>=now()-interval '15 minutes'),
    'sampled_at',(select sampled_at from latest),
    'hours',(select jsonb_agg(h.peak order by numbers.n)
             from generate_series(0,23) as numbers(n) left join hours h on h.hour=numbers.n),
    'days',(select jsonb_agg(d.peak order by numbers.n)
            from clock c cross join generate_series(-29,0) as numbers(n)
            left join days d on d.day=c.today::date+numbers.n)
  );
$$;

revoke execute on function public.pd_public_staff_online() from public;
grant execute on function public.pd_public_staff_online() to anon, authenticated;
