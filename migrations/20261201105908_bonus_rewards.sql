begin;
create table public.pd_case_settings (
  id integer primary key check (id=1),
  version integer not null default 1,
  cases jsonb not null
);
insert into public.pd_case_settings(id,cases) values (1,'[
  {"key":"simple","chance":30,"prizes":[]},{"key":"bronze","chance":19,"prizes":[]},
  {"key":"silver","chance":13,"prizes":[]},{"key":"gold","chance":9,"prizes":[]},
  {"key":"police","chance":8,"prizes":[]},{"key":"mythic","chance":5,"prizes":[]},
  {"key":"epic","chance":5,"prizes":[]},{"key":"legendary","chance":2,"prizes":[]},
  {"key":"money","chance":5,"prizes":[]},{"key":"loyal","chance":4,"prizes":[]}]');
create table public.pd_case_openings (
  login text not null,
  opened_on date not null,
  created_at timestamptz not null default now(),
  primary key (login,opened_on)
);
create table public.pd_range_sessions (
  id uuid primary key default gen_random_uuid(),
  login text not null unique,
  started_at timestamptz not null default now(),
  finished boolean not null default false,
  awards jsonb,
  duration integer not null,
  speed numeric not null,
  targets jsonb not null
);
create table public.pd_bonus_rewards (
  id bigint generated always as identity primary key,
  login text not null,
  source text not null check (source in ('case','range')),
  case_key text,
  prize jsonb not null,
  status text not null default 'pending' check(status in ('pending','issued','void')),
  version integer not null default 1,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  updated_by text
);
create index pd_bonus_rewards_owner on public.pd_bonus_rewards(login,id desc);
create index pd_bonus_rewards_queue on public.pd_bonus_rewards(status,id desc);
create table public.pd_bonus_notices (
  id bigint generated always as identity primary key,
  login text not null,
  reward_id bigint not null references public.pd_bonus_rewards(id),
  status text not null check(status in ('pending','issued','void')),
  created_at timestamptz not null default now(),
  seen boolean not null default false
);
create index pd_bonus_notices_owner on public.pd_bonus_notices(login,id desc) where not seen;
alter table public.pd_case_settings enable row level security;
alter table public.pd_case_openings enable row level security;
alter table public.pd_range_sessions enable row level security;
alter table public.pd_bonus_rewards enable row level security;
alter table public.pd_bonus_notices enable row level security;
revoke all on public.pd_case_settings,public.pd_case_openings,public.pd_range_sessions,public.pd_bonus_rewards,public.pd_bonus_notices from public,anon,authenticated;

create function pd_admin_read_private.bonus(p_token text,p_view text,p_status text,p_before bigint)
returns jsonb language plpgsql stable security definer set search_path='' as $$
declare
  account jsonb;
  owner_login text;
  config public.pd_case_settings%rowtype;
  today date := (now() at time zone 'Europe/Moscow')::date;
  rows jsonb;
begin
  if p_view in ('cases','config') then
    select * into config from public.pd_case_settings where id=1;
    if p_view='cases' then
      if nullif(p_token,'') is not null then
        owner_login := pd_admin_read_private.read(p_token,'me',null)->'user'->>'login';
      end if;
      return jsonb_build_object('ready',not exists (select from jsonb_array_elements(config.cases) c where jsonb_array_length(c->'prizes')=0),
        'opened',exists(select from public.pd_case_openings where login=owner_login and opened_on=today),
        'next_at',((today+1)::timestamp at time zone 'Europe/Moscow'));
    end if;
  end if;
  account := pd_admin_read_private.read(p_token,'me',null)->'user';
  owner_login := account->>'login';
  if p_view in ('config','admin') and coalesce(account->>'role','') not in ('admin','developer') then
    raise sqlstate 'PT403' using message='Недостаточно прав';
  end if;
  if p_view='config' then return to_jsonb(config); end if;
  if p_view='notices' then
    select jsonb_agg(to_jsonb(n) order by n.id desc) into rows
      from (select id,reward_id,status,created_at from public.pd_bonus_notices where login=owner_login and not seen order by id desc limit 25) n;
    return jsonb_build_object('items',coalesce(rows,'[]'::jsonb));
  end if;
  if p_view not in ('admin','mine') or p_view is null then raise sqlstate 'PT400' using message='Неизвестный раздел'; end if;
  select jsonb_agg(to_jsonb(r) order by r.id desc) into rows from (
    select id,login,source,case_key,prize,status,version,created_at from public.pd_bonus_rewards
    where (p_view='admin' or login=owner_login) and (p_status is null or status=p_status)
      and (p_before is null or id<p_before) order by id desc limit 21
  ) r;
  return jsonb_build_object('items',coalesce(rows,'[]'::jsonb),
    'case_count',case when p_view='mine' then (select count(*) from public.pd_case_openings where login=owner_login) end);
end;
$$;
create function public.pd_bonus_read(p_token text,p_view text,p_status text default null,p_before bigint default null)
returns jsonb language sql stable security invoker set search_path=''
as $$ select pd_admin_read_private.bonus(p_token,p_view,p_status,p_before) $$;
revoke execute on function public.pd_bonus_read(text,text,text,bigint),pd_admin_read_private.bonus(text,text,text,bigint) from public;
grant execute on function public.pd_bonus_read(text,text,text,bigint),pd_admin_read_private.bonus(text,text,text,bigint) to anon,authenticated;

create function public.pd_open_case(p_login text,p_roll integer,p_prize_roll integer)
returns jsonb language plpgsql security invoker set search_path='' as $$
declare
  today date := (now() at time zone 'Europe/Moscow')::date;
  config jsonb;
  selected jsonb;
  reward public.pd_bonus_rewards%rowtype;
  counter integer := p_roll;
begin
  perform pg_advisory_xact_lock(hashtextextended('pd-case:'||p_login,0));
  if exists(select from public.pd_case_openings where login=p_login and opened_on=today) then
    raise sqlstate 'PT409' using message='Сегодня кейс уже открыт';
  end if;
  select cases into config from public.pd_case_settings where id=1;
  if exists(select from jsonb_array_elements(config) c where jsonb_array_length(c->'prizes')=0) then
    raise sqlstate 'PT409' using message='Кейсы ещё настраиваются';
  end if;
  for selected in select value from jsonb_array_elements(config) loop
    counter := counter - (selected->>'chance')::integer;
    if counter < 0 then
      insert into public.pd_case_openings(login,opened_on) values(p_login,today);
      insert into public.pd_bonus_rewards(login,source,case_key,prize)
        values(p_login,'case',selected->>'key', (selected->'prizes')->(p_prize_roll % jsonb_array_length(selected->'prizes')))
        returning * into reward;
      return jsonb_build_object('id',reward.id,'case_key',reward.case_key,'prize',reward.prize);
    end if;
  end loop;
  raise sqlstate 'PT400' using message='Неверные параметры розыгрыша';
end;
$$;

create function public.pd_start_prize_range(p_login text)
returns jsonb language plpgsql security invoker set search_path='' as $$
declare
  round public.pd_range_sessions%rowtype;
  settings public.pd_range_settings%rowtype;
  targets jsonb;
begin
  perform pg_advisory_xact_lock(hashtextextended('pd-range:'||p_login,0));
  select * into round from public.pd_range_sessions where login=p_login;
  if found and not round.finished and round.started_at+interval '2 minutes'>now() then
    return to_jsonb(round)-'login'-'finished'-'awards';
  end if;
  select * into settings from public.pd_range_settings where id=1;
  select jsonb_agg(to_jsonb(p) order by p.slot) into targets from (
    select slot,q.id,q.name,q.tier,q.hp,q.armor,q.image_url,q.icon
    from unnest(array['easy','easy','medium','hard','easy','medium','hard']) with ordinality t(tier,slot)
    cross join lateral (
      select * from public.pd_range_prizes r where r.tier=t.tier||left(slot::text,0) and r.is_enabled
      order by random() limit 1
    ) q
  ) p;
  if targets is null then raise sqlstate 'PT409' using message='В тире пока нет призов'; end if;
  insert into public.pd_range_sessions(login,duration,speed,targets) values
    (p_login,coalesce(settings.round_seconds,15),coalesce(settings.speed_multiplier,2.1),targets)
  on conflict(login) do update set id=excluded.id,started_at=excluded.started_at,finished=false,awards=null,
    duration=excluded.duration,speed=excluded.speed,targets=excluded.targets
  returning * into round;
  return to_jsonb(round)-'login'-'finished'-'awards';
end;
$$;

create function public.pd_finish_prize_range(p_login text,p_id uuid,p_slots integer[])
returns jsonb language plpgsql security invoker set search_path='' as $$
declare
  round public.pd_range_sessions%rowtype;
  rows jsonb;
begin
  select * into round from public.pd_range_sessions where login=p_login and id=p_id for update;
  if not found then raise sqlstate 'PT409' using message='Раунд уже завершён'; end if;
  if round.finished then return round.awards; end if;
  if clock_timestamp() < round.started_at+make_interval(secs=>round.duration) or now()>round.started_at+interval '2 minutes' then
    raise sqlstate 'PT409' using message='Раунд больше недоступен или ещё не завершён';
  end if;
  with awards as (
    insert into public.pd_bonus_rewards(login,source,prize)
    select p_login,'range',jsonb_build_object('kind','item','title',t->>'name','image_url',t->>'image_url')
    from jsonb_array_elements(round.targets) t where (t->>'slot')::integer=any(p_slots)
    order by array_position(p_slots,(t->>'slot')::integer)
    returning id,prize
  ) select jsonb_agg(to_jsonb(awards) order by id) into rows from awards;
  rows := coalesce(rows,'[]'::jsonb);
  update public.pd_range_sessions set finished=true,awards=rows where id=p_id;
  return rows;
end;
$$;

create function public.pd_bonus_status(p_id bigint,p_version integer,p_status text,p_admin text)
returns integer language plpgsql security invoker set search_path='' as $$
declare
  reward public.pd_bonus_rewards%rowtype;
begin
  select * into reward from public.pd_bonus_rewards where id=p_id for update;
  if not found then raise sqlstate 'PT404' using message='Приз не найден'; end if;
  if reward.version<>p_version then raise sqlstate 'PT409' using message='Статус уже изменился. Обновите список'; end if;
  if reward.status=p_status then return reward.version; end if;
  update public.pd_bonus_rewards set status=p_status,version=version+1,updated_by=p_admin,updated_at=now() where id=p_id;
  insert into public.pd_bonus_notices(login,reward_id,status) values(reward.login,reward.id,p_status);
  return reward.version+1;
end;
$$;
grant select,update on public.pd_case_settings to service_role;
grant select,insert on public.pd_case_openings,public.pd_bonus_rewards,public.pd_bonus_notices to service_role;
grant select,insert,update on public.pd_range_sessions to service_role;
grant update on public.pd_bonus_rewards,public.pd_bonus_notices to service_role;
revoke execute on function public.pd_open_case(text,integer,integer),public.pd_start_prize_range(text),
  public.pd_finish_prize_range(text,uuid,integer[]),public.pd_bonus_status(bigint,integer,text,text) from public,anon,authenticated;
grant execute on function public.pd_open_case(text,integer,integer),public.pd_start_prize_range(text),
  public.pd_finish_prize_range(text,uuid,integer[]),public.pd_bonus_status(bigint,integer,text,text) to service_role;
notify pgrst,'reload schema';
commit;
