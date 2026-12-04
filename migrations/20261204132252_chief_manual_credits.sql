alter table public.pd_chief_points add column manual_request uuid;
create unique index pd_chief_points_manual_request on public.pd_chief_points(manual_request)
where manual_request is not null;

create or replace function public.pd_ingest_chief_news(p_token_hash text,p_candidates jsonb)
returns integer language plpgsql security invoker set search_path='' as $$
declare
  candidate record;
  chief public.pd_portal_chiefs%rowtype;
  accepted integer := 0;
begin
  if not exists(select from public.pd_chief_collector where id=1 and token_hash=p_token_hash) then
    raise sqlstate 'PT401' using message='Ключ сборщика недействителен';
  end if;
  for candidate in
    select * from jsonb_to_recordset(p_candidates) as x(department text,author text,kind text,at timestamptz,evidence text)
    order by department,at
  loop
    select * into chief from public.pd_portal_chiefs where department=candidate.department for share;
    if not found or coalesce(chief.account_number,'') !~ '^[0-9]{1,20}$'
      or chief.appointed_on is null or (candidate.at at time zone 'Europe/Moscow')::date < chief.appointed_on
      or candidate.at is null or candidate.at < now()-interval '24 hours' or candidate.at > now()+interval '2 minutes'
      or candidate.kind not in ('interview','event')
      or coalesce(pd_public_read_private.activity_name(chief.nickname),'')=''
      or pd_public_read_private.activity_name(chief.nickname) is distinct from pd_public_read_private.activity_name(candidate.author)
    then continue; end if;
    perform pg_advisory_xact_lock(hashtextextended('pd-chief-news:'||chief.department,0));
    if exists(select from public.pd_chief_points p
      where p.department=chief.department and p.chief_account=chief.account_number
        and p.appointed_on=chief.appointed_on and p.kind=candidate.kind and p.manual_request is null
        and p.happened_at > candidate.at-interval '50 minutes'
        and p.happened_at < candidate.at+interval '50 minutes')
    then continue; end if;
    insert into public.pd_chief_points(department,chief_account,appointed_on,kind,happened_at,evidence)
    values(chief.department,chief.account_number,chief.appointed_on,candidate.kind,candidate.at,left(candidate.evidence,600))
    on conflict do nothing;
    if found then accepted := accepted+1; end if;
  end loop;
  return accepted;
end;
$$;

create function public.pd_credit_manual_chief(
  p_token_hash text, p_request uuid, p_department text, p_account text,
  p_author text, p_kind text, p_evidence text
)
returns jsonb language plpgsql security invoker set search_path = '' as $$
declare
  chief public.pd_portal_chiefs%rowtype;
  prior public.pd_chief_points%rowtype;
  stamp timestamptz;
  awarded numeric;
begin
  if not exists (select from public.pd_chief_collector where id=1 and token_hash=p_token_hash) then
    raise sqlstate 'PT401' using message='Ключ сборщика недействителен';
  end if;
  if p_request is null or p_kind is null or p_kind not in ('interview','event','online') then
    raise sqlstate 'PT400' using message='Некорректная ручная команда';
  end if;

  perform pg_advisory_xact_lock(hashtextextended('pd-chief-manual-retry:'||p_request::text,0));
  select * into prior from public.pd_chief_points where manual_request=p_request;
  if found then
    if prior.department is distinct from p_department or prior.chief_account is distinct from p_account
      or prior.kind is distinct from p_kind then
      raise sqlstate 'PT409' using message='Этот запрос уже обработан';
    end if;
    return jsonb_build_object('credited',1,'points',prior.points,'replayed',true);
  end if;

  select * into chief from public.pd_portal_chiefs where department=p_department for share;
  if not found or coalesce(chief.account_number,'') !~ '^[0-9]{1,20}$'
    or chief.account_number is distinct from p_account or chief.appointed_on is null
    or chief.appointed_on>(now() at time zone 'Europe/Moscow')::date
    or coalesce(pd_public_read_private.activity_name(chief.nickname),'')=''
    or pd_public_read_private.activity_name(chief.nickname) is distinct from pd_public_read_private.activity_name(p_author)
  then raise sqlstate 'PT409' using message='Для команды нужен действующий шеф с номером аккаунта и датой назначения';
  end if;

  perform pg_advisory_xact_lock(hashtextextended('pd-chief-manual-department:'||p_department,0));
  stamp := clock_timestamp();
  -- Manual timestamps have a fractional part; scheduled credits use whole seconds.
  while date_trunc('second',stamp)=stamp or exists(
    select from public.pd_chief_points p
    where p.department=p_department and p.chief_account=p_account
      and p.appointed_on=chief.appointed_on and p.kind=p_kind and p.happened_at=stamp
  ) loop
    stamp := stamp+interval '1 microsecond';
  end loop;

  insert into public.pd_chief_points(department,chief_account,appointed_on,kind,happened_at,evidence,manual_request)
  values(p_department,p_account,chief.appointed_on,p_kind,stamp,left(p_evidence,600),p_request)
  returning points into awarded;
  return jsonb_build_object('credited',1,'points',awarded,'replayed',false);
end;
$$;

revoke execute on function public.pd_credit_manual_chief(text,uuid,text,text,text,text,text) from public,anon,authenticated;
grant execute on function public.pd_credit_manual_chief(text,uuid,text,text,text,text,text) to service_role;
