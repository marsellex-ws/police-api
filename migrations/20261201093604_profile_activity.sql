begin;

create table public.pd_profile_visits (
  login text not null,
  kind text not null check (kind in ('site','binder')),
  session_hash text not null,
  created_at timestamptz not null default now(),
  primary key (login, kind, session_hash)
);
create table public.pd_profile_range_rounds (
  login text not null,
  id uuid not null,
  prizes jsonb not null check (jsonb_typeof(prizes)='array' and jsonb_array_length(prizes) between 1 and 100),
  created_at timestamptz not null default now(),
  primary key (login, id)
);
create index pd_profile_range_rounds_recent on public.pd_profile_range_rounds(login, created_at desc);

alter table public.pd_profile_visits enable row level security;
alter table public.pd_profile_range_rounds enable row level security;
revoke all on public.pd_profile_visits, public.pd_profile_range_rounds from public, anon, authenticated;
grant select,insert on public.pd_profile_visits, public.pd_profile_range_rounds to service_role;

create function pd_admin_read_private.profile(p_session_token text, p_offset integer)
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
    'vk_url',coalesce(v.vk_url,'')) into profile_record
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

create function public.pd_self_profile(p_session_token text, p_offset integer default 0)
returns jsonb language sql stable security invoker set search_path=''
as $$ select pd_admin_read_private.profile(p_session_token,p_offset) $$;

create function public.pd_self_reset_password(p_login text,p_session_hash text,p_current text,p_replacement text)
returns boolean language plpgsql security invoker set search_path=''
as $$
declare
  account public.ws_profiles%rowtype;
begin
  select * into account from public.ws_profiles where lower(login)=p_login for update;
  if not found or p_current is null or octet_length(p_current)>72 or char_length(p_replacement) not between 24 and 72
    or account.password_hash is null or extensions.crypt(p_current,account.password_hash) is distinct from account.password_hash
  then return false; end if;
  if not exists (
    select 1 from public.ws_sessions where token_hash=p_session_hash and lower(login)=p_login
      and expires_at>now() and created_at>now()-interval '24 hours'
  ) then return false; end if;
  update public.ws_profiles set password_hash=extensions.crypt(p_replacement,extensions.gen_salt('bf',10)),updated_at=now()
    where login=account.login;
  delete from public.ws_sessions where lower(login)=p_login and token_hash<>p_session_hash;
  return true;
end;
$$;

create function public.pd_minister_locked_slots(p_nickname text default null)
returns jsonb language sql stable security invoker set search_path=''
as $$
  with protected_names as (
    select lower(regexp_replace(btrim(p.nickname),'[[:space:]_]+','_','g')) as name
    from public.ws_profiles p join public.pd_ws_roles r on lower(r.login)=lower(p.login)
    where r.role in ('admin','developer') and nullif(btrim(p.nickname),'') is not null
  )
  select jsonb_build_object(
    'slots',coalesce((select jsonb_agg(l.slot) from public.pd_portal_leadership l
      where l.slot ~ '^(admin|developer)' or lower(regexp_replace(btrim(l.nickname),'[[:space:]_]+','_','g')) in
      (select name from protected_names)), '[]'::jsonb),
    'protected_name', coalesce(lower(regexp_replace(btrim(p_nickname),'[[:space:]_]+','_','g')) in
      (select name from protected_names), false)
  )
$$;

create function pd_admin_read_private.leadership_access(p_session_token text)
returns jsonb language plpgsql stable security definer set search_path=''
as $$
begin
  if coalesce(pd_admin_read_private.read(p_session_token,'me',null)#>>'{user,role}','')
    not in ('minister','admin','developer') then
    raise sqlstate 'PT403' using message='Недостаточно прав';
  end if;
  return public.pd_minister_locked_slots() || jsonb_build_object('ok',true);
end;
$$;

create function public.pd_leadership_access(p_session_token text)
returns jsonb language sql stable security invoker set search_path=''
as $$ select pd_admin_read_private.leadership_access(p_session_token) $$;

revoke execute on function pd_admin_read_private.leadership_access(text), public.pd_leadership_access(text)
  from public,anon,authenticated;
grant execute on function pd_admin_read_private.leadership_access(text), public.pd_leadership_access(text)
  to anon,authenticated;

revoke execute on function public.pd_self_profile(text,integer), pd_admin_read_private.profile(text,integer)
  from public,anon,authenticated;
grant execute on function public.pd_self_profile(text,integer), pd_admin_read_private.profile(text,integer)
  to anon,authenticated;
revoke execute on function public.pd_self_reset_password(text,text,text,text), public.pd_minister_locked_slots(text)
  from public,anon,authenticated;
grant execute on function public.pd_self_reset_password(text,text,text,text), public.pd_minister_locked_slots(text)
  to service_role;

commit;
