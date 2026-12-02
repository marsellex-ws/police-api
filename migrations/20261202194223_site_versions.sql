begin;
create table public.pd_site_versions (
  id uuid primary key,
  record_number bigint generated always as identity unique,
  body text not null check (char_length(btrim(body)) between 1 and 4000),
  status text not null default 'pending' check(status in ('pending','review','added')),
  created_by text not null check (char_length(created_by) between 1 and 64),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  version integer not null default 1 check(version>0)
);
alter table public.pd_site_versions enable row level security;
revoke all on public.pd_site_versions from public,anon,authenticated;
grant select,insert,update,delete on public.pd_site_versions to service_role;

create function pd_admin_read_private.site_versions(p_session_token text,p_before bigint)
returns jsonb language plpgsql stable security definer set search_path='' as $$
declare
  result jsonb;
  completed bigint;
  waiting bigint;
begin
  if coalesce(pd_admin_read_private.read(p_session_token,'me',null)#>>'{user,role}','') not in ('admin','developer') then
    raise sqlstate 'PT403' using message='Недостаточно прав';
  end if;
  select count(*) filter(where status='added'), count(*) filter(where status in ('pending','review'))
    into completed,waiting from public.pd_site_versions;
  select coalesce(jsonb_agg(to_jsonb(row_data) order by row_data.record_number desc),'[]'::jsonb) into result
  from (
    select t.id,t.record_number,t.body,t.status,t.created_by,t.version,p.avatar_url,p.avatar_path
    from (
      select id,record_number,body,status,created_by,version from public.pd_site_versions
      where p_before is null or record_number<p_before order by record_number desc limit 21
    ) t
    left join lateral (
      select avatar_url,avatar_path from public.ws_profiles where lower(login)=t.created_by
      order by login limit 1
    ) p on true
  ) row_data;
  return jsonb_build_object('items',result,'added',completed,'waiting',waiting);
end;
$$;

create function public.pd_site_versions_read(p_session_token text,p_before bigint default null)
returns jsonb language sql stable security invoker set search_path=''
as $$ select pd_admin_read_private.site_versions(p_session_token,p_before) $$;
revoke execute on function public.pd_site_versions_read(text,bigint),pd_admin_read_private.site_versions(text,bigint)
  from public;
grant execute on function public.pd_site_versions_read(text,bigint),pd_admin_read_private.site_versions(text,bigint)
  to anon,authenticated;
notify pgrst,'reload schema';
commit;
