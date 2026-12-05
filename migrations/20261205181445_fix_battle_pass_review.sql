begin;

-- Keep the role stable through approval without giving the API write privileges on roles.
create function pd_admin_read_private.bp_lock_reviewer(p_login text)
returns boolean language sql volatile security definer set search_path='' as $$
  select coalesce((
    select true from public.pd_ws_roles
    where login=p_login and role in ('admin','developer')
    for share
  ),false);
$$;
revoke all on function pd_admin_read_private.bp_lock_reviewer(text) from public,anon,authenticated;
grant execute on function pd_admin_read_private.bp_lock_reviewer(text) to service_role;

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
    if answer is null or answer not in ('approved','rejected') then raise sqlstate 'PT400' using message='Выберите статус'; end if;
    select * into submission from public.pd_bp_submissions where id=(p_data->>'id')::uuid for update;
    if not found then raise sqlstate 'PT404' using message='Задание не найдено'; end if;
    if submission.created_at is distinct from (p_data->>'revision')::timestamptz then
      raise sqlstate 'PT409' using message='Заявка была изменена';
    end if;
    if submission.status<>'pending' then
      if submission.status=answer then return jsonb_build_object('ok',true); end if;
      raise sqlstate 'PT409' using message='Задание уже проверено';
    end if;
    if submission.login=p_login then raise sqlstate 'PT422' using message='Своё задание проверяет другой администратор'; end if;
    if answer='approved' then
      update public.pd_bp_progress set xp=xp+submission.xp,completed=completed+1
        where season_id=submission.season_id and login=submission.login;
    end if;
    update public.pd_bp_submissions set status=answer,reviewed_by=p_login,reviewed_at=now(),
      note=left(coalesce(p_data->>'note',''),500) where id=submission.id;
    return jsonb_build_object('ok',true);
  end if;

  select * into season from public.pd_bp_seasons where id=(p_data->>'season')::integer and now()>=starts_at and now()<ends_at;
  if not found then raise sqlstate 'PT409' using message='Сезон завершён или не начался'; end if;
  insert into public.pd_bp_progress(season_id,login) values(season.id,p_login) on conflict do nothing;
  select * into progress from public.pd_bp_progress where season_id=season.id and login=p_login for update;

  if p_action in ('submit','reroll') then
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
        where t.season_id=season.id and t.slot is null and not exists(
          select 1 from pd_admin_read_private.bp_tasks(season.id,p_login,today) a where a.task_id=t.id)
        order by random() limit 1;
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
