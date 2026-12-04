begin;

-- Keep administrator and developer permissions aligned at the database boundary.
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
  viewer := pd_admin_read_private.read(p_session_token,'me',null)->'user';
  if coalesce(viewer->>'login','')='' then raise sqlstate 'PT401' using message='Войдите в профиль'; end if;
  viewer_role := viewer->>'role';
  viewer_dept := viewer->>'department';
  manager := coalesce(viewer_role in ('minister','admin','developer'),false);

  if p_resource in ('leader-exchange','chief-work') and not manager then
    raise sqlstate 'PT403' using message='Раздел доступен руководству';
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
$function$;

CREATE OR REPLACE FUNCTION pd_admin_read_private.quest_history_visibility(p_session_token text, p_result jsonb)
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  select case when pd_admin_read_private.read(p_session_token,'me',null)#>>'{user,role}' in ('minister','admin','developer')
    then p_result
    else jsonb_set(p_result,'{items}',coalesce((
      select jsonb_agg(row.value order by row.position)
      from jsonb_array_elements(p_result->'items') with ordinality as row(value,position)
      where row.value->>'track'='senior'
    ),'[]'::jsonb)) end;
$function$;

CREATE OR REPLACE FUNCTION public.pd_quest_record_chief_work(p_id uuid, p_member uuid, p_date date, p_amount numeric, p_reason text, p_actor text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
declare m public.pd_quest_members%rowtype;
        prior public.pd_quest_chief_work%rowtype;
begin
  perform 1 from public.pd_ws_roles where login=p_actor and role in ('minister','admin','developer') for share;
  if not found then
    raise sqlstate 'PT403' using message='Раздел доступен руководству';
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
$function$;

CREATE OR REPLACE FUNCTION public.pd_quest_mark_exchange_thawed(p_id bigint, p_actor text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
declare h public.pd_quest_legacy_history%rowtype;
        actor public.pd_ws_roles%rowtype;
begin
  select * into actor from public.pd_ws_roles where login=p_actor for share;
  if not found then raise sqlstate 'PT403' using message='Недостаточно прав'; end if;
  select * into h from public.pd_quest_legacy_history where id=p_id for update;
  if not found then raise sqlstate 'PT404' using message='Операция не найдена'; end if;
  if not coalesce((h.source_sheet='ИСТОРИЯ ОБМЕНА ШЕФОВ' and actor.role in ('minister','admin','developer')) or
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
$function$;

CREATE OR REPLACE FUNCTION public.pd_ws_role_assign(p_actor text, p_target text, p_role text, p_dept text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE a public.pd_ws_roles%ROWTYPE; r public.pd_ws_roles%ROWTYPE;
v_actor text:=lower(btrim(p_actor)); v_target text:=lower(btrim(p_target));
BEGIN
 PERFORM pg_catalog.pg_advisory_xact_lock(390018201);
 SELECT * INTO a FROM public.pd_ws_roles WHERE login=v_actor;
 IF NOT FOUND OR a.role NOT IN ('developer','admin','minister') THEN RAISE EXCEPTION 'not_authorized'; END IF;
 IF v_actor=v_target THEN RAISE EXCEPTION 'self_assignment_not_allowed'; END IF;
 IF NOT EXISTS(SELECT 1 FROM public.ws_profiles WHERE lower(login)=v_target AND password_hash IS NOT NULL)
 THEN RAISE EXCEPTION 'target_not_found'; END IF;
 IF p_role NOT IN ('developer','admin','minister','leader','senior') THEN RAISE EXCEPTION 'invalid_role'; END IF;
 IF (p_role IN ('developer','admin','minister') AND p_dept<>'ALL')
 OR (p_role IN ('leader','senior') AND p_dept NOT IN ('LSPD','SFPD','LVPD'))
 THEN RAISE EXCEPTION 'invalid_department'; END IF;
 IF a.role='minister' AND p_role NOT IN ('leader','senior') THEN RAISE EXCEPTION 'not_authorized'; END IF;
 SELECT * INTO r FROM public.pd_ws_roles WHERE login=v_target;
 IF FOUND AND a.role='minister' THEN RAISE EXCEPTION 'target_already_assigned'; END IF;
 IF FOUND AND r.role='developer' AND
 (SELECT count(*) FROM public.pd_ws_roles WHERE role='developer')=1
 THEN RAISE EXCEPTION 'last_developer_protected'; END IF;
 IF FOUND THEN
   UPDATE public.pd_ws_roles
   SET role=p_role, department=p_dept, assigned_by=v_actor, assigned_at=now() WHERE login=v_target;
 ELSE
   INSERT INTO public.pd_ws_roles(login,role,department,assigned_by)
   VALUES(v_target,p_role,p_dept,v_actor);
 END IF;
 INSERT INTO public.pd_ws_role_events(actor_login,target_login,action,role,department)
 VALUES(v_actor,v_target,CASE WHEN r.login IS NULL THEN 'grant' ELSE 'change' END,p_role,p_dept);
 RETURN jsonb_build_object('status','approved');
END; $function$;

CREATE OR REPLACE FUNCTION public.pd_ws_role_revoke(p_actor text, p_target text)
 RETURNS boolean
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE a public.pd_ws_roles%ROWTYPE; r public.pd_ws_roles%ROWTYPE;
BEGIN
 PERFORM pg_catalog.pg_advisory_xact_lock(390018201);
 IF lower(btrim(p_actor))=lower(btrim(p_target)) THEN RAISE EXCEPTION 'self_revoke_not_allowed'; END IF;
 SELECT * INTO a FROM public.pd_ws_roles WHERE login=lower(btrim(p_actor));
 SELECT * INTO r FROM public.pd_ws_roles WHERE login=lower(btrim(p_target));
 IF r.role IS NULL THEN RETURN false; END IF;
 IF r.role='developer' AND
 (SELECT count(*) FROM public.pd_ws_roles WHERE role='developer')=1
 THEN RAISE EXCEPTION 'last_developer_protected'; END IF;
 IF NOT coalesce(
  a.role IN ('admin','developer') OR
  (a.role='minister' AND r.role IN ('leader','senior')), false
 ) THEN RAISE EXCEPTION 'not_authorized'; END IF;
 DELETE FROM public.pd_ws_roles WHERE login=r.login;
 INSERT INTO public.pd_ws_role_events(actor_login,target_login,action,role,department)
 VALUES(a.login,r.login,'revoke',r.role,r.department);
 RETURN true;
END; $function$;

CREATE OR REPLACE FUNCTION public.pd_portal_admin_reset_password(p_actor text, p_target text, p_new_password text)
 RETURNS boolean
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare v_actor_role text;v_target_role text;v_target text;
begin
 select role into v_actor_role from public.pd_ws_roles where lower(login)=lower(btrim(p_actor)) limit 1;
 if coalesce(v_actor_role,'') not in ('admin','developer') then return false;end if;
 select login into v_target from public.ws_profiles where lower(login)=lower(btrim(p_target)) limit 1 for update;
 if v_target is null then return false;end if;
 if lower(v_target)=lower(btrim(p_actor)) then return false;end if;
 select role into v_target_role from public.pd_ws_roles where lower(login)=lower(v_target) limit 1;
 if v_target_role='developer' then return false;end if;
 if coalesce(char_length(p_new_password),0)<16 or char_length(p_new_password)>72 then return false;end if;
 update public.ws_profiles set password_hash=extensions.crypt(p_new_password,extensions.gen_salt('bf',10)),updated_at=now() where login=v_target;
 delete from public.ws_sessions where lower(login)=lower(v_target);
 insert into public.pd_portal_admin_events(actor,target,action) values(lower(btrim(p_actor)),v_target,'reset_password');
 return true;
end;$function$;

revoke execute on function public.pd_quest_record_chief_work(uuid,uuid,date,numeric,text,text),
  public.pd_quest_mark_exchange_thawed(bigint,text), public.pd_ws_role_assign(text,text,text,text),
  public.pd_ws_role_revoke(text,text),public.pd_portal_admin_reset_password(text,text,text)
  from public,anon,authenticated;
grant execute on function public.pd_quest_record_chief_work(uuid,uuid,date,numeric,text,text),
  public.pd_quest_mark_exchange_thawed(bigint,text), public.pd_ws_role_assign(text,text,text,text),
  public.pd_ws_role_revoke(text,text),public.pd_portal_admin_reset_password(text,text,text) to service_role;

commit;
