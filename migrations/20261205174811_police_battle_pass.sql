begin;

create table public.pd_bp_seasons (
  id integer generated always as identity primary key,
  title text not null,
  starts_at timestamptz not null,
  ends_at timestamptz not null check (ends_at>starts_at),
  xp_per_level integer not null check (xp_per_level>0),
  max_level integer not null check (max_level between 2 and 100),
  premium_cost integer not null check (premium_cost>0),
  exclude using gist (tstzrange(starts_at,ends_at,'[)') with &&)
);
create table public.pd_bp_tasks (
  id integer generated always as identity primary key,
  season_id integer not null references public.pd_bp_seasons,
  slot integer check (slot between 1 and 7),
  title text not null,
  details text not null,
  art text not null check (art in ('patrol','detention','assignment')),
  difficulty text not null,
  xp integer not null check (xp between 1 and 10000)
);
alter table public.pd_bp_tasks add unique (season_id,slot);

create table public.pd_bp_progress (
  season_id integer not null references public.pd_bp_seasons,
  login text not null,
  xp integer not null default 0 check (xp>=0),
  coins integer not null default 0 check (coins>=0),
  completed integer not null default 0,
  premium boolean not null default false,
  rerolled_at timestamptz,
  primary key (season_id,login)
);
create table public.pd_bp_rerolls (
  season_id integer not null references public.pd_bp_seasons,
  login text not null,
  day date not null,
  slot integer not null check (slot between 1 and 7),
  task_id integer not null references public.pd_bp_tasks,
  primary key(season_id,login,day,slot)
);
create table public.pd_bp_submissions (
  id uuid primary key default gen_random_uuid(),
  season_id integer not null references public.pd_bp_seasons,
  login text not null,
  day date not null,
  slot integer not null check(slot between 1 and 7),
  task_id integer not null references public.pd_bp_tasks,
  evidence text not null,
  xp integer not null,
  status text not null default 'pending' check(status in ('pending','approved','rejected')),
  created_at timestamptz not null default now(),
  reviewed_by text,
  reviewed_at timestamptz,
  note text not null default '',
  unique(season_id,login,day,slot)
);
create index pd_bp_submissions_pending on public.pd_bp_submissions(created_at) where status='pending';

create table public.pd_bp_rewards (
  id integer generated always as identity primary key,
  season_id integer not null references public.pd_bp_seasons,
  level integer not null check(level between 1 and 100),
  track text not null check(track in ('base','premium')),
  coins integer not null check(coins>0),
  unique (season_id,level,track)
);
create table public.pd_bp_claims (
  season_id integer not null references public.pd_bp_seasons,
  login text not null,
  reward_id integer not null references public.pd_bp_rewards,
  claimed_at timestamptz not null default now(),
  primary key(season_id,login,reward_id)
);
create table public.pd_bp_cases (
  id integer generated always as identity primary key,
  season_id integer not null references public.pd_bp_seasons,
  title text not null,
  art text not null check(art in ('base-case','premium-case')),
  cost integer not null check(cost>0),
  min_coins integer not null check(min_coins>0),
  max_coins integer not null check(max_coins>=min_coins and max_coins<=cost),
  min_xp integer not null check(min_xp>0),
  max_xp integer not null check(max_xp>=min_xp)
);
create table public.pd_bp_openings (
  id uuid primary key,
  season_id integer not null references public.pd_bp_seasons,
  login text not null,
  case_id integer not null references public.pd_bp_cases,
  coins integer not null,
  xp integer not null,
  choice text check(choice in ('coins','xp')),
  opened_at timestamptz not null default now(),
  claimed_at timestamptz
);
create index pd_bp_openings_player on public.pd_bp_openings(season_id,login,opened_at desc);

do $$
declare name text;
begin
  foreach name in array array['seasons','tasks','progress','rerolls','submissions','rewards','claims','cases','openings'] loop
    execute format('alter table public.pd_bp_%I enable row level security',name);
    execute format('revoke all on public.pd_bp_%I from public,anon,authenticated',name);
    execute format('grant select,insert,update on public.pd_bp_%I to service_role',name);
  end loop;
end;
$$;

create function pd_admin_read_private.bp_day()
returns date language sql stable set search_path='' as $$
  select ((now() at time zone 'Europe/Moscow') - interval '6 hours')::date;
$$;
create function pd_admin_read_private.bp_tasks(p_season integer,p_login text,p_day date)
returns table(slot integer,task_id integer,title text,details text,art text,difficulty text,xp integer)
language sql stable set search_path='' as $$
  select main.slot,active.id,active.title,active.details,active.art,active.difficulty,active.xp
  from public.pd_bp_tasks main
  left join public.pd_bp_rerolls replacement on replacement.season_id=main.season_id
    and replacement.login=p_login and replacement.day=p_day and replacement.slot=main.slot
  join public.pd_bp_tasks active on active.id=coalesce(replacement.task_id,main.id)
  where main.season_id=p_season and main.slot is not null;
$$;

create function pd_admin_read_private.battle_pass_read(p_token text,p_view text,p_season integer)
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
create function public.pd_battle_pass_read(p_view text,p_token text default null,p_season integer default null)
returns jsonb language sql stable set search_path='' as $$
  select pd_admin_read_private.battle_pass_read(p_token,p_view,p_season);
$$;

create function public.pd_battle_pass_write(p_login text,p_action text,p_data jsonb)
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
    perform 1 from public.pd_ws_roles where login=p_login and role in ('admin','developer') for share;
    if not found then raise sqlstate 'PT403' using message='Недостаточно прав'; end if;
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
    if submission.login=p_login then raise sqlstate 'PT403' using message='Своё задание проверяет другой администратор'; end if;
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

revoke all on function pd_admin_read_private.bp_day(),pd_admin_read_private.bp_tasks(integer,text,date),
  pd_admin_read_private.battle_pass_read(text,text,integer),public.pd_battle_pass_read(text,text,integer),
  public.pd_battle_pass_write(text,text,jsonb) from public,anon,authenticated;
grant execute on function pd_admin_read_private.battle_pass_read(text,text,integer),public.pd_battle_pass_read(text,text,integer)
  to anon,authenticated,service_role;
grant usage on schema pd_admin_read_private to service_role;
grant execute on function pd_admin_read_private.bp_day(),pd_admin_read_private.bp_tasks(integer,text,date),
  public.pd_battle_pass_write(text,text,jsonb) to service_role;

do $$
declare season integer;
begin
  insert into public.pd_bp_seasons(title,starts_at,ends_at,xp_per_level,max_level,premium_cost)
    values('Сезон 1',now(),now()+interval '41 days',1000,100,1000) returning id into season;
  insert into public.pd_bp_tasks(season_id,slot,title,details,art,difficulty,xp) values
    (season,1,'Завершить патруль','Проведи патруль по своему департаменту и приложи подтверждение.','patrol','Обычное',450),
    (season,2,'Оформить задержания','Оформи три задержания в игре и приложи подтверждения.','detention','Среднее',600),
    (season,3,'Выполнить поручение департамента','Выполни поручение руководства и приложи подтверждение.','assignment','Среднее',550),
    (season,4,'Ответить на вызовы','Отреагируй на два полицейских вызова в игре и приложи подтверждения.','patrol','Среднее',550),
    (season,5,'Отработать с напарником','Проведи совместный патруль в игре и приложи подтверждение.','patrol','Обычное',400),
    (season,6,'Оформить рапорт','Подготовь рапорт об игровой ситуации и приложи ссылку.','assignment','Обычное',400),
    (season,7,'Провести занятие','Проведи занятие для сотрудников в игре и приложи подтверждения.','assignment','Сложное',750),
    (season,null,'Отреагировать на угон','Отреагируй на сообщение об угоне в игре и приложи подтверждение.','patrol','Среднее',550),
    (season,null,'Выписать штрафы','Оформи два игровых штрафа и приложи подтверждения.','assignment','Среднее',500),
    (season,null,'Разобрать ситуацию с напарником','Проведи разбор игровой ситуации и приложи подтверждение.','assignment','Обычное',400),
    (season,null,'Принять заявление','Прими игровое заявление от жителя штата и приложи подтверждение.','assignment','Обычное',400),
    (season,null,'Помочь экипажу','Окажи помощь другому экипажу в игре и приложи подтверждение.','patrol','Среднее',550),
    (season,null,'Доставить задержанного','Оформи доставку задержанного в отделение в игре. Приложи подтверждение.','detention','Среднее',500),
    (season,null,'Проверить патрульный автомобиль','Проверь готовность патрульного транспорта в игре и приложи подтверждение.','patrol','Обычное',350),
    (season,null,'Провести инструктаж','Проведи инструктаж перед патрулём в игре и приложи подтверждение.','assignment','Среднее',550);
  insert into public.pd_bp_rewards(season_id,level,track,coins)
    select season,l,t,case when t='premium' then 50 else 25 end + case when l%10=0 then 100 else 0 end
    from generate_series(1,100) l cross join (values('base'),('premium')) tracks(t);
  insert into public.pd_bp_cases(season_id,title,art,cost,min_coins,max_coins,min_xp,max_xp) values
    (season,'Базовый кейс','base-case',150,25,100,200,600),
    (season,'Усиленный кейс','premium-case',350,80,250,600,1500);
end;
$$;

commit;
