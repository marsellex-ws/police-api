begin;

alter table public.pd_punishments add column report_url text;
grant select (report_url) on public.pd_punishments to anon, authenticated;

CREATE OR REPLACE FUNCTION pd_admin_read_private.update_punishment(p_id uuid, p_actor text, p_version integer, p_patch jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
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
    evidence_url=replacement.evidence_url, report_url=replacement.report_url,
    redemption_type=replacement.redemption_type,
    redemption_proof_url=replacement.redemption_proof_url, redemption_proof_label=replacement.redemption_proof_label,
    status=replacement.status, paid_at=replacement.paid_at, paid_by=replacement.paid_by, updated_by=actor.login
  where id=p_id
  returning to_jsonb(p)-array['created_by','created_role','updated_by'] into result;
  return result;
end;
$function$;

commit;
