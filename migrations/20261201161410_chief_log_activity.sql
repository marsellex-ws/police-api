begin;
create table public.pd_chief_collector (
  id integer primary key check (id=1),
  token_hash text not null,
  created_at timestamptz not null default now()
);
create table public.pd_chief_points (
  department text not null,
  chief_account text not null,
  appointed_on date not null,
  kind text not null check (kind in ('interview','event','online')),
  happened_at timestamptz not null,
  evidence text,
  points numeric(3,1) generated always as (
    case kind when 'interview' then 7 when 'event' then 5 else 0.5 end
  ) stored,
  primary key (department,chief_account,appointed_on,kind,happened_at)
);
alter table public.pd_chief_collector enable row level security;
alter table public.pd_chief_points enable row level security;
revoke all on public.pd_chief_collector,public.pd_chief_points from public,anon,authenticated;
grant select,insert,update on public.pd_chief_collector to service_role;
grant select,insert on public.pd_chief_points to service_role;

create function pd_public_read_private.activity_name(raw text)
returns text language sql immutable security invoker set search_path=''
as $$ select regexp_replace(lower(btrim(raw)), '[[:space:]_]+', '_', 'g') $$;
revoke execute on function pd_public_read_private.activity_name(text) from public,anon,authenticated;
grant usage on schema pd_public_read_private to service_role;
grant execute on function pd_public_read_private.activity_name(text) to service_role;

create function public.pd_ingest_chief_news(p_token_hash text,p_candidates jsonb)
returns integer language plpgsql security invoker set search_path='' as $$
declare
  candidate record;
  chief public.pd_portal_chiefs%rowtype;
  accepted integer := 0;
begin
  if not exists(select from public.pd_chief_collector where id=1 and token_hash=p_token_hash) then
    raise sqlstate 'PT401' using message='Ключ сборщика недействителен';
  end if;
  for candidate in
    select * from jsonb_to_recordset(p_candidates) as x(department text,author text,kind text,at timestamptz,evidence text)
    order by department,at
  loop
    select * into chief from public.pd_portal_chiefs where department=candidate.department for share;
    if not found or coalesce(chief.account_number,'') !~ '^[0-9]{1,20}$'
      or chief.appointed_on is null or (candidate.at at time zone 'Europe/Moscow')::date < chief.appointed_on
      or candidate.at is null or candidate.at < now()-interval '24 hours' or candidate.at > now()+interval '2 minutes'
      or candidate.kind not in ('interview','event')
      or coalesce(pd_public_read_private.activity_name(chief.nickname),'')=''
      or pd_public_read_private.activity_name(chief.nickname) is distinct from pd_public_read_private.activity_name(candidate.author)
    then continue; end if;
    perform pg_advisory_xact_lock(hashtextextended('pd-chief-news:'||chief.department,0));
    if exists(select from public.pd_chief_points p
      where p.department=chief.department and p.chief_account=chief.account_number
        and p.appointed_on=chief.appointed_on and p.kind=candidate.kind
        and p.happened_at > candidate.at-interval '50 minutes'
        and p.happened_at < candidate.at+interval '50 minutes')
    then continue; end if;
    insert into public.pd_chief_points(department,chief_account,appointed_on,kind,happened_at,evidence)
    values(chief.department,chief.account_number,chief.appointed_on,candidate.kind,candidate.at,left(candidate.evidence,600))
    on conflict do nothing;
    if found then accepted := accepted+1; end if;
  end loop;
  return accepted;
end;
$$;
revoke execute on function public.pd_ingest_chief_news(text,jsonb) from public,anon,authenticated;
grant execute on function public.pd_ingest_chief_news(text,jsonb) to service_role;

create function pd_public_read_private.credit_chief_online()
returns void language sql volatile security invoker set search_path='' as $$
  with clock as (
    select date_trunc('hour',now(),'UTC') as hour,(now() at time zone 'Europe/Moscow')::date as today
  ), chiefs as (
    select department,account_number,appointed_on,pd_public_read_private.activity_name(nickname) as nick
    from public.pd_portal_chiefs,clock where account_number ~ '^[0-9]{1,20}$' and appointed_on<=today
      and nullif(btrim(nickname),'') is not null
  ), matches as (
    select c.*, lower(btrim(w.login)) as login, c.nick=n.nick as exact
    from chiefs c join public.ws_online_presence w on w.department=c.department
    cross join lateral (select pd_public_read_private.activity_name(w.nickname) as nick) n
    where w.last_seen between now()-interval '10 minutes' and now()
      and nullif(btrim(w.login),'') is not null
      and (c.nick=n.nick or (length(n.nick)>=6 and starts_with(c.nick,n.nick)))
  ), recognized as (
    select department,account_number,appointed_on
    from matches group by department,account_number,appointed_on
    having count(distinct login) filter(where exact)=1
      or (count(distinct login) filter(where exact)=0 and count(distinct login)=1)
  )
  insert into public.pd_chief_points(department,chief_account,appointed_on,kind,happened_at)
  select department,account_number,appointed_on,'online',hour from recognized cross join clock
  on conflict do nothing
$$;
revoke execute on function pd_public_read_private.credit_chief_online() from public,anon,authenticated;
select cron.schedule('pd-chief-online-points','0 * * * *','select pd_public_read_private.credit_chief_online()');

create or replace function pd_public_read_private.chiefs()
returns jsonb
language sql stable security definer set search_path = ''
as $$
  with calendar as (
    select (pg_catalog.now() at time zone 'Europe/Moscow')::date as today,
           pg_catalog.date_trunc('week', pg_catalog.now() at time zone 'Europe/Moscow')::date as monday
  ), chiefs as (
    select department, nickname, account_number, avatar_url, appointed_on from public.pd_portal_chiefs
  ), activity as (
    select a.department, a.activity_date, a.ao
    from public.pd_chief_ao_daily a
    join chiefs c on c.department = a.department and a.chief_account = coalesce(c.account_number, '')
    cross join calendar
    where a.activity_date between monday - 49 and today
  ), automatic as (
    select p.department,(p.happened_at at time zone 'Europe/Moscow')::date as activity_date,p.points
    from public.pd_chief_points p
    join chiefs c on c.department=p.department and c.account_number=p.chief_account and c.appointed_on=p.appointed_on
    cross join calendar
    where p.happened_at >= ((monday-49)::timestamp at time zone 'Europe/Moscow')
      and p.happened_at < ((today+1)::timestamp at time zone 'Europe/Moscow')
  ), cards as (
    select c.*,
      (select sum(a.ao) from activity a where a.department = c.department and a.activity_date = today) as ao_day,
      (select sum(a.ao) from activity a where a.department = c.department and a.activity_date >= monday) as ao_week,
      (select sum(p.points) from automatic p where p.department=c.department and p.activity_date=today) as points_day,
      (select sum(p.points) from automatic p where p.department=c.department and p.activity_date>=monday) as points_week
    from chiefs c cross join calendar
  ), weeks as (
    select monday - 49 + 7 * n as starts, monday - 43 + 7 * n as ends
    from calendar cross join pg_catalog.generate_series(0, 7) as series(n)
  ), history as (
    select starts, ends, (
      select jsonb_object_agg(d.department, (
        select sum(a.ao) from activity a
        where a.department = d.department and a.activity_date between starts and ends
      ))
      from (values ('LSPD'), ('SFPD'), ('LVPD')) as d(department)
    ) as totals, (
      select jsonb_object_agg(d.department, (
        select sum(p.points) from automatic p where p.department=d.department and p.activity_date between starts and ends
      ))
      from (values ('LSPD'), ('SFPD'), ('LVPD')) as d(department)
    ) as points
    from weeks
  )
  select jsonb_build_object(
    'ok', true,
    'items', coalesce((select jsonb_agg(to_jsonb(c) order by c.department) from cards c), '[]'::jsonb),
    'activity', jsonb_build_object('today', today, 'week_start', monday, 'weeks', (
      select jsonb_agg(jsonb_build_object('start', starts, 'end', ends, 'totals', totals, 'points', points) order by starts)
      from history
    ))
  )
  from calendar;
$$;
notify pgrst,'reload schema';
commit;
