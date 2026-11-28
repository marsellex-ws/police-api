begin;

-- Keep credential verification and WS session issuance in the existing WS RPC.
create table pd_admin_read_private.portal_signin_window (
  login_hash text primary key,
  window_started timestamptz not null,
  attempts integer not null
);
alter table pd_admin_read_private.portal_signin_window enable row level security;

create function pd_admin_read_private.portal_login(p_login text, p_password text)
returns jsonb language plpgsql security definer set search_path = ''
as $$
declare
  v_login text := lower(btrim(coalesce(p_login, '')));
  v_attempts integer;
  v_result jsonb;
begin
  if v_login !~ '^[a-z0-9_.-]{3,32}$' or coalesce(char_length(p_password),0) not between 1 and 128
     or not exists (select 1 from public.ws_profiles where lower(login)=v_login) then
    return jsonb_build_object('ok',false,'status',401,'error','Неверный логин или пароль');
  end if;
  -- Returning the outcome commits the attempt counter even when credentials fail.
  insert into pd_admin_read_private.portal_signin_window as w values (
    encode(extensions.digest(v_login,'sha256'),'hex'), now(), 1
  )
  on conflict (login_hash) do update
    set attempts = case when w.window_started < now() - interval '5 minutes' then 1 else least(w.attempts+1,13) end,
        window_started = case when w.window_started < now() - interval '5 minutes' then now() else w.window_started end
  returning attempts into v_attempts;
  if v_attempts > 12 then
    return jsonb_build_object('ok',false,'status',429,'error','Слишком много попыток. Повторите через несколько минут.');
  end if;
  v_result := public.ws_profile_login(v_login,p_password);
  if coalesce(v_result->>'ok','0') <> '1' or coalesce(v_result->>'session_token','') !~ '^[a-f0-9]{64}$' then
    return jsonb_build_object('ok',false,'status',401,'error','Неверный логин или пароль');
  end if;
  delete from pd_admin_read_private.portal_signin_window
  where login_hash = encode(extensions.digest(v_login,'sha256'),'hex');
  return jsonb_build_object('ok',true,'session_token',v_result->>'session_token','expires_at',now()+interval '24 hours');
end;
$$;

create function public.pd_portal_login(p_login text, p_password text)
returns jsonb language sql security invoker set search_path = ''
as $$ select pd_admin_read_private.portal_login(p_login,p_password) $$;

-- Protected reads use the same read-only WS identity as the rest of the portal.
create function pd_admin_read_private.portal_read(p_session_token text, p_resource text, p_filters jsonb)
returns jsonb language plpgsql stable security definer set search_path = ''
as $$
declare
  v_user jsonb := (pd_admin_read_private.read(p_session_token,'me',null))->'user';
  v_role text := v_user->>'role';
  v_login text := v_user->>'login';
  v_nick text := v_user->>'nickname';
  v_dept text := nullif(v_user->>'department','');
  v_filter text := p_filters->>'department';
  v_track text := case when v_role='leader' then 'leader' else 'senior' end;
  v_admin boolean := coalesce(v_role in ('admin','developer'),false);
  v_manager boolean := coalesce(v_role in ('admin','developer','minister'),false);
  v_leader boolean := coalesce(v_role='leader' and v_dept in ('LSPD','SFPD','LVPD'),false);
  v_items jsonb;
  v_extra jsonb;
  v_exam text := coalesce(p_filters->>'exam_slug','');
  v_status text := coalesce(p_filters->>'status','');
  v_limit integer;
  v_offset integer;
  v_attempt jsonb;
  v_snapshot boolean;
begin
  if v_dept not in ('LSPD','SFPD','LVPD') then v_dept := null; end if;
  if v_filter is not null and v_filter not in ('LSPD','SFPD','LVPD') then v_filter := null; end if;
  case p_resource
  when 'quest-bootstrap' then
    select to_jsonb(m) into v_extra from (
      select id,department,nickname,account_number,track,balance,warnings,proof,note,updated_at
      from public.pd_quest_members
      where v_role in ('senior','leader') and department=v_dept and track=v_track and lower(nickname)=lower(v_nick)
      limit 1
    ) m;
    return jsonb_build_object(
      'ok',true,'me',jsonb_build_object('nickname',v_nick,'login',v_login,'role',v_role,'department',v_dept,
        'permissions',case when v_manager then 'all' when v_leader then 'leader' else 'self' end,'track',v_track),
      'member',v_extra,
      'jobs',coalesce((select jsonb_agg(to_jsonb(j) order by j.sort_order) from (
        select id,title,audience,points_min,points_max,calc_type,requirements,daily_limit,weekly_limit,active,sort_order
        from public.pd_quest_catalog where active
      ) j),'[]'::jsonb),
      'rewards',coalesce((select jsonb_agg(to_jsonb(r) order by r.sort_order) from (
        select id,title,audience,cost,conditions,requires_approval,active,sort_order
        from public.pd_quest_rewards where active
      ) r),'[]'::jsonb)
    );
  when 'quest-roster-public' then
    select jsonb_agg(to_jsonb(x) order by x.department,x.track,x.nickname) into v_items from (
      select m.department,m.nickname,m.track,m.balance,coalesce(p.avatar_url,'') as avatar_url
      from (select department,nickname,track,balance from public.pd_quest_members
        where track in ('senior','leader') order by department,track,nickname limit 300) m
      left join lateral (
        select avatar_url from public.ws_profiles p
        where p.nickname=m.nickname and p.avatar_url like 'https://%' limit 1
      ) p on true
    ) x;
  when 'quest-requests' then
    select jsonb_agg(to_jsonb(r) order by r.created_at desc) into v_items from (
      select id,kind,department,track,nickname,requested_by,item_id,item_title,quantity,points,evidence_url,note,status,reviewed_by,review_note,created_at,reviewed_at
      from public.pd_quest_requests
      where (v_manager and (v_filter is null or department=v_filter))
        or (v_leader and department=v_dept and (track='senior' or requested_by=v_login))
        or (not v_manager and not v_leader and requested_by=v_login)
      order by created_at desc limit 120
    ) r;
  when 'quest-history', 'quest-ledger' then
    if not (v_manager or v_leader) and v_dept is null then
      raise sqlstate 'PT403' using message = 'Нет департамента';
    end if;
    if p_resource = 'quest-history' then
      select jsonb_agg(to_jsonb(h) order by h.id desc) into v_items from (
        select id,source_sheet,source_row,track,department,nickname,event_type,before_points,amount,after_points,description,event_date,date_text,needs_review,source_data
        from public.pd_quest_legacy_history
        where (v_manager and (v_filter is null or department=v_filter))
          or (v_leader and department=v_dept and track='senior')
          or (not v_manager and not v_leader and department=v_dept and track=v_track and lower(nickname)=lower(v_nick))
        order by id desc limit 1000
      ) h;
    else
      select jsonb_agg(to_jsonb(l) order by l.created_at desc) into v_items from (
        select id,department,track,nickname,amount,description,performed_by,created_at
        from public.pd_quest_ledger
        where v_manager
          or (v_leader and department=v_dept and track='senior')
          or (not v_manager and not v_leader and department=v_dept and track=v_track and lower(nickname)=lower(v_nick))
        order by created_at desc limit 300
      ) l;
    end if;
  when 'quest-frozen' then
    if not (v_manager or v_leader) then
      raise sqlstate 'PT403' using message = 'Раздел доступен шефам и администрации';
    end if;
    select jsonb_agg(to_jsonb(f) order by f.created_at desc) into v_items from (
      select id,source_history_id,department,nickname,amount,status,created_at,imported_by,thawed_at,thawed_by,
        target_login,balance_before,balance_after
      from public.pd_quest_leader_frozen where v_manager or department=v_dept
      order by created_at desc limit 1000
    ) f;
    if v_admin then
      select jsonb_agg(to_jsonb(h) order by h.id desc) into v_extra from (
        select h.id,h.department,h.nickname,h.description,h.amount,h.before_points,h.after_points,h.event_date,h.date_text,h.needs_review
        from public.pd_quest_legacy_history h
        where h.track='leader' and h.department in ('LSPD','SFPD','LVPD')
          and h.description ilike '%замороз%' and h.description not ilike '%размороз%'
          and lower(coalesce(h.source_data #>> '{values,7}','')) not in ('true','да','1')
          and not exists (select 1 from public.pd_quest_leader_frozen f where f.source_history_id=h.id::text)
        order by h.id desc limit 1000
      ) h;
    end if;
    return jsonb_build_object('ok',true,'items',coalesce(v_items,'[]'::jsonb),'legacy',coalesce(v_extra,'[]'::jsonb),
      'can_manage',v_admin,'department',v_dept);
  when 'exam-editor', 'exam-attempts', 'exam-attempt' then
    if not v_admin then raise sqlstate 'PT403' using message = 'Недостаточно прав'; end if;
    if v_exam <> '' and v_exam not in ('private','captain') then
      raise sqlstate 'PT400' using message = 'Неизвестный экзамен';
    end if;
    if p_resource = 'exam-editor' then
      select to_jsonb(e) into v_extra from (
        select slug,title,description,pass_percent,active from public.pd_exams where slug=v_exam
      ) e;
      if v_extra is null then raise sqlstate 'PT404' using message = 'Экзамен не найден'; end if;
      select jsonb_agg(to_jsonb(q) order by q.question_order,q.created_at) into v_items from (
        select id,exam_slug,question_order,title,description,answer_mode,allow_custom,options,accepted_text,created_at,updated_at
        from public.pd_exam_questions where exam_slug=v_exam order by question_order,created_at limit 300
      ) q;
      return jsonb_build_object('ok',true,'exam',v_extra,'questions',coalesce(v_items,'[]'::jsonb));
    end if;
    if p_resource = 'exam-attempts' then
      if coalesce(p_filters->>'limit','20') !~ '^[0-9]{1,2}$'
        or coalesce(p_filters->>'offset','0') !~ '^[0-9]{1,6}$'
        or (v_status<>'' and v_status not in ('passed','failed','pending_review')) then
        raise sqlstate 'PT400' using message = 'Некорректный фильтр';
      end if;
      v_limit := coalesce(p_filters->>'limit','20')::integer;
      v_offset := coalesce(p_filters->>'offset','0')::integer;
      if v_limit not between 1 and 50 or v_offset > 100000 then
        raise sqlstate 'PT400' using message = 'Некорректная страница';
      end if;
      select coalesce(jsonb_agg(to_jsonb(a) order by a.submitted_at desc,a.id desc),'[]'::jsonb) into v_items from (
        select id,exam_slug,nickname,score,total,pass_percent,status,submitted_at from public.pd_exam_attempts
        where (v_exam='' or exam_slug=v_exam) and (v_status='' or status=v_status)
        order by submitted_at desc,id desc limit v_limit+1 offset v_offset
      ) a;
      return jsonb_build_object('ok',true,'items',v_items-v_limit,'has_more',jsonb_array_length(v_items)>v_limit,
        'next_offset',case when jsonb_array_length(v_items)>v_limit then v_offset+v_limit else null end);
    end if;
    if coalesce(p_filters->>'id','') !~* '^[a-f0-9]{8}-[a-f0-9]{4}-[1-8][a-f0-9]{3}-[89ab][a-f0-9]{3}-[a-f0-9]{12}$' then
      raise sqlstate 'PT400' using message = 'Неверный ID сдачи';
    end if;
    select to_jsonb(a) into v_attempt from (
      select id,exam_slug,nickname,answers,review,score,total,pass_percent,status,submitted_at
      from public.pd_exam_attempts where id=(p_filters->>'id')::uuid
    ) a;
    if v_attempt is null then raise sqlstate 'PT404' using message = 'Результат не найден'; end if;
    v_snapshot := coalesce(jsonb_typeof(v_attempt->'review')='array' and v_attempt->'review'<>'[]'::jsonb,false);
    if v_snapshot then
      v_items := v_attempt->'review';
    else
      select jsonb_agg(jsonb_build_object(
        'question_id',q.id,'title',q.title,'description',coalesce(q.description,''),'answer_mode',q.answer_mode,
        'options',q.options,'accepted_text',q.accepted_text,'selected_ids',a.selected,'free_text',a.free,
        'is_correct', case when a.free<>'' then exists(
          select 1 from jsonb_array_elements_text(coalesce(q.accepted_text,'[]'::jsonb)) t(value)
          where lower(regexp_replace(btrim(t.value),'\s+',' ','g'))=lower(regexp_replace(a.free,'\s+',' ','g'))
        ) when q.answer_mode='text' then false
        else jsonb_array_length(a.selected)=jsonb_array_length(r.correct) and r.correct @> a.selected end
      ) order by q.question_order,q.created_at) into v_items
      from public.pd_exam_questions q
      cross join lateral (select
        coalesce(v_attempt->'answers'->q.id::text->'choice_ids','[]'::jsonb) as selected,
        btrim(coalesce(v_attempt->'answers'->q.id::text->>'free_text','')) as free
      ) a
      cross join lateral (select coalesce(jsonb_agg(o->'id'),'[]'::jsonb) as correct
        from jsonb_array_elements(coalesce(q.options,'[]'::jsonb)) o where o->'correct'='true'::jsonb) r
      where q.exam_slug=v_attempt->>'exam_slug' and (v_attempt->'answers') ? q.id::text;
    end if;
    return jsonb_build_object('ok',true,'attempt',v_attempt-'answers'-'review','review',coalesce(v_items,'[]'::jsonb),'snapshot_available',v_snapshot);
  else
    raise sqlstate 'PT404' using message = 'Раздел не найден';
  end case;
  return jsonb_build_object('ok',true,'items',coalesce(v_items,'[]'::jsonb));
end;
$$;

create function public.pd_portal_read(p_session_token text, p_resource text, p_filters jsonb default '{}'::jsonb)
returns jsonb language sql stable security invoker set search_path = ''
as $$ select pd_admin_read_private.portal_read(p_session_token,p_resource,p_filters) $$;

revoke all on function pd_admin_read_private.portal_login(text,text), public.pd_portal_login(text,text),
  pd_admin_read_private.portal_read(text,text,jsonb), public.pd_portal_read(text,text,jsonb) from public, anon, authenticated;
grant execute on function pd_admin_read_private.portal_login(text,text), public.pd_portal_login(text,text),
  pd_admin_read_private.portal_read(text,text,jsonb), public.pd_portal_read(text,text,jsonb) to anon, authenticated, service_role;

commit;
