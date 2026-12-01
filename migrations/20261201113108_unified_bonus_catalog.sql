begin;
alter table public.pd_homepage_binder add column tile_titles jsonb not null default '{}'::jsonb;
alter table public.pd_portal_user_links add column cover_url text not null default '';

alter table public.pd_range_prizes
  add column uses_scratch boolean not null default false,
  add column case_keys text[] not null default '{}',
  add column kind text not null default 'item' check (kind in ('item','money','pardon','perk')),
  add column amount integer check (amount between 1 and 1000000000),
  add column description text not null default '',
  add column version integer not null default 1,
  add constraint pd_prize_kind_amount check ((kind='money')=(amount is not null)),
  add constraint pd_prize_cases check (
    case_keys <@ array['simple','bronze','silver','gold','police','mythic','epic','legendary','money','loyal']::text[]
    and (not ('money'=any(case_keys)) or kind='money')
    and (not ('loyal'=any(case_keys)) or kind in ('pardon','perk')));
create index pd_prize_case_keys on public.pd_range_prizes using gin (case_keys);

-- Keep earlier standalone case prizes available through the shared catalog.
insert into public.pd_range_prizes(name,tier,hp,armor,image_url,icon,is_enabled,sort_order,case_keys,kind,amount,description)
select left(coalesce(nullif(p->>'title',''),'Приз'),80),'easy',1,0,coalesce(p->>'image_url',''),'🎁',false,0,
  array[c->>'key'],p->>'kind',(p->>'amount')::integer,coalesce(p->>'description','')
from public.pd_case_settings s
cross join lateral jsonb_array_elements(s.cases) c
cross join lateral jsonb_array_elements(coalesce(c->'prizes','[]'::jsonb)) p;

alter table public.pd_bonus_rewards drop constraint pd_bonus_rewards_source_check,
  add constraint pd_bonus_rewards_source_check check (source in ('case','range','scratch'));

create table public.pd_scratch_openings (
  login text not null,
  opened_on date not null,
  primary key (login,opened_on)
);
alter table public.pd_scratch_openings enable row level security;
revoke all on public.pd_scratch_openings from public,anon,authenticated;
grant select,insert on public.pd_scratch_openings to service_role;

insert into storage.buckets(id,name,public,file_size_limit,allowed_mime_types)
values ('pd-portal-pictures','pd-portal-pictures',true,2097152,array['image/webp']);
create policy pd_portal_pictures_server_insert on storage.objects as restrictive for insert to anon,authenticated
  with check (bucket_id<>'pd-portal-pictures');
create policy pd_portal_pictures_server_update on storage.objects as restrictive for update to anon,authenticated
  using (bucket_id<>'pd-portal-pictures') with check (bucket_id<>'pd-portal-pictures');
create policy pd_portal_pictures_server_delete on storage.objects as restrictive for delete to anon,authenticated
  using (bucket_id<>'pd-portal-pictures');

create function pd_admin_read_private.case_catalog_ready(config jsonb)
returns boolean language sql stable security invoker set search_path='' as $$
  select not exists (
    select from jsonb_array_elements(config) c
    where not exists (select from public.pd_range_prizes p where p.case_keys @> array[c->>'key'])
  )
$$;
revoke execute on function pd_admin_read_private.case_catalog_ready(jsonb) from public,anon,authenticated;
grant usage on schema pd_admin_read_private to service_role;
grant execute on function pd_admin_read_private.case_catalog_ready(jsonb) to service_role;

create function pd_admin_read_private.prize_snapshot(p public.pd_range_prizes)
returns jsonb language sql immutable security invoker set search_path='' as $$
  select jsonb_build_object('kind',p.kind,'title',p.name,'amount',p.amount,
    'description',p.description,'image_url',p.image_url)
$$;
revoke execute on function pd_admin_read_private.prize_snapshot(public.pd_range_prizes) from public,anon,authenticated;
grant execute on function pd_admin_read_private.prize_snapshot(public.pd_range_prizes) to service_role;

create function public.pd_open_scratch(p_login text)
returns jsonb language plpgsql security invoker set search_path='' as $$
declare
  today date := (now() at time zone 'Europe/Moscow')::date;
  selection jsonb;
  reward_id bigint;
begin
  perform pg_advisory_xact_lock(hashtextextended('pd-scratch:'||p_login,0));
  if exists(select from public.pd_scratch_openings where login=p_login and opened_on=today) then
    raise sqlstate 'PT409' using message='Сегодня скретч уже открыт';
  end if;
  select pd_admin_read_private.prize_snapshot(p) into selection from public.pd_range_prizes p
    where p.uses_scratch order by extensions.gen_random_bytes(16) limit 1;
  if selection is null then raise sqlstate 'PT409' using message='В скретче пока нет призов'; end if;
  insert into public.pd_scratch_openings(login,opened_on) values(p_login,today);
  insert into public.pd_bonus_rewards(login,source,prize) values(p_login,'scratch',selection) returning id into reward_id;
  return jsonb_build_object('id',reward_id,'prize',selection);
end;
$$;
revoke execute on function public.pd_open_scratch(text) from public,anon,authenticated;
grant execute on function public.pd_open_scratch(text) to service_role;

create or replace function public.pd_open_case(p_login text,p_roll integer,p_prize_roll integer)
returns jsonb language plpgsql security invoker set search_path='' as $$
declare
  today date := (now() at time zone 'Europe/Moscow')::date;
  config jsonb;
  selected jsonb;
  selection jsonb;
  selected_key text;
  reward_id bigint;
  counter integer := p_roll;
begin
  perform pg_advisory_xact_lock(hashtextextended('pd-case:'||p_login,0));
  if exists(select from public.pd_case_openings where login=p_login and opened_on=today) then
    raise sqlstate 'PT409' using message='Сегодня кейс уже открыт';
  end if;
  select cases into config from public.pd_case_settings where id=1;
  if not pd_admin_read_private.case_catalog_ready(config) then
    raise sqlstate 'PT409' using message='Кейсы ещё настраиваются';
  end if;
  for selected in select value from jsonb_array_elements(config) loop
    counter := counter - (selected->>'chance')::integer;
    if counter < 0 then
      selected_key := selected->>'key';
      select pd_admin_read_private.prize_snapshot(p) into selection from public.pd_range_prizes p
        where p.case_keys @> array[selected_key] order by extensions.gen_random_bytes(16) limit 1;
      if selection is null then raise sqlstate 'PT409' using message='Кейсы ещё настраиваются'; end if;
      insert into public.pd_case_openings(login,opened_on) values(p_login,today);
      insert into public.pd_bonus_rewards(login,source,case_key,prize)
        values(p_login,'case',selected_key,selection) returning id into reward_id;
      return jsonb_build_object('id',reward_id,'case_key',selected_key,'prize',selection);
    end if;
  end loop;
  raise sqlstate 'PT400' using message='Неверные параметры розыгрыша';
end;
$$;

create or replace function pd_admin_read_private.bonus(p_token text,p_view text,p_status text,p_before bigint)
returns jsonb language plpgsql stable security definer set search_path='' as $$
declare
  account jsonb;
  owner_login text;
  config public.pd_case_settings%rowtype;
  today date := (now() at time zone 'Europe/Moscow')::date;
  rows jsonb;
begin
  if p_view in ('cases','config','scratch') then
    select * into config from public.pd_case_settings where id=1;
    if p_view in ('cases','scratch') then
      if nullif(p_token,'') is not null then
        owner_login := pd_admin_read_private.read(p_token,'me',null)->'user'->>'login';
      end if;
      if p_view='scratch' then
        return jsonb_build_object('ready',exists(select from public.pd_range_prizes where uses_scratch),
          'opened',exists(select from public.pd_scratch_openings where login=owner_login and opened_on=today));
      end if;
      return jsonb_build_object('ready',pd_admin_read_private.case_catalog_ready(config.cases),
        'opened',exists(select from public.pd_case_openings where login=owner_login and opened_on=today),
        'next_at',((today+1)::timestamp at time zone 'Europe/Moscow'));
    end if;
  end if;
  account := pd_admin_read_private.read(p_token,'me',null)->'user';
  owner_login := account->>'login';
  if p_view in ('config','admin','catalog') and coalesce(account->>'role','') not in ('admin','developer') then
    raise sqlstate 'PT403' using message='Недостаточно прав';
  end if;
  if p_view='config' then
    return jsonb_build_object('version',config.version,'cases',(select jsonb_agg(c-'prizes' order by n)
      from jsonb_array_elements(config.cases) with ordinality t(c,n)));
  end if;
  if p_view='catalog' then
    select jsonb_agg(to_jsonb(p)-'updated_at'-'updated_by' order by p.sort_order,p.id) into rows
      from (select * from public.pd_range_prizes order by sort_order,id offset greatest(p_before,0) limit 31) p;
    return jsonb_build_object('items',coalesce(rows,'[]'::jsonb));
  end if;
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

create or replace function public.pd_start_prize_range(p_login text)
returns jsonb language plpgsql security invoker set search_path='' as $$
declare
  round public.pd_range_sessions%rowtype;
  settings public.pd_range_settings%rowtype;
  targets jsonb;
begin
  perform pg_advisory_xact_lock(hashtextextended('pd-range:'||p_login,0));
  select * into round from public.pd_range_sessions where login=p_login;
  if found and not round.finished and round.started_at+make_interval(secs=>round.duration+120)>now() then
    return to_jsonb(round)-'login'-'finished'-'awards';
  end if;
  select * into settings from public.pd_range_settings where id=1;
  select jsonb_agg(to_jsonb(p) order by p.slot) into targets from (
    select slot,q.id,q.name,q.tier,q.hp,q.armor,q.image_url,q.icon,q.kind,q.amount,q.description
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

create or replace function public.pd_finish_prize_range(p_login text,p_id uuid,p_slots integer[])
returns jsonb language plpgsql security invoker set search_path='' as $$
declare
  round public.pd_range_sessions%rowtype;
  rows jsonb;
begin
  select * into round from public.pd_range_sessions where login=p_login and id=p_id for update;
  if not found then raise sqlstate 'PT409' using message='Раунд уже завершён'; end if;
  if round.finished then return round.awards; end if;
  if clock_timestamp() < round.started_at+make_interval(secs=>round.duration) or now()>round.started_at+make_interval(secs=>round.duration+120) then
    raise sqlstate 'PT409' using message='Раунд больше недоступен или ещё не завершён';
  end if;
  with awards as (
    insert into public.pd_bonus_rewards(login,source,prize)
    select p_login,'range',jsonb_build_object('kind',coalesce(t->>'kind','item'),'title',t->>'name','image_url',t->>'image_url',
      'amount',t->'amount','description',t->>'description')
    from jsonb_array_elements(round.targets) t where (t->>'slot')::integer=any(p_slots)
    order by array_position(p_slots,(t->>'slot')::integer)
    returning id,prize
  ) select jsonb_agg(to_jsonb(awards) order by id) into rows from awards;
  rows := coalesce(rows,'[]'::jsonb);
  update public.pd_range_sessions set finished=true,awards=rows where id=p_id;
  return rows;
end;
$$;

create or replace function pd_admin_read_private.profile(p_session_token text, p_offset integer)
returns jsonb language plpgsql stable security definer set search_path=''
as $$
declare
  account jsonb := pd_admin_read_private.read(p_session_token,'me',null)->'user';
  owner_login text := account->>'login';
  result jsonb;
  profile_record jsonb;
  metrics jsonb;
  total numeric;
begin
  if p_offset is null or p_offset < 0 then raise sqlstate 'PT400' using message='Неверная страница'; end if;
  select jsonb_build_object('created_at',p.created_at,'balance',p.balance,
    'vk_url',coalesce(v.vk_url,''),'cover_url',coalesce(v.cover_url,'')) into profile_record
  from public.ws_profiles p left join public.pd_portal_user_links v on v.login=owner_login
  where lower(p.login)=owner_login limit 1;

  select jsonb_build_object(
    'jail',count(*) filter (where action_type='JAIL'),
    'thefts',count(*) filter (where action_type in ('UGON0','UGON1','UGON2')),
    'liquidations',count(*) filter (where action_type='LIQUIDATION'),
    'fines',count(*) filter (where action_type='FINE')),
    coalesce(sum(amount) filter (where amount>0 and entry_kind like '%reward%' and entry_kind<>'goal_reward'),0)
  into metrics,total
  from public.ws_earnings where login=owner_login and cancelled_at is null;
  total := total + coalesce((select sum(reward_amount) from public.ws_goal_completions where login=owner_login),0);

  select coalesce(jsonb_agg(to_jsonb(r) order by r.created_at desc,r.source,r.entry_key), '[]'::jsonb) into result
  from (
    select * from (
      select e.created_at, 'ws' as source, coalesce(nullif(e.description,''),'Награда World Script') as title,
        e.amount, e.id::text as entry_key
      from public.ws_earnings e
      where e.login=owner_login and e.cancelled_at is null and e.amount>0 and e.entry_kind like '%reward%' and entry_kind<>'goal_reward'
      union all
      select g.completed_at, 'ws', 'Награда за цель World Script',g.reward_amount,g.id::text
      from public.ws_goal_completions g where g.login=owner_login and g.reward_amount>0
      union all
      select coalesce(q.reviewed_at,q.created_at), 'quest', q.item_title, null::numeric, q.id::text
      from public.pd_quest_requests q
      where q.requested_by=owner_login and q.kind='reward' and q.status='approved'
      union all
      select t.created_at, 'range', prize.name, null::numeric, t.id::text||':'||prize.position
      from public.pd_profile_range_rounds t
      cross join lateral jsonb_array_elements_text(t.prizes) with ordinality as prize(name,position)
      where t.login=owner_login
    ) combined
    order by created_at desc,source,entry_key offset p_offset limit 21
  ) r;

  return jsonb_build_object('ok',true,'profile',account||coalesce(profile_record,'{}'::jsonb),'reward_total',total,
    'rewards',result,'metrics',metrics||jsonb_build_object(
      'site',(select count(*) from public.pd_profile_visits where login=owner_login and kind='site'),
      'binder',(select count(*) from public.pd_profile_visits where login=owner_login and kind='binder'),
      'ws_sessions',(select count(distinct session_id) from public.ws_online_presence where login=owner_login)
    ));
end;
$$;

create or replace function public.pd_minister_locked_slots(p_nickname text default null)
returns jsonb language sql stable security invoker set search_path=''
as $$
  with protected_names as (
    select lower(regexp_replace(btrim(p.nickname),'[[:space:]_]+','_','g')) as name
    from public.ws_profiles p join public.pd_ws_roles r on lower(r.login)=lower(p.login)
    where r.role in ('admin','developer','minister') and nullif(btrim(p.nickname),'') is not null
  )
  select jsonb_build_object(
    'slots',coalesce((select jsonb_agg(l.slot) from public.pd_portal_leadership l
      where l.slot not in ('leader_lspd','leader_sfpd','leader_lvpd','swat_commander') or lower(regexp_replace(btrim(l.nickname),'[[:space:]_]+','_','g')) in
      (select name from protected_names)), '[]'::jsonb),
    'protected_name', coalesce(lower(regexp_replace(btrim(p_nickname),'[[:space:]_]+','_','g')) in
      (select name from protected_names), false)
  )
$$;

notify pgrst,'reload schema';
commit;
