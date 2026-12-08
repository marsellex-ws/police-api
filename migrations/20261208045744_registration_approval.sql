begin;

create table pd_admin_read_private.registration_requests (
  id uuid primary key default gen_random_uuid(),
  login text not null,
  nickname text not null,
  password_hash text,
  department text not null check (department in ('LSPD','SFPD','LVPD')),
  bank_account text not null check (bank_account ~ '^[0-9]{1,20}$'),
  account_number text not null check (account_number ~ '^[1-9][0-9]{0,15}$'),
  vk_url text not null default '' check (vk_url='' or vk_url ~ '^https://vk[.]ru/id[1-9][0-9]{0,19}$'),
  status text not null default 'pending' check (status in ('pending','approved','rejected')),
  created_at timestamptz not null default now(),
  reviewed_at timestamptz,
  reviewed_by text,
  check ((status='pending') = (password_hash is not null))
);
create unique index registration_pending_login on pd_admin_read_private.registration_requests(login) where status='pending';
create unique index registration_pending_nickname on pd_admin_read_private.registration_requests(lower(nickname)) where status='pending';
create unique index registration_active_account on pd_admin_read_private.registration_requests(account_number) where status in ('pending','approved');
create index registration_status_queue on pd_admin_read_private.registration_requests(status,created_at desc,id);
alter table pd_admin_read_private.registration_requests enable row level security;
revoke all on pd_admin_read_private.registration_requests from public,anon,authenticated,service_role;

create function pd_admin_read_private.submit_registration(p_login text,p_nickname text,p_password text,
  p_department text,p_bank_account text,p_account_number text,p_vk_url text)
returns jsonb language plpgsql security definer set search_path='' as $$
begin
  if coalesce(p_login,'') !~ '^[a-z0-9_.-]{3,32}$' or coalesce(p_nickname,'') !~ '^[A-Za-z0-9_]{3,24}$'
    or coalesce(char_length(p_password),0)<8 or octet_length(p_password)>72
    or coalesce(p_department,'') not in ('LSPD','SFPD','LVPD')
    or coalesce(p_bank_account,'') !~ '^[0-9]{1,20}$'
    or coalesce(p_account_number,'') !~ '^[1-9][0-9]{0,15}$'
    or (coalesce(p_vk_url,'')<>'' and p_vk_url !~ '^https://vk[.]ru/id[1-9][0-9]{0,19}$') then
    raise sqlstate 'PT400' using message='Проверьте данные регистрации';
  end if;
  if exists (select 1 from public.ws_profiles where lower(login)=p_login or lower(nickname)=lower(p_nickname)) then
    raise sqlstate 'PT409' using message='Аккаунт с этими данными уже существует';
  end if;

  insert into pd_admin_read_private.registration_requests(login,nickname,password_hash,department,bank_account,account_number,vk_url)
  values(p_login,p_nickname,extensions.crypt(p_password,extensions.gen_salt('bf',10)),
    p_department,p_bank_account,p_account_number,coalesce(p_vk_url,''));
  return jsonb_build_object('ok',true,'status','pending');
exception when unique_violation then
  raise sqlstate 'PT409' using message='Для этих данных уже есть заявка или аккаунт';
end;
$$;

create function public.pd_registration_submit(p_login text,p_nickname text,p_password text,
  p_department text,p_bank_account text,p_account_number text,p_vk_url text)
returns jsonb language sql security invoker set search_path='' as $$
  select pd_admin_read_private.submit_registration(p_login,p_nickname,p_password,p_department,p_bank_account,p_account_number,p_vk_url);
$$;

create function pd_admin_read_private.read_registrations(p_token text,p_status text,p_offset integer)
returns jsonb language plpgsql stable security definer set search_path='' as $$
declare
  viewer jsonb := pd_admin_read_private.read(p_token,'me',null)->'user';
begin
  if coalesce(viewer->>'role','') not in ('admin','developer') then
    raise sqlstate 'PT403' using message='Недостаточно прав';
  end if;
  if coalesce(p_status,'') not in ('pending','approved','rejected') or p_offset is null or p_offset<0 then
    raise sqlstate 'PT400' using message='Проверьте параметры списка';
  end if;
  return jsonb_build_object('ok',true,'total',(
    select count(*) from pd_admin_read_private.registration_requests q where q.status=p_status
  ),'items',coalesce((
    select jsonb_agg(to_jsonb(r) order by r.created_at desc,r.id) from (
      select id,login,nickname,department,account_number,vk_url,status,created_at,reviewed_at,reviewed_by
      from pd_admin_read_private.registration_requests q where q.status=p_status
      order by q.created_at desc,q.id limit 50 offset p_offset
    ) r
  ),'[]'::jsonb));
end;
$$;

create function public.pd_registration_list(p_token text,p_status text,p_offset integer)
returns jsonb language sql stable security invoker set search_path='' as $$
  select pd_admin_read_private.read_registrations(p_token,p_status,p_offset);
$$;

create function pd_admin_read_private.review_registration(p_actor text,p_id uuid,p_decision text)
returns jsonb language plpgsql security definer set search_path='' as $$
declare
  application pd_admin_read_private.registration_requests%rowtype;
begin
  perform 1 from public.pd_ws_roles where login=p_actor and role in ('admin','developer') for share;
  if not found then raise sqlstate 'PT403' using message='Недостаточно прав'; end if;
  if coalesce(p_decision,'') not in ('approved','rejected') then
    raise sqlstate 'PT400' using message='Выберите решение';
  end if;
  select * into application from pd_admin_read_private.registration_requests where id=p_id for update;
  if not found then raise sqlstate 'PT404' using message='Заявка не найдена'; end if;
  if application.status=p_decision then return jsonb_build_object('ok',true,'status',p_decision); end if;
  if application.status<>'pending' then
    raise sqlstate 'PT409' using message='По заявке уже принято решение';
  end if;
  if p_decision='approved' then
    insert into public.ws_profiles(nickname,display_name,login,password_hash,department,bank_account)
    values(application.nickname,application.nickname,application.login,application.password_hash,
      application.department,application.bank_account);
    if application.vk_url<>'' then
      insert into public.pd_portal_user_links(login,vk_url,updated_by)
      values(application.login,application.vk_url,p_actor)
      on conflict (login) do update set vk_url=excluded.vk_url,updated_by=excluded.updated_by,updated_at=now();
    end if;
  end if;
  update pd_admin_read_private.registration_requests
  set status=p_decision,password_hash=null,reviewed_at=now(),reviewed_by=p_actor where id=p_id;
  return jsonb_build_object('ok',true,'status',p_decision);
exception when unique_violation then
  raise sqlstate 'PT422' using message='Логин или игровой ник уже занят';
end;
$$;

create function public.pd_registration_review(p_actor text,p_id uuid,p_decision text)
returns jsonb language sql security invoker set search_path='' as $$
  select pd_admin_read_private.review_registration(p_actor,p_id,p_decision);
$$;

revoke all on function
  pd_admin_read_private.submit_registration(text,text,text,text,text,text,text),
  public.pd_registration_submit(text,text,text,text,text,text,text),
  pd_admin_read_private.review_registration(text,uuid,text),
  public.pd_registration_review(text,uuid,text),
  pd_admin_read_private.read_registrations(text,text,integer),
  public.pd_registration_list(text,text,integer)
  from public,anon,authenticated;
grant execute on function
  pd_admin_read_private.submit_registration(text,text,text,text,text,text,text),
  public.pd_registration_submit(text,text,text,text,text,text,text),
  pd_admin_read_private.review_registration(text,uuid,text),
  public.pd_registration_review(text,uuid,text) to service_role;
grant execute on function pd_admin_read_private.read_registrations(text,text,integer),
  public.pd_registration_list(text,text,integer) to anon,authenticated,service_role;

commit;
