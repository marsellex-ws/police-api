begin;

create table public.pd_chief_vk_config_state (
  id integer primary key check (id=1),
  enabled boolean not null default false,
  recipients bigint[] not null default '{}',
  vk_secret_id uuid,
  version integer not null default 1,
  updated_at timestamptz not null default now()
);
insert into public.pd_chief_vk_config_state(id) values(1);

create table public.pd_chief_vk_outbox (
  id integer generated always as identity (start with 861500000) primary key,
  recipient bigint not null,
  nickname text not null,
  kind text not null check (kind in ('interview','event','online')),
  points numeric(3,1) not null,
  happened_at timestamptz not null,
  created_at timestamptz not null default now(),
  state text not null default 'pending' check (state in ('pending','sent','failed','cancelled')),
  attempts integer not null default 0,
  next_try timestamptz not null default now(),
  last_error text
);
create index pd_chief_vk_due on public.pd_chief_vk_outbox(next_try,id) where state='pending';

alter table public.pd_chief_vk_config_state enable row level security;
alter table public.pd_chief_vk_outbox enable row level security;
revoke all on public.pd_chief_vk_config_state,public.pd_chief_vk_outbox from public,anon,authenticated;

select vault.create_secret(encode(extensions.gen_random_bytes(32),'hex'),'pd-chief-vk-dispatch');

create function pd_admin_read_private.enqueue_chief_vk()
returns trigger language plpgsql security definer set search_path='' as $$
declare
  settings public.pd_chief_vk_config_state%rowtype;
begin
  select * into settings from public.pd_chief_vk_config_state where id=1 for share;
  if settings.enabled then
    insert into public.pd_chief_vk_outbox(recipient,nickname,kind,points,happened_at)
    select r.recipient, c.nickname,new.kind,new.points,new.happened_at
    from unnest(settings.recipients) r(recipient)
    join public.pd_portal_chiefs c on c.department=new.department
      and c.account_number=new.chief_account and c.appointed_on=new.appointed_on
    where nullif(btrim(c.nickname),'') is not null;
  end if;
  return new;
end;
$$;
revoke execute on function pd_admin_read_private.enqueue_chief_vk() from public,anon,authenticated;
create trigger pd_chief_vk_after_points after insert on public.pd_chief_points
for each row execute function pd_admin_read_private.enqueue_chief_vk();

create function pd_admin_read_private.chief_vk_view()
returns jsonb language sql stable security definer set search_path='' as $$
  select jsonb_build_object('enabled',s.enabled,'recipients',s.recipients,'configured',s.vk_secret_id is not null,
    'version',s.version,
    'pending',(select count(*) from public.pd_chief_vk_outbox where state='pending'),
    'last_error',(select last_error from public.pd_chief_vk_outbox
      where state in ('pending','failed') and last_error is not null and created_at>=now()-interval '7 days'
      order by id desc limit 1))
  from public.pd_chief_vk_config_state s where id=1
$$;
revoke execute on function pd_admin_read_private.chief_vk_view() from public,anon,authenticated;

create function pd_admin_read_private.read_chief_vk(p_session_token text)
returns jsonb language plpgsql stable security definer set search_path='' as $$
begin
  if coalesce(pd_admin_read_private.read(p_session_token,'me',null)#>>'{user,role}','') not in ('admin','developer') then
    raise sqlstate 'PT403' using message='Недостаточно прав';
  end if;
  return pd_admin_read_private.chief_vk_view();
end;
$$;
create function public.pd_chief_vk_settings(p_session_token text)
returns jsonb language sql stable security invoker set search_path=''
as $$ select pd_admin_read_private.read_chief_vk(p_session_token) $$;
revoke execute on function public.pd_chief_vk_settings(text),pd_admin_read_private.read_chief_vk(text) from public;
grant execute on function public.pd_chief_vk_settings(text),pd_admin_read_private.read_chief_vk(text) to anon,authenticated;

create function public.pd_save_chief_vk(p_enabled boolean,p_recipients bigint[],p_token text,p_version integer)
returns jsonb language plpgsql security definer set search_path='' as $$
declare
  current_settings public.pd_chief_vk_config_state%rowtype;
  secret uuid;
begin
  select * into current_settings from public.pd_chief_vk_config_state where id=1 for update;
  if current_settings.version is distinct from p_version then
    raise sqlstate 'PT409' using message='Настройки уже изменились';
  end if;
  secret:=current_settings.vk_secret_id;
  if p_enabled and (coalesce(cardinality(p_recipients),0)=0 or (secret is null and p_token is null)) then
    raise sqlstate 'PT400' using message='Укажите ключ сообщества и получателей';
  end if;
  if p_token is not null then
    if secret is null then secret:=vault.create_secret(p_token,'pd-chief-vk-community');
    else perform vault.update_secret(secret,p_token); end if;
  end if;
  update public.pd_chief_vk_config_state set enabled=p_enabled,recipients=p_recipients,
    vk_secret_id=secret,version=version+1,updated_at=now() where id=1;
  update public.pd_chief_vk_outbox set state='cancelled',last_error=null
    where state='pending' and (not p_enabled or not (recipient=any(p_recipients)));
  return pd_admin_read_private.chief_vk_view();
end;
$$;

create function public.pd_claim_chief_vk(p_dispatch_key text)
returns jsonb language plpgsql security definer set search_path='' as $$
declare
  community_key text;
  jobs jsonb;
begin
  if not exists(select from vault.decrypted_secrets where name='pd-chief-vk-dispatch' and decrypted_secret=p_dispatch_key) then
    raise sqlstate 'PT401' using message='Недействительный ключ отправки';
  end if;
  select v.decrypted_secret into community_key from public.pd_chief_vk_config_state settings
    join vault.decrypted_secrets v on v.id=settings.vk_secret_id where settings.id=1 and settings.enabled;
  if community_key is null then return jsonb_build_object('jobs','[]'::jsonb); end if;

  update public.pd_chief_vk_outbox set state='failed',last_error=coalesce(last_error,'Превышено число попыток отправки')
    where state='pending' and attempts>=8 and next_try<=now();
  with due as (
    select o.id from public.pd_chief_vk_outbox o
    join public.pd_chief_vk_config_state s on s.id=1 and s.enabled and o.recipient=any(s.recipients)
    where o.state='pending' and o.next_try<=now() and o.attempts<8
    order by o.next_try,o.id limit 8 for update of o skip locked
  ), taken as (
    update public.pd_chief_vk_outbox o set attempts=o.attempts+1,next_try=now()+interval '5 minutes'
    from due where o.id=due.id
    returning o.id,o.recipient,o.nickname,o.kind,o.points,o.happened_at,o.attempts
  )
  select jsonb_agg(to_jsonb(taken) order by id) into jobs from taken;
  return jsonb_build_object('token',case when jobs is not null then community_key end,'jobs',coalesce(jobs,'[]'::jsonb));
end;
$$;

create function public.pd_finish_chief_vk(p_id integer,p_attempt integer,p_result text,p_error text)
returns void language sql volatile security definer set search_path='' as $$
  update public.pd_chief_vk_outbox
  set state=case when p_result='sent' then 'sent' when p_result='failed' or attempts>=8 then 'failed' else 'pending' end,
      last_error=left(p_error,200),
      next_try=now()+make_interval(mins=>least(30,1<<least(attempts,5)))
  where id=p_id and attempts=p_attempt and state='pending' and p_result in ('sent','failed','retry')
$$;
revoke execute on function public.pd_save_chief_vk(boolean,bigint[],text,integer),
  public.pd_claim_chief_vk(text),public.pd_finish_chief_vk(integer,integer,text,text) from public,anon,authenticated;
grant execute on function public.pd_save_chief_vk(boolean,bigint[],text,integer),
  public.pd_claim_chief_vk(text),public.pd_finish_chief_vk(integer,integer,text,text) to service_role;

create function pd_admin_read_private.dispatch_chief_vk()
returns void language plpgsql volatile security invoker set search_path='' as $$
begin
  if exists(select from public.pd_chief_vk_config_state where id=1 and enabled)
     and exists(select from public.pd_chief_vk_outbox where state='pending' and next_try<=now()) then
    perform net.http_post(
      url:='https://police-api-b2y4.onrender.com/api/portal/internal/chief-vk',
      headers:=jsonb_build_object('Content-Type','application/json','Authorization','Bearer '||
        (select decrypted_secret from vault.decrypted_secrets where name='pd-chief-vk-dispatch')),
      timeout_milliseconds:=60000);
  end if;
end;
$$;
revoke execute on function pd_admin_read_private.dispatch_chief_vk() from public,anon,authenticated;
select cron.schedule('pd-chief-vk-notifications','* * * * *','select pd_admin_read_private.dispatch_chief_vk()');
notify pgrst,'reload schema';
commit;
