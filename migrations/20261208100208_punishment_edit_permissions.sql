begin;

alter table public.pd_punishments add column created_role text
  check (created_role in ('senior','leader','minister','admin','developer'));

create function pd_admin_read_private.can_manage_punishment(
  punishment public.pd_punishments, actor_login text, actor_role text, actor_department text,
  author_role text, author_department text
)
returns boolean language sql immutable set search_path='' as $$
  select coalesce(case
    when punishment.status <> 'active' then false
    when actor_role in ('minister','admin','developer') then
      actor_login=lower(btrim(punishment.created_by))
      or coalesce(punishment.created_role,author_role) in ('senior','leader')
    when actor_role in ('leader','senior') and actor_department=punishment.department then
      actor_login=lower(btrim(punishment.created_by))
      or (actor_role='leader' and coalesce(punishment.created_role,author_role)='senior'
        and (punishment.created_role is not null or author_department=actor_department))
    else false
  end,false);
$$;

create function pd_admin_read_private.punishment_permissions(p_token text)
returns jsonb language plpgsql stable security definer set search_path='' as $$
declare
  viewer jsonb := pd_admin_read_private.read(p_token,'me',null)->'user';
begin
  if coalesce(viewer->>'login','')='' then raise sqlstate 'PT401' using message='Требуется авторизация'; end if;
  return jsonb_build_object('ok',true,'items',coalesce((
    select jsonb_agg(p.id)
    from public.pd_punishments p
    left join public.pd_ws_roles author on author.login=lower(btrim(p.created_by))
    where p.status='active' and pd_admin_read_private.can_manage_punishment(
      p,viewer->>'login',viewer->>'role',viewer->>'role_department',author.role,author.department)
  ),'[]'::jsonb));
end;
$$;

create function public.pd_punishment_permissions(p_token text)
returns jsonb language sql stable security invoker set search_path='' as $$
  select pd_admin_read_private.punishment_permissions(p_token);
$$;

create function pd_admin_read_private.update_punishment(p_id uuid,p_actor text,p_version integer,p_patch jsonb)
returns jsonb language plpgsql security definer set search_path='' as $$
declare
  current_record public.pd_punishments%rowtype;
  replacement public.pd_punishments%rowtype;
  actor public.pd_ws_roles%rowtype;
  author public.pd_ws_roles%rowtype;
  result jsonb;
begin
  select * into actor from public.pd_ws_roles where login=p_actor for share;
  if not found then raise sqlstate 'PT403' using message='Недостаточно прав'; end if;
  select * into current_record from public.pd_punishments where id=p_id for update;
  if not found then raise sqlstate 'PT404' using message='Запись не найдена'; end if;
  if current_record.status<>'active' or current_record.version is distinct from p_version then
    raise sqlstate 'PT409' using message='Закрытая или устаревшая запись';
  end if;
  if current_record.created_role is null then
    select * into author from public.pd_ws_roles where login=lower(btrim(current_record.created_by));
  end if;
  if not pd_admin_read_private.can_manage_punishment(
    current_record,actor.login,actor.role,actor.department,author.role,author.department
  ) then raise sqlstate 'PT403' using message='Недостаточно прав'; end if;

  replacement := jsonb_populate_record(current_record,p_patch);
  update public.pd_punishments p set
    nickname=replacement.nickname, account_number=replacement.account_number,
    punishment_type=replacement.punishment_type, article=replacement.article, reason=replacement.reason,
    evidence_url=replacement.evidence_url, redemption_type=replacement.redemption_type,
    redemption_proof_url=replacement.redemption_proof_url, redemption_proof_label=replacement.redemption_proof_label,
    status=replacement.status, paid_at=replacement.paid_at, paid_by=replacement.paid_by, updated_by=actor.login
  where id=p_id
  returning to_jsonb(p)-array['created_by','created_role','updated_by'] into result;
  return result;
end;
$$;

create function public.pd_punishment_update(p_id uuid,p_actor text,p_version integer,p_patch jsonb)
returns jsonb language sql security invoker set search_path='' as $$
  select pd_admin_read_private.update_punishment(p_id,p_actor,p_version,p_patch);
$$;

revoke all on function
  pd_admin_read_private.can_manage_punishment(public.pd_punishments,text,text,text,text,text),
  pd_admin_read_private.punishment_permissions(text),public.pd_punishment_permissions(text),
  pd_admin_read_private.update_punishment(uuid,text,integer,jsonb),public.pd_punishment_update(uuid,text,integer,jsonb)
  from public,anon,authenticated;
grant execute on function pd_admin_read_private.punishment_permissions(text),public.pd_punishment_permissions(text)
  to anon,authenticated,service_role;
grant execute on function pd_admin_read_private.update_punishment(uuid,text,integer,jsonb),
  public.pd_punishment_update(uuid,text,integer,jsonb) to service_role;
commit;
