begin;

create table public.pd_personnel_files (
  id uuid primary key default gen_random_uuid(),
  department text not null check (department in ('LSPD','SFPD','LVPD')),
  division text not null check (char_length(btrim(division)) between 1 and 32 and division !~ '[\[\]\r\n]'),
  nickname text not null check (char_length(btrim(nickname)) between 1 and 60 and nickname !~ '[\[\]\r\n]'),
  account_number text not null check (account_number ~ '^[1-9][0-9]{0,15}$'),
  birth_date date,
  rank smallint not null check (rank between 1 and 10),
  phone text not null default '' check (char_length(phone) <= 40),
  contact text not null default '' check (char_length(contact) <= 300),
  promotions jsonb not null default '[]'::jsonb check (
    jsonb_typeof(promotions) = 'array' and jsonb_array_length(promotions) <= 10
  ),
  archived_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  version integer not null default 1 check (version > 0)
);

create unique index pd_personnel_files_active_account on public.pd_personnel_files (account_number)
where archived_at is null;
create index pd_personnel_files_list on public.pd_personnel_files (department, (archived_at is not null), updated_at desc, id desc);

alter table public.pd_personnel_files enable row level security;
revoke all on public.pd_personnel_files from public, anon, authenticated;
grant select, insert, update on public.pd_personnel_files to service_role;

create function pd_admin_read_private.personnel_files(
  p_session_token text, p_department text, p_archived boolean, p_offset integer, p_id uuid
)
returns jsonb
language plpgsql stable security definer set search_path = ''
as $$
declare
  file_record jsonb;
begin
  if (pd_admin_read_private.read(p_session_token, 'me', null) #>> '{user,is_admin}') is distinct from 'true' then
    raise sqlstate 'PT403' using message = 'Недостаточно прав';
  end if;
  if p_department is null or p_department not in ('LSPD','SFPD','LVPD') then
    raise sqlstate 'PT400' using message = 'Выберите департамент';
  end if;

  if p_id is not null then
    select to_jsonb(f) into file_record
    from public.pd_personnel_files f
    where f.id = p_id and f.department = p_department
      and (f.archived_at is not null) = coalesce(p_archived,false);
    if file_record is null then
      raise sqlstate 'PT404' using message = 'Личное дело не найдено';
    end if;
    return jsonb_build_object('ok', true, 'item', file_record);
  end if;

  return jsonb_build_object('ok', true, 'items', coalesce((
    select jsonb_agg(to_jsonb(f) order by f.updated_at desc, f.id desc)
    from (
      select id, department, division, nickname, account_number, rank, updated_at
      from public.pd_personnel_files
      where department = p_department and (archived_at is not null) = coalesce(p_archived,false)
      order by updated_at desc, id desc
      offset greatest(coalesce(p_offset,0),0) limit 26
    ) f
  ), '[]'::jsonb));
end;
$$;

create function public.pd_admin_personnel_files(
  p_session_token text, p_department text, p_archived boolean default false, p_offset integer default 0, p_id uuid default null
)
returns jsonb
language sql stable security invoker set search_path = ''
as $$
  select pd_admin_read_private.personnel_files(p_session_token, p_department, p_archived, p_offset, p_id)
$$;

revoke execute on function public.pd_admin_personnel_files(text,text,boolean,integer,uuid),
  pd_admin_read_private.personnel_files(text,text,boolean,integer,uuid) from public, anon, authenticated;
grant execute on function public.pd_admin_personnel_files(text,text,boolean,integer,uuid),
  pd_admin_read_private.personnel_files(text,text,boolean,integer,uuid) to anon, authenticated;

commit;
