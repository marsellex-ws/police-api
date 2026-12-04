begin;

alter table public.pd_quest_members
  add column reprimands text,
  add column blacklist_removed_at timestamptz;
alter table public.pd_quest_rewards add column cost_label text;

update public.pd_quest_rewards set cost_label=case id when 'leader_15' then '150 / 50' when 'leader_22' then '40 / 80' end
where id in ('leader_15','leader_22') and cost is null;
insert into public.pd_quest_rewards(id,title,audience,cost,conditions,requires_approval,active,sort_order)
values
 ('senior_21','Возможность конвертирования баллов на лидерку','senior',0.5,'',true,true,10),
 ('senior_22','Заморозка баллов (макс. 700)','senior',50,'',true,true,11)
on conflict (id) do nothing;

create table public.pd_quest_chief_work (
  id uuid primary key,
  member_id uuid not null references public.pd_quest_members(id),
  department text not null,
  nickname text not null,
  event_date date not null,
  amount numeric(12,2) not null check (amount > 0),
  description text not null,
  recorded_by text not null,
  created_at timestamptz not null default now()
);
create index pd_quest_chief_work_date_idx on public.pd_quest_chief_work(event_date desc,created_at desc);
alter table public.pd_quest_chief_work enable row level security;
revoke all on public.pd_quest_chief_work from public, anon, authenticated;
grant select,insert on public.pd_quest_chief_work to service_role;

create function pd_admin_read_private.quest_workspace(p_session_token text,p_resource text)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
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
  viewer := pd_admin_read_private.read(p_session_token,'me',null)->'user';
  if coalesce(viewer->>'login','')='' then raise sqlstate 'PT401' using message='Войдите в профиль'; end if;
  viewer_role := viewer->>'role';
  viewer_dept := viewer->>'department';
  manager := coalesce(viewer_role in ('minister','admin','developer'),false);

  if p_resource in ('leader-exchange','chief-work') and viewer_role is distinct from 'minister' then
    raise sqlstate 'PT403' using message='Вкладка доступна министру';
  end if;

  if p_resource='rankings' then
    select jsonb_agg(to_jsonb(r) order by r.department,r.balance desc,r.nickname) into items
    from (
      select m.id,m.department,m.nickname,m.track,m.balance,m.warnings,m.reprimands,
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
    select h.id::text,h.department,h.nickname,h.before_points,h.amount,h.after_points,h.description,h.event_date,h.date_text,
      (h.description ~* 'замороз' and h.description !~* 'размороз') as freeze,
      (lower(coalesce(h.source_data->'values'->>7,'')) in ('true','да','1') or coalesce(f.status='thawed',false)) as thawed,
      (f.id is not null) as registered,
      coalesce(manager or (viewer_role='leader' and h.department=viewer_dept),false) as editable
    from public.pd_quest_legacy_history h
    left join public.pd_quest_leader_frozen f on f.source_history_id=h.id::text
    where h.source_sheet=wanted_sheet
      and (p_resource<>'senior-exchange' or manager
        or (viewer_role='leader' and h.department=viewer_dept)
        or (viewer_role='senior' and h.department=viewer_dept and lower(h.nickname)=lower(viewer->>'nickname')))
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
        select l.id,l.department,l.nickname,l.amount,l.description,l.created_at,
          (l.created_at at time zone 'Europe/Moscow')::date as event_date
        from public.pd_quest_ledger l
        join public.pd_quest_requests q on q.id=l.request_id and q.kind='reward' and q.status='approved'
        where l.track=case p_resource when 'senior-exchange' then 'senior' else 'leader' end
          and (p_resource='leader-exchange' or manager or (viewer_role='leader' and l.department=viewer_dept) or q.requested_by=viewer->>'login')
      ) l
    ),'[]'::jsonb);
  end if;
  return jsonb_build_object('ok',true,'items',coalesce(items,'[]'::jsonb));
end;
$$;

create function public.pd_quest_workspace(p_resource text,p_session_token text default null)
returns jsonb language sql stable security invoker set search_path = '' as $$
  select pd_admin_read_private.quest_workspace(p_session_token,p_resource);
$$;

-- Keep the existing generic history reads scoped to the same minister-only archive.
create function pd_admin_read_private.quest_history_visibility(p_session_token text,p_result jsonb)
returns jsonb language sql stable security invoker set search_path = '' as $$
  select case when pd_admin_read_private.read(p_session_token,'me',null)#>>'{user,role}'='minister'
    then p_result
    else jsonb_set(p_result,'{items}',coalesce((
      select jsonb_agg(row.value order by row.position)
      from jsonb_array_elements(p_result->'items') with ordinality as row(value,position)
      where row.value->>'track'='senior'
    ),'[]'::jsonb)) end;
$$;

create or replace function public.pd_portal_read(p_session_token text,p_resource text,p_filters jsonb default '{}'::jsonb)
returns jsonb language sql stable security invoker set search_path = '' as $$
  select case when p_resource='quest-history'
    then pd_admin_read_private.quest_history_visibility(p_session_token,
      pd_admin_read_private.portal_read(p_session_token,p_resource,p_filters))
    else pd_admin_read_private.portal_read(p_session_token,p_resource,p_filters) end;
$$;

create or replace function public.pd_admin_read(p_session_token text,p_resource text,p_search text default null)
returns jsonb language sql volatile security invoker set search_path = '' as $$
  select case when p_resource='quest-history'
    then pd_admin_read_private.quest_history_visibility(p_session_token,
      pd_admin_read_private.read(p_session_token,p_resource,p_search))
    else pd_admin_read_private.read(p_session_token,p_resource,p_search) end;
$$;

revoke all on function pd_admin_read_private.quest_history_visibility(text,jsonb) from public,anon,authenticated;
grant execute on function pd_admin_read_private.quest_history_visibility(text,jsonb) to anon,authenticated,service_role;

create function public.pd_quest_record_chief_work(p_id uuid,p_member uuid,p_date date,p_amount numeric,p_reason text,p_actor text)
returns jsonb language plpgsql security invoker set search_path = '' as $$
declare m public.pd_quest_members%rowtype;
        prior public.pd_quest_chief_work%rowtype;
begin
  if not exists(select 1 from public.pd_ws_roles where login=p_actor and role='minister') then
    raise sqlstate 'PT403' using message='Вкладка доступна министру';
  end if;
  if p_id is null or p_date is null or p_date> (now() at time zone 'Europe/Moscow')::date
    or p_amount is null or p_amount<=0 or p_amount>100000 or round(p_amount,2)<>p_amount
    or coalesce(char_length(btrim(p_reason)),0) not between 1 and 500 then
    raise sqlstate 'PT400' using message='Укажите дату, баллы и причину';
  end if;
  perform pg_advisory_xact_lock(hashtextextended('pd_quest_chief_work:'||p_id::text,0));
  select * into prior from public.pd_quest_chief_work where id=p_id;
  if found then
    if prior.member_id=p_member and prior.event_date=p_date and prior.amount=p_amount
      and prior.description=btrim(p_reason) and prior.recorded_by=p_actor then
      return jsonb_build_object('ok',true);
    end if;
    raise sqlstate 'PT409' using message='Запись уже существует';
  end if;
  select * into m from public.pd_quest_members where id=p_member and track='leader' for update;
  if not found then raise sqlstate 'PT404' using message='Шеф не найден'; end if;
  insert into public.pd_quest_chief_work(id,member_id,department,nickname,event_date,amount,description,recorded_by)
    values(p_id,m.id,m.department,m.nickname,p_date,p_amount,btrim(p_reason),p_actor);
  perform public.pd_quest_adjust_balance(m.department,m.track,m.nickname,p_amount,p_actor,'Начисление за работу шефа');
  return jsonb_build_object('ok',true);
end;
$$;

create function public.pd_quest_mark_exchange_thawed(p_id bigint,p_actor text)
returns jsonb language plpgsql security invoker set search_path = '' as $$
declare h public.pd_quest_legacy_history%rowtype;
        actor public.pd_ws_roles%rowtype;
begin
  select * into actor from public.pd_ws_roles where login=p_actor;
  if not found then raise sqlstate 'PT403' using message='Недостаточно прав'; end if;
  select * into h from public.pd_quest_legacy_history where id=p_id for update;
  if not found then raise sqlstate 'PT404' using message='Операция не найдена'; end if;
  if not coalesce((h.source_sheet='ИСТОРИЯ ОБМЕНА ШЕФОВ' and actor.role='minister') or
       (h.source_sheet='ИСТОРИЯ ОБМЕНА СС' and (actor.role in ('minister','admin','developer') or
        (actor.role='leader' and actor.department=h.department))),false) then
    raise sqlstate 'PT403' using message='Нет доступа к этой записи';
  end if;
  if coalesce(h.description,'') !~* 'замороз' or h.description ~* 'размороз' then
    raise sqlstate 'PT400' using message='Запись не относится к заморозке';
  end if;
  if lower(coalesce(h.source_data->'values'->>7,'')) in ('true','да','1') then
    return jsonb_build_object('ok',true);
  end if;
  if exists(select 1 from public.pd_quest_leader_frozen where source_history_id=h.id::text) then
    raise sqlstate 'PT409' using message='Эта заморозка проводится через реестр замороженных баллов';
  end if;
  if jsonb_typeof(h.source_data->'values') is distinct from 'array' or jsonb_array_length(h.source_data->'values')<7 then
    raise sqlstate 'PT409' using message='Проверьте исходную запись';
  end if;
  update public.pd_quest_legacy_history
    set source_data=jsonb_set(h.source_data,'{values,7}','true'::jsonb,true)
        || jsonb_build_object('thaw_marked_by',p_actor,'thaw_marked_at',now())
  where id=h.id;
  return jsonb_build_object('ok',true);
end;
$$;

revoke all on function pd_admin_read_private.quest_workspace(text,text),public.pd_quest_workspace(text,text) from public,anon,authenticated;
grant execute on function pd_admin_read_private.quest_workspace(text,text),public.pd_quest_workspace(text,text) to anon,authenticated,service_role;
revoke all on function public.pd_quest_record_chief_work(uuid,uuid,date,numeric,text,text),
  public.pd_quest_mark_exchange_thawed(bigint,text) from public,anon,authenticated;
grant execute on function public.pd_quest_record_chief_work(uuid,uuid,date,numeric,text,text),
  public.pd_quest_mark_exchange_thawed(bigint,text) to service_role;

commit;
