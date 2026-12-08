begin;

alter table public.pd_bp_tasks
  add column enabled boolean not null default true,
  add column active_from timestamptz,
  add column active_until timestamptz,
  add constraint pd_bp_task_window check (active_from<active_until);
alter table public.pd_bp_seasons
  add column tasks_from timestamptz,
  add column tasks_until timestamptz,
  add column task_window_revision integer not null default 1,
  add constraint pd_bp_season_task_window check (tasks_from<tasks_until);
alter table public.pd_bp_submissions drop constraint pd_bp_submissions_status_check,
  add constraint pd_bp_submissions_status_check check(status in ('pending','approved','rejected','withdrawn'));

create table pd_admin_read_private.bp_xp_adjustments (
  id uuid primary key,
  season_id integer not null references public.pd_bp_seasons,
  login text not null,
  actor text not null,
  delta integer not null,
  xp integer not null,
  created_at timestamptz not null default now()
);
alter table pd_admin_read_private.bp_xp_adjustments enable row level security;
revoke all on pd_admin_read_private.bp_xp_adjustments from public,anon,authenticated,service_role;

create function pd_admin_read_private.bp_task_available(t public.pd_bp_tasks)
returns boolean language sql stable set search_path='' as $$
  select t.enabled and t.archived_on is null
    and (t.active_from is null or t.active_from<=now())
    and (t.active_until is null or now()<t.active_until);
$$;
revoke all on function pd_admin_read_private.bp_task_available(public.pd_bp_tasks) from public,anon,authenticated;
grant execute on function pd_admin_read_private.bp_task_available(public.pd_bp_tasks) to service_role;


create or replace function pd_admin_read_private.bp_tasks(p_season integer,p_login text,p_day date)
returns table(slot integer,task_id integer,title text,details text,art text,difficulty text,xp integer)
language sql stable set search_path='' as $$
  with scheduled as (
    select ranked.id,1+mod(ranked.position-1+mod(p_day-date '2000-01-01',7)+7,7) as slot
    from (
      select t.id,row_number() over (order by md5(p_day::text||':'||t.id),t.id) as position
      from public.pd_bp_tasks t
      where t.season_id=p_season and t.daily_from<=p_day
        and (t.archived_on is null or t.archived_on>=p_day)
      order by position limit 7
    ) ranked
  )
  select main.slot,active.id,active.title,active.details,active.art,active.difficulty,active.xp
  from public.pd_bp_tasks main
  left join scheduled on scheduled.slot=main.slot
  left join public.pd_bp_tasks scheduled_task on scheduled_task.id=scheduled.id
    and pd_admin_read_private.bp_task_available(scheduled_task)
  left join public.pd_bp_rerolls replacement on replacement.season_id=main.season_id
    and replacement.login=p_login and replacement.day=p_day and replacement.slot=main.slot
  left join public.pd_bp_submissions submission on submission.season_id=main.season_id
    and submission.login=p_login and submission.day=p_day and submission.slot=main.slot
  join public.pd_bp_tasks active on active.id=coalesce(submission.task_id,replacement.task_id,scheduled_task.id,main.id)
  where main.season_id=p_season and main.slot is not null
    and submission.status is distinct from 'withdrawn'
    and pd_admin_read_private.bp_task_available(active);
$$;

create or replace function pd_admin_read_private.bp_catalog(p_token text)
returns jsonb language plpgsql stable security definer set search_path='' as $$
declare
  viewer jsonb := pd_admin_read_private.read(p_token,'me',null)->'user';
begin
  if coalesce(viewer->>'role','') not in ('admin','developer') then
    raise sqlstate 'PT403' using message='Недостаточно прав';
  end if;
  return jsonb_build_object('ok',true,'task_window',(
    select jsonb_build_object('id',s.id,'title',s.title,'starts_at',s.tasks_from,'ends_at',s.tasks_until,
      'revision',s.task_window_revision)
    from public.pd_bp_seasons s where now()>=s.starts_at and now()<s.ends_at
  ),'items',coalesce((
    select jsonb_agg(to_jsonb(t) order by t.starts_at desc,t.slot nulls last,t.id)
    from (
      select b.id,b.title,b.details,b.art,b.difficulty,b.xp,b.revision,b.slot,b.enabled,b.active_from,b.active_until,b.daily_from,
        case when b.slot is not null then 'base' when b.daily_from is not null then 'daily' else 'reserve' end as mode,
        s.title as season,s.starts_at
      from public.pd_bp_tasks b join public.pd_bp_seasons s on s.id=b.season_id
      where b.archived_on is null
    ) t),'[]'::jsonb));
end;
$$;

create or replace function public.pd_battle_pass_manage_task(p_login text,p_action text,p_data jsonb)
returns jsonb language plpgsql security invoker set search_path='' as $$
declare
  season integer;
  task public.pd_bp_tasks%rowtype;
  task_id integer;
  task_title text := btrim(p_data->>'title');
  task_details text := btrim(p_data->>'details');
  task_art text := p_data->>'art';
  task_difficulty text := p_data->>'difficulty';
  task_mode text := p_data->>'mode';
  reward_xp text := p_data->>'xp';
  request_key text := p_data->>'request';
  active_start timestamptz;
  active_end timestamptz;
begin
  if not pd_admin_read_private.bp_lock_reviewer(p_login) then
    raise sqlstate 'PT403' using message='Недостаточно прав';
  end if;

  if p_action in ('update-task','delete-task','toggle-task') then
    select * into task from public.pd_bp_tasks where id=(p_data->>'id')::integer for update;
    if not found then raise sqlstate 'PT404' using message='Задание не найдено'; end if;
    if p_action='delete-task' and task.archived_on is not null then
      return jsonb_build_object('ok',true,'id',task.id);
    end if;
    if task.archived_on is not null or task.revision is distinct from (p_data->>'revision')::integer then
      raise sqlstate 'PT409' using message='Задание уже изменилось';
    end if;
    if p_action='delete-task' then
      update public.pd_bp_tasks set archived_on=pd_admin_read_private.bp_day(),revision=revision+1 where id=task.id;
      return jsonb_build_object('ok',true,'id',task.id);
    end if;
    if p_action='toggle-task' then
      if jsonb_typeof(p_data->'enabled') is distinct from 'boolean' then
        raise sqlstate 'PT400' using message='Укажите состояние задания';
      end if;
      update public.pd_bp_tasks set enabled=(p_data->>'enabled')::boolean,revision=revision+1 where id=task.id;
      return jsonb_build_object('ok',true,'id',task.id);
    end if;
  elsif p_action is distinct from 'create-task' then
    raise sqlstate 'PT404' using message='Действие не найдено';
  end if;

  if coalesce(char_length(task_title),0) not between 1 and 120
    or coalesce(char_length(task_details),0) not between 1 and 1200
    or coalesce(task_art,'') not in ('patrol','detention','assignment')
    or coalesce(task_difficulty,'') not in ('Лёгкое','Среднее','Сложное')
    or coalesce(reward_xp,'') !~ '^(10000|[1-9][0-9]{0,3})$'
    or (p_action='create-task' and (coalesce(task_mode,'') not in ('daily','reserve')
      or coalesce(request_key,'') !~* '^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$')) then
    raise sqlstate 'PT400' using message='Проверьте параметры задания';
  end if;

  active_start := (p_data->>'active_from')::timestamptz;
  active_end := (p_data->>'active_until')::timestamptz;
  if active_start>=active_end then raise sqlstate 'PT400' using message='Проверьте период задания'; end if;

  if p_action='update-task' then
    update public.pd_bp_tasks set title=task_title,details=task_details,art=task_art,
      difficulty=task_difficulty,xp=reward_xp::integer,
      active_from=case when p_data ? 'active_from' then active_start else task.active_from end,
      active_until=case when p_data ? 'active_until' then active_end else task.active_until end,
      daily_from=case when task.daily_from is not null and active_start is not null then
        least(task.daily_from,((active_start at time zone 'Europe/Moscow') - interval '6 hours')::date)
        else task.daily_from end,
      revision=revision+1 where id=task.id;
    return jsonb_build_object('ok',true,'id',task.id);
  end if;

  select id into task_id from public.pd_bp_tasks where create_request=request_key::uuid;
  if found then return jsonb_build_object('ok',true,'id',task_id); end if;

  select id into season from public.pd_bp_seasons where now()>=starts_at and now()<ends_at;
  if not found then raise sqlstate 'PT409' using message='Нет активного сезона'; end if;

  insert into public.pd_bp_tasks(season_id,title,details,art,difficulty,xp,daily_from,create_request,active_from,active_until)
  values(season,task_title,task_details,task_art,task_difficulty,reward_xp::integer,
    case when task_mode='daily' then
      case when active_start is not null
        then ((active_start at time zone 'Europe/Moscow') - interval '6 hours')::date
        else pd_admin_read_private.bp_day()+1 end
    end,request_key::uuid,active_start,active_end)
  on conflict (create_request) do nothing
  returning id into task_id;
  if task_id is null then
    select id into task_id from public.pd_bp_tasks where create_request=request_key::uuid;
  end if;
  return jsonb_build_object('ok',true,'id',task_id);
end;
$$;

create function pd_admin_read_private.bp_admin_control(p_login text,p_action text,p_data jsonb)
returns jsonb language plpgsql security definer set search_path='' as $$
declare
  season public.pd_bp_seasons%rowtype;
  history pd_admin_read_private.bp_xp_adjustments%rowtype;
  player text := p_data->>'login';
  change_xp integer;
  new_xp bigint;
  prior_xp integer;
  request_id uuid;
  start_at timestamptz;
  stop_at timestamptz;
begin
  if not pd_admin_read_private.bp_lock_reviewer(p_login) then
    raise sqlstate 'PT403' using message='Недостаточно прав';
  end if;
  if p_action='task-window' then
    start_at:=(p_data->>'starts_at')::timestamptz;
    stop_at:=(p_data->>'ends_at')::timestamptz;
    if start_at>=stop_at then raise sqlstate 'PT400' using message='Проверьте период приёма'; end if;
    update public.pd_bp_seasons set tasks_from=start_at,tasks_until=stop_at,task_window_revision=task_window_revision+1
    where id=(p_data->>'season')::integer and task_window_revision=(p_data->>'revision')::integer
      and now()>=starts_at and now()<ends_at;
    if not found then raise sqlstate 'PT409' using message='Период уже изменился'; end if;
    return jsonb_build_object('ok',true);
  end if;
  if p_action is distinct from 'adjust-xp' then raise sqlstate 'PT400' using message='Неизвестное действие'; end if;
  if coalesce(player,'') !~ '^[a-z0-9_.-]{3,32}$' or coalesce(p_data->>'delta','') !~ '^-?[0-9]{1,6}$' then
    raise sqlstate 'PT400' using message='Проверьте логин и XP';
  end if;
  change_xp:=(p_data->>'delta')::integer;
  if change_xp=0 or abs(change_xp)>100000 then raise sqlstate 'PT400' using message='Проверьте XP'; end if;
  request_id:=(p_data->>'request')::uuid;
  if request_id is null then raise sqlstate 'PT400' using message='Проверьте номер операции'; end if;
  select * into history from pd_admin_read_private.bp_xp_adjustments where id=request_id;
  if found then
    if history.login=player and history.delta=change_xp and history.actor=p_login then
      return jsonb_build_object('ok',true,'xp',history.xp);
    end if;
    raise sqlstate 'PT409' using message='Операция уже выполнена';
  end if;
  select * into season from public.pd_bp_seasons where now()>=starts_at and now()<ends_at for share;
  if not found then raise sqlstate 'PT409' using message='Нет активного сезона'; end if;
  if not exists(select 1 from public.ws_profiles where lower(login)=player) then
    raise sqlstate 'PT404' using message='Пользователь не найден';
  end if;
  insert into public.pd_bp_progress(season_id,login) values(season.id,player) on conflict do nothing;
  select xp into prior_xp from public.pd_bp_progress where season_id=season.id and login=player for update;
  select * into history from pd_admin_read_private.bp_xp_adjustments where id=request_id;
  if found then
    if history.login=player and history.delta=change_xp and history.actor=p_login then
      return jsonb_build_object('ok',true,'xp',history.xp);
    end if;
    raise sqlstate 'PT409' using message='Операция уже выполнена';
  end if;
  new_xp:=prior_xp::bigint+change_xp;
  if new_xp not between 0 and 2147483647 then raise sqlstate 'PT422' using message='Недопустимый баланс XP'; end if;
  insert into pd_admin_read_private.bp_xp_adjustments(id,season_id,login,actor,delta,xp)
  values(request_id,season.id,player,p_login,change_xp,new_xp)
  on conflict do nothing;
  if not found then raise sqlstate 'PT409' using message='Операция уже выполнена'; end if;
  update public.pd_bp_progress set xp=new_xp where season_id=season.id and login=player;
  return jsonb_build_object('ok',true,'xp',new_xp);
end;
$$;

create function public.pd_battle_pass_admin_control(p_login text,p_action text,p_data jsonb)
returns jsonb language sql security invoker set search_path='' as $$
  select pd_admin_read_private.bp_admin_control(p_login,p_action,p_data);
$$;

revoke all on function pd_admin_read_private.bp_admin_control(text,text,jsonb),
  public.pd_battle_pass_admin_control(text,text,jsonb) from public,anon,authenticated;
grant execute on function pd_admin_read_private.bp_admin_control(text,text,jsonb),
  public.pd_battle_pass_admin_control(text,text,jsonb) to service_role;


create or replace function pd_admin_read_private.battle_pass_read(p_token text,p_view text,p_season integer)
returns jsonb language plpgsql stable security definer set search_path='' as $$
declare
  viewer jsonb;
  player text;
  season public.pd_bp_seasons%rowtype;
  progress public.pd_bp_progress%rowtype;
  today date := pd_admin_read_private.bp_day();
begin
  if p_token is not null then
    viewer:=pd_admin_read_private.read(p_token,'me',null)->'user';
    player:=viewer->>'login';
  end if;
  if p_view='review' then
    if coalesce(viewer->>'role','') not in ('admin','developer') then
      raise sqlstate 'PT403' using message='Недостаточно прав';
    end if;
    return jsonb_build_object('ok',true,'items',coalesce((
      select jsonb_agg(to_jsonb(r) order by r.created_at)
      from (
        select s.id,s.login,s.day,s.evidence,s.xp,s.created_at,t.title,p.nickname
        from public.pd_bp_submissions s join public.pd_bp_tasks t on t.id=s.task_id
        left join public.ws_profiles p on p.login=s.login
        where s.status='pending' order by s.created_at limit 200
      ) r),'[]'::jsonb));
  end if;
  if p_view not in ('dashboard','ranking') then raise sqlstate 'PT404' using message='Раздел не найден'; end if;

  select * into season from public.pd_bp_seasons s
    where (p_season is null and now()>=s.starts_at and now()<s.ends_at)
      or (p_view='ranking' and p_season=s.id and s.starts_at<=now())
    order by s.starts_at desc limit 1;

  if p_view='ranking' then
    return jsonb_build_object('ok',true,'season_id',season.id,'items',coalesce((
      select jsonb_agg(jsonb_build_object('place',r.place,'nickname',r.nickname,'xp',r.xp,'level',r.level,
        'completed',r.completed,'premium',r.premium,'mine',r.login=player) order by r.place)
      from (
        select row_number() over(order by p.xp desc,p.completed desc,p.login) as place,
          coalesce(nullif(w.nickname,''),'Участник') as nickname,p.login,p.xp,
          least(season.max_level,1+p.xp/season.xp_per_level) as level,p.completed,p.premium
        from public.pd_bp_progress p left join public.ws_profiles w on w.login=p.login
        where p.season_id=season.id and p.xp>0
        order by p.xp desc,p.completed desc,p.login limit 200
      ) r),'[]'::jsonb));
  end if;

  select * into progress from public.pd_bp_progress p where p.season_id=season.id and p.login=player;
  return jsonb_build_object(
    'ok',true,'season',case when season.id is null then null else to_jsonb(season) end,
    'seasons',coalesce((select jsonb_agg(jsonb_build_object('id',s.id,'title',s.title,'ends_at',s.ends_at) order by s.starts_at desc)
      from public.pd_bp_seasons s where s.starts_at<=now()),'[]'::jsonb),
    'profile',case when player is null then null else jsonb_build_object(
      'nickname',viewer->>'nickname','avatar_url',viewer->>'avatar_url','xp',coalesce(progress.xp,0),
      'level',least(season.max_level,1+coalesce(progress.xp,0)/nullif(season.xp_per_level,0)),
      'coins',coalesce(progress.coins,0),'completed',coalesce(progress.completed,0),
      'premium',coalesce(progress.premium,false),'reroll_at',progress.rerolled_at+interval '3 hours') end,
    'day',today,'refresh_at',((today+1)+time '06:00') at time zone 'Europe/Moscow',
    'task_refresh_at',(
      select min(edge) from (
        select unnest(array[season.tasks_from,season.tasks_until]) as edge
        union all
        select unnest(array[t.active_from,t.active_until]) from public.pd_bp_tasks t
          where t.season_id=season.id and t.enabled and t.archived_on is null
      ) edges where edge>now()
    ),
    'tasks',coalesce((select jsonb_agg(to_jsonb(t)||jsonb_build_object('status',q.status,'note',q.note) order by t.slot)
      from pd_admin_read_private.bp_tasks(season.id,player,today) t
      left join public.pd_bp_submissions q on q.season_id=season.id and q.login=player and q.day=today and q.slot=t.slot
    ),'[]'::jsonb),
    'rewards',coalesce((select jsonb_agg(to_jsonb(r)||jsonb_build_object('claimed_at',c.claimed_at) order by r.level,r.track)
      from public.pd_bp_rewards r left join public.pd_bp_claims c
        on c.season_id=season.id and c.login=player and c.reward_id=r.id where r.season_id=season.id),'[]'::jsonb),
    'cases',coalesce((select jsonb_agg(to_jsonb(c) order by c.id) from public.pd_bp_cases c where c.season_id=season.id),'[]'::jsonb),
    'openings',coalesce((select jsonb_agg(to_jsonb(o) order by o.opened_at desc)
      from (select o.id,o.case_id,o.coins,o.xp,o.choice,o.opened_at,o.claimed_at
        from public.pd_bp_openings o where o.season_id=season.id and o.login=player order by o.opened_at desc limit 100) o
    ),'[]'::jsonb)
  );
end;
$$;

create or replace function public.pd_battle_pass_write(p_login text,p_action text,p_data jsonb)
returns jsonb language plpgsql security invoker set search_path='' as $$
declare
  season public.pd_bp_seasons%rowtype;
  progress public.pd_bp_progress%rowtype;
  submission public.pd_bp_submissions%rowtype;
  reward public.pd_bp_rewards%rowtype;
  "case" public.pd_bp_cases%rowtype;
  opening public.pd_bp_openings%rowtype;
  today date := pd_admin_read_private.bp_day();
  assigned record;
  new_task integer;
  answer text := p_data->>'choice';
  function_slot integer;
  request_id uuid;
begin
  if p_action='review' then
    if not pd_admin_read_private.bp_lock_reviewer(p_login) then
      raise sqlstate 'PT403' using message='Недостаточно прав';
    end if;
    if answer is null or answer not in ('approved','rejected','withdrawn') then raise sqlstate 'PT400' using message='Выберите статус'; end if;
    select * into submission from public.pd_bp_submissions where id=(p_data->>'id')::uuid for update;
    if not found then raise sqlstate 'PT404' using message='Задание не найдено'; end if;
    if submission.created_at is distinct from (p_data->>'revision')::timestamptz then
      raise sqlstate 'PT409' using message='Заявка была изменена';
    end if;
    if submission.status<>'pending' then
      if submission.status=answer then return jsonb_build_object('ok',true); end if;
      raise sqlstate 'PT409' using message='Задание уже проверено';
    end if;
    if submission.login=p_login and answer<>'withdrawn' then raise sqlstate 'PT422' using message='Своё задание проверяет другой администратор'; end if;
    if answer='approved' then
      update public.pd_bp_progress set xp=xp+submission.xp,completed=completed+1
        where season_id=submission.season_id and login=submission.login;
    end if;
    update public.pd_bp_submissions set status=answer,reviewed_by=p_login,reviewed_at=now(),
      note=case when answer='withdrawn' then '' else left(coalesce(p_data->>'note',''),500) end where id=submission.id;
    return jsonb_build_object('ok',true);
  end if;

  select * into season from public.pd_bp_seasons where id=(p_data->>'season')::integer and now()>=starts_at and now()<ends_at for share;
  if not found then raise sqlstate 'PT409' using message='Сезон завершён или не начался'; end if;
  insert into public.pd_bp_progress(season_id,login) values(season.id,p_login) on conflict do nothing;
  select * into progress from public.pd_bp_progress where season_id=season.id and login=p_login for update;

  if p_action in ('submit','reroll') then
    if now()<season.tasks_from or now()>=season.tasks_until then
      raise sqlstate 'PT423' using message='Приём заданий закрыт';
    end if;
    if (p_data->>'day')::date is distinct from today then raise sqlstate 'PT409' using message='Список заданий обновился'; end if;
    function_slot:=(p_data->>'slot')::integer;
    select * into assigned from pd_admin_read_private.bp_tasks(season.id,p_login,today) t where t.slot=function_slot;
    if not found or assigned.task_id is distinct from (p_data->>'task')::integer then
      raise sqlstate 'PT409' using message='Задание уже изменилось';
    end if;
    select * into submission from public.pd_bp_submissions
      where season_id=season.id and login=p_login and day=today and slot=function_slot;
    if p_action='submit' then
      if coalesce(length(p_data->>'evidence'),0) not between 9 and 1500 or p_data->>'evidence' !~ '^https://' then
        raise sqlstate 'PT400' using message='Нужна HTTPS-ссылка на доказательства';
      end if;
      if submission.id is not null and submission.status<>'rejected' then
        if submission.evidence=p_data->>'evidence' then return jsonb_build_object('ok',true); end if;
        raise sqlstate 'PT409' using message='Задание уже отправлено';
      end if;
      if submission.id is null then
        insert into public.pd_bp_submissions(season_id,login,day,slot,task_id,evidence,xp)
          values(season.id,p_login,today,function_slot,assigned.task_id,p_data->>'evidence',assigned.xp);
      else
        update public.pd_bp_submissions set evidence=p_data->>'evidence',status='pending',created_at=now(),
          reviewed_by=null,reviewed_at=null,note='' where id=submission.id;
      end if;
    else
      if submission.id is not null or progress.rerolled_at>now()-interval '3 hours' then
        raise sqlstate 'PT409' using message='Перевыбор пока недоступен';
      end if;
      select t.id into new_task from public.pd_bp_tasks t
        where t.season_id=season.id and t.slot is null and pd_admin_read_private.bp_task_available(t) and not exists(
          select 1 from pd_admin_read_private.bp_tasks(season.id,p_login,today) a where a.task_id=t.id)
        order by random() limit 1 for share;
      if not found then raise sqlstate 'PT409' using message='Свободных заданий нет'; end if;
      insert into public.pd_bp_rerolls values(season.id,p_login,today,function_slot,new_task)
        on conflict(season_id,login,day,slot) do update set task_id=excluded.task_id;
      update public.pd_bp_progress set rerolled_at=now() where season_id=season.id and login=p_login;
    end if;
  elsif p_action='premium' then
    if progress.premium then return jsonb_build_object('ok',true); end if;
    if progress.coins<season.premium_cost then raise sqlstate 'PT409' using message='Недостаточно монет'; end if;
    update public.pd_bp_progress set premium=true,coins=coins-season.premium_cost where season_id=season.id and login=p_login;
  elsif p_action='claim' then
    select * into reward from public.pd_bp_rewards where id=(p_data->>'id')::integer and season_id=season.id;
    if not found or reward.level>least(season.max_level,1+progress.xp/season.xp_per_level)
      or (reward.track='premium' and not progress.premium) then
      raise sqlstate 'PT409' using message='Награда пока закрыта';
    end if;
    insert into public.pd_bp_claims values(season.id,p_login,reward.id,now()) on conflict do nothing;
    if found then
      update public.pd_bp_progress set coins=coins+reward.coins where season_id=season.id and login=p_login;
    end if;
  elsif p_action='open' then
    request_id:=(p_data->>'request')::uuid;
    select * into opening from public.pd_bp_openings where id=request_id;
    if found then
      if opening.login=p_login and opening.season_id=season.id and opening.case_id=(p_data->>'id')::integer then
        return jsonb_build_object('ok',true);
      end if;
      raise sqlstate 'PT409' using message='Запрос уже обработан';
    end if;
    select * into "case" from public.pd_bp_cases where id=(p_data->>'id')::integer and season_id=season.id;
    if not found or progress.coins<"case".cost then raise sqlstate 'PT409' using message='Кейс недоступен или не хватает монет'; end if;
    insert into public.pd_bp_openings(id,season_id,login,case_id,coins,xp)
      values(request_id,season.id,p_login,"case".id,
        "case".min_coins+floor(random()*("case".max_coins-"case".min_coins+1))::integer,
        "case".min_xp+floor(random()*("case".max_xp-"case".min_xp+1))::integer);
    update public.pd_bp_progress set coins=coins-"case".cost where season_id=season.id and login=p_login;
  elsif p_action='choose' then
    if answer is null or answer not in ('coins','xp') then raise sqlstate 'PT400' using message='Выберите награду'; end if;
    select * into opening from public.pd_bp_openings where id=(p_data->>'id')::uuid and season_id=season.id and login=p_login for update;
    if not found then raise sqlstate 'PT404' using message='Открытие не найдено'; end if;
    if opening.choice=answer then return jsonb_build_object('ok',true); end if;
    if opening.choice is not null then raise sqlstate 'PT409' using message='Награда уже выбрана'; end if;
    update public.pd_bp_openings set choice=answer,claimed_at=now() where id=opening.id;
    update public.pd_bp_progress set coins=coins+case when answer='coins' then opening.coins else 0 end,
      xp=xp+case when answer='xp' then opening.xp else 0 end where season_id=season.id and login=p_login;
  else
    raise sqlstate 'PT404' using message='Действие не найдено';
  end if;
  return jsonb_build_object('ok',true);
end;
$$;

commit;
