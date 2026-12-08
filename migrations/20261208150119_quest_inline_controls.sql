begin;

alter table public.pd_quest_members add column display_nickname text;
create unique index pd_quest_senior_display_name on public.pd_quest_members
  (department,lower(coalesce(display_nickname,nickname))) where track='senior';

create table pd_admin_read_private.quest_manual_exchange (
  id uuid primary key,
  member_id uuid not null references public.pd_quest_members(id),
  track text not null check(track in ('leader','senior')),
  department text not null check(department in ('LSPD','SFPD','LVPD')),
  nickname text not null,
  event_date date not null,
  before_points numeric(12,2) not null check(before_points>=0),
  amount numeric(12,2) not null check(amount<>0 and abs(amount)<=1000000),
  description text not null check(char_length(description) between 1 and 500),
  created_by text not null,
  created_at timestamptz not null default now(),
  check(before_points+amount>=0)
);
create index quest_manual_exchange_recent on pd_admin_read_private.quest_manual_exchange(track,created_at desc);
alter table pd_admin_read_private.quest_manual_exchange enable row level security;
revoke all on pd_admin_read_private.quest_manual_exchange from public,anon,authenticated,service_role;

create function pd_admin_read_private.record_quest_exchange(
  p_id uuid,p_member uuid,p_track text,p_date date,p_before numeric,p_amount numeric,p_description text,p_actor text
)
returns jsonb language plpgsql security definer set search_path='' as $$
declare
  actor public.pd_ws_roles%rowtype;
  member public.pd_quest_members%rowtype;
  prior pd_admin_read_private.quest_manual_exchange%rowtype;
begin
  select * into actor from public.pd_ws_roles where login=p_actor for share;
  if not found or actor.role not in ('admin','developer','minister','leader') then
    raise sqlstate 'PT403' using message='Недостаточно прав';
  end if;
  select * into member from public.pd_quest_members where id=p_member for share;
  if not found or member.track is distinct from p_track or member.track not in ('leader','senior') then
    raise sqlstate 'PT404' using message='Участник не найден';
  end if;
  if actor.role='leader' and (member.track<>'senior' or actor.department is distinct from member.department) then
    raise sqlstate 'PT403' using message='Недостаточно прав';
  end if;
  if p_id is null or p_date is null or p_date>(now() at time zone 'Europe/Moscow')::date
    or p_before is null or p_before not between 0 and 1000000000 or p_before<>round(p_before,2)
    or p_amount is null or not (abs(p_amount)>0 and abs(p_amount)<=1000000) or p_amount<>round(p_amount,2)
    or p_before+p_amount<0 or coalesce(char_length(btrim(p_description)),0) not between 1 and 500 then
    raise sqlstate 'PT400' using message='Проверьте данные обмена';
  end if;
  insert into pd_admin_read_private.quest_manual_exchange
    (id,member_id,track,department,nickname,event_date,before_points,amount,description,created_by)
  values(p_id,member.id,member.track,member.department,coalesce(member.display_nickname,member.nickname),
    p_date,p_before,p_amount,btrim(p_description),actor.login)
  on conflict (id) do nothing;
  if not found then
    select * into prior from pd_admin_read_private.quest_manual_exchange where id=p_id;
    if prior.member_id is distinct from p_member or prior.created_by is distinct from p_actor
      or prior.event_date is distinct from p_date or prior.before_points is distinct from p_before
      or prior.amount is distinct from p_amount or prior.description is distinct from btrim(p_description) then
      raise sqlstate 'PT409' using message='Запись уже была добавлена';
    end if;
  end if;
  return jsonb_build_object('ok',true);
end;
$$;

create function public.pd_record_quest_exchange(
  p_id uuid,p_member uuid,p_track text,p_date date,p_before numeric,p_amount numeric,p_description text,p_actor text
)
returns jsonb language sql security invoker set search_path='' as $$
  select pd_admin_read_private.record_quest_exchange(p_id,p_member,p_track,p_date,p_before,p_amount,p_description,p_actor);
$$;

revoke all on function pd_admin_read_private.record_quest_exchange(uuid,uuid,text,date,numeric,numeric,text,text),
  public.pd_record_quest_exchange(uuid,uuid,text,date,numeric,numeric,text,text) from public,anon,authenticated;
grant execute on function pd_admin_read_private.record_quest_exchange(uuid,uuid,text,date,numeric,numeric,text,text),
  public.pd_record_quest_exchange(uuid,uuid,text,date,numeric,numeric,text,text) to service_role;

CREATE OR REPLACE FUNCTION pd_admin_read_private.quest_workspace(p_session_token text, p_resource text)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  viewer jsonb;
  viewer_role text;
  viewer_dept text;
  manager boolean;
  wanted_sheet text;
  items jsonb;
begin
  if p_resource='rewards' then
    select jsonb_agg(to_jsonb(r) order by r.sort_order,r.id) into items from (
      select id,title,audience,cost,cost_label,conditions,sort_order
      from public.pd_quest_rewards where active
    ) r;
    return jsonb_build_object('ok',true,'items',coalesce(items,'[]'::jsonb));
  end if;
  if p_session_token is not null then
    viewer := pd_admin_read_private.read(p_session_token,'me',null)->'user';
    if coalesce(viewer->>'login','')='' then
      raise sqlstate 'PT401' using message='Войдите в профиль';
    end if;
  elsif p_resource is distinct from 'rankings' and p_resource is distinct from 'senior-exchange' then
    raise sqlstate 'PT401' using message='Войдите в профиль';
  end if;
  viewer_role := viewer->>'role';
  viewer_dept := viewer->>'department';
  manager := coalesce(viewer_role in ('minister','admin','developer'),false);

  if p_resource in ('leader-exchange','chief-work') and not manager then
    raise sqlstate 'PT403' using message='Раздел доступен руководству';
  end if;

  if p_resource='rankings' then
    select jsonb_agg(to_jsonb(r) order by r.department,r.balance desc,r.nickname) into items
    from (
      select case when viewer is not null then m.id end as id,m.department,coalesce(m.display_nickname,m.nickname) as nickname,m.track,m.balance,m.warnings,m.reprimands,
        case when manager or m.department=viewer_dept then m.proof end as proof,
        case when manager or (viewer_role='leader' and m.department=viewer_dept)
          then m.account_number end as account_number,
        case when manager or (viewer_role='leader' and m.department=viewer_dept) then m.note end as note,
        coalesce(manager or (viewer_role='leader' and m.department=viewer_dept and m.track in ('senior','blacklist')),false) as editable
      from public.pd_quest_members m
      where (m.track in ('leader','senior') or (m.track='blacklist' and m.blacklist_removed_at is null
          and (manager or m.department=viewer_dept)))
        and m.department in ('LSPD','SFPD','LVPD')
    ) r;
    return jsonb_build_object('ok',true,'items',coalesce(items,'[]'::jsonb));
  end if;

  wanted_sheet := case p_resource when 'senior-exchange' then 'ИСТОРИЯ ОБМЕНА СС'
    when 'leader-exchange' then 'ИСТОРИЯ ОБМЕНА ШЕФОВ' when 'chief-work' then 'УЧЁТ РАБОТЫ ШЕФОВ' end;
  if wanted_sheet is null then raise sqlstate 'PT404' using message='Раздел не найден'; end if;

  select jsonb_agg(to_jsonb(r)) into items from (
    select case when viewer is not null then h.id::text end as id,h.department,h.nickname,h.before_points,h.amount,h.after_points,h.description,h.event_date,h.date_text,
      (h.description ~* 'замороз' and h.description !~* 'размороз') as freeze,
      (lower(coalesce(h.source_data->'values'->>7,'')) in ('true','да','1') or coalesce(f.status='thawed',false)) as thawed,
      (f.id is not null) as registered,
      coalesce(manager or (viewer_role='leader' and h.department=viewer_dept),false) as editable
    from public.pd_quest_legacy_history h
    left join public.pd_quest_leader_frozen f on f.source_history_id=h.id::text
    where h.source_sheet=wanted_sheet
    order by h.event_date desc nulls last,h.id desc
  ) r;
  if p_resource='chief-work' then
    items := coalesce(items,'[]'::jsonb) || coalesce((
      select jsonb_agg(to_jsonb(w) order by w.event_date desc,w.created_at desc) from (
        select id,department,nickname,event_date,amount,description,created_at from public.pd_quest_chief_work
      ) w
    ),'[]'::jsonb);
  elsif p_resource in ('senior-exchange','leader-exchange') then
    items := coalesce(items,'[]'::jsonb) || coalesce((
      select jsonb_agg(to_jsonb(l) order by l.event_date desc,l.created_at desc) from (
        select case when viewer is not null then l.id end as id,l.department,l.nickname,l.amount,l.description,l.created_at,
          (l.created_at at time zone 'Europe/Moscow')::date as event_date
        from public.pd_quest_ledger l
        join public.pd_quest_requests q on q.id=l.request_id and q.kind='reward' and q.status='approved'
        where l.track=case p_resource when 'senior-exchange' then 'senior' else 'leader' end
      ) l
    ),'[]'::jsonb);
  end if;
  if p_resource in ('senior-exchange','leader-exchange') then
    items := coalesce((
      select jsonb_agg(jsonb_build_object(
        'department',x.department,'nickname',x.nickname,'event_date',x.event_date,
        'before_points',x.before_points,'amount',x.amount,'after_points',x.before_points+x.amount,
        'description',x.description,'created_at',x.created_at,'manual',true
      ) order by x.created_at desc,x.id)
      from pd_admin_read_private.quest_manual_exchange x
      where x.track=case p_resource when 'senior-exchange' then 'senior' else 'leader' end
    ),'[]'::jsonb) || coalesce(items,'[]'::jsonb);
  end if;
  return jsonb_build_object('ok',true,'items',coalesce(items,'[]'::jsonb));
end;
$function$;

commit;
