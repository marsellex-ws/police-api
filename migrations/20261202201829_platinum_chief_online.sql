create function public.pd_credit_platinum_chiefs(p_token_hash text, p_active jsonb, p_hour timestamptz)
returns integer
language plpgsql security invoker set search_path = ''
as $$
declare credited integer;
begin
  if not exists (select from public.pd_chief_collector where id=1 and token_hash=p_token_hash) then
    raise sqlstate 'PT401' using message='Ключ сборщика недействителен';
  end if;
  if p_hour is distinct from date_trunc('hour', statement_timestamp(), 'UTC') then
    return 0;
  end if;
  insert into public.pd_chief_points(department,chief_account,appointed_on,kind,happened_at,evidence)
  select c.department,c.account_number,c.appointed_on,'online',p_hour,'Platinum'
  from public.pd_portal_chiefs c
  where c.account_number ~ '^[0-9]{1,20}$'
    and c.appointed_on <= (p_hour at time zone 'Europe/Moscow')::date
    and exists (
      select from jsonb_to_recordset(p_active) a(department text, account text, nickname text)
      where a.department=c.department and a.account=c.account_number
        and pd_public_read_private.activity_name(a.nickname)=pd_public_read_private.activity_name(c.nickname)
    )
  on conflict do nothing;
  get diagnostics credited = row_count;
  return credited;
end;
$$;
revoke execute on function public.pd_credit_platinum_chiefs(text,jsonb,timestamptz) from public,anon,authenticated;
grant execute on function public.pd_credit_platinum_chiefs(text,jsonb,timestamptz) to service_role;
