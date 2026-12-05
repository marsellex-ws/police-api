begin;

alter table public.pd_bp_tasks
  add column daily_from date,
  add column create_request uuid unique;

create or replace function pd_admin_read_private.bp_tasks(p_season integer,p_login text,p_day date)
returns table(slot integer,task_id integer,title text,details text,art text,difficulty text,xp integer)
language sql stable set search_path='' as $$
  with scheduled as (
    select ranked.id,1+mod(ranked.position-1+mod(p_day-date '2000-01-01',7)+7,7) as slot
    from (
      select t.id,row_number() over (order by md5(p_day::text||':'||t.id),t.id) as position
      from public.pd_bp_tasks t
      where t.season_id=p_season and t.daily_from<=p_day
      order by position limit 7
    ) ranked
  )
  select main.slot,active.id,active.title,active.details,active.art,active.difficulty,active.xp
  from public.pd_bp_tasks main
  left join scheduled on scheduled.slot=main.slot
  left join public.pd_bp_rerolls replacement on replacement.season_id=main.season_id
    and replacement.login=p_login and replacement.day=p_day and replacement.slot=main.slot
  join public.pd_bp_tasks active on active.id=coalesce(replacement.task_id,scheduled.id,main.id)
  where main.season_id=p_season and main.slot is not null;
$$;

create function public.pd_battle_pass_create_task(p_login text,p_data jsonb)
returns jsonb language plpgsql security invoker set search_path='' as $$
declare
  season integer;
  task_id integer;
  task_title text := btrim(p_data->>'title');
  task_details text := btrim(p_data->>'details');
  task_art text := p_data->>'art';
  task_difficulty text := p_data->>'difficulty';
  task_mode text := p_data->>'mode';
  reward_xp text := p_data->>'xp';
  request_key text := p_data->>'request';
begin
  perform 1 from public.pd_ws_roles where login=p_login and role in ('admin','developer') for share;
  if not found then raise sqlstate 'PT403' using message='Недостаточно прав'; end if;

  if coalesce(char_length(task_title),0) not between 1 and 120
    or coalesce(char_length(task_details),0) not between 1 and 1200
    or coalesce(task_art,'') not in ('patrol','detention','assignment')
    or coalesce(task_difficulty,'') not in ('Лёгкое','Среднее','Сложное')
    or coalesce(task_mode,'') not in ('daily','reserve')
    or coalesce(reward_xp,'') !~ '^(10000|[1-9][0-9]{0,3})$'
    or coalesce(request_key,'') !~* '^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$' then
    raise sqlstate 'PT400' using message='Проверьте параметры задания';
  end if;

  select id into task_id from public.pd_bp_tasks where create_request=request_key::uuid;
  if found then return jsonb_build_object('ok',true,'id',task_id); end if;

  select id into season from public.pd_bp_seasons where now()>=starts_at and now()<ends_at;
  if not found then raise sqlstate 'PT409' using message='Нет активного сезона'; end if;

  insert into public.pd_bp_tasks(season_id,title,details,art,difficulty,xp,daily_from,create_request)
  values(season,task_title,task_details,task_art,task_difficulty,reward_xp::integer,
    case when task_mode='daily' then pd_admin_read_private.bp_day()+1 end,request_key::uuid)
  on conflict (create_request) do nothing
  returning id into task_id;
  if task_id is null then
    select id into task_id from public.pd_bp_tasks where create_request=request_key::uuid;
  end if;
  return jsonb_build_object('ok',true,'id',task_id);
end;
$$;

revoke all on function public.pd_battle_pass_create_task(text,jsonb) from public,anon,authenticated;
grant execute on function public.pd_battle_pass_create_task(text,jsonb) to service_role;
commit;
