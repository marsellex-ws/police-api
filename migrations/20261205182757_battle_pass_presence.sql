begin;

create table pd_admin_read_private.bp_presence (
  login text primary key,
  seen_at timestamptz not null default now()
);
create index bp_presence_seen_at on pd_admin_read_private.bp_presence(seen_at desc);
alter table pd_admin_read_private.bp_presence enable row level security;
revoke all on pd_admin_read_private.bp_presence from public,anon,authenticated;
grant select,insert,update on pd_admin_read_private.bp_presence to service_role;

create function public.pd_battle_pass_heartbeat(p_login text)
returns jsonb language sql security invoker set search_path='' as $$
  insert into pd_admin_read_private.bp_presence as presence(login)
  values (p_login)
  on conflict (login) do update set seen_at=excluded.seen_at
    where presence.seen_at < now() - interval '20 seconds';
  select jsonb_build_object('ok',true);
$$;

create function pd_admin_read_private.bp_online(p_token text)
returns jsonb language plpgsql stable security definer set search_path='' as $$
declare
  viewer text := pd_admin_read_private.read(p_token,'me',null)#>>'{user,login}';
  avatar_root constant text := 'https://pbwgvyhchpzmgqjyqxzv.supabase.co/storage/v1/object/public/ws-avatars/';
  payload jsonb;
begin
  if coalesce(viewer,'')='' then raise sqlstate 'PT401' using message='Требуется авторизация'; end if;
  select jsonb_build_object('ok',true,'count',coalesce(max(r.total),0),
    'items',coalesce(jsonb_agg(jsonb_build_object('nickname',r.nickname,'avatar_url',r.avatar_url,'mine',r.mine)
      order by r.seen_at desc,r.nickname),'[]'::jsonb))
  into payload from (
    select b.seen_at,nullif(btrim(w.nickname),'') as nickname,b.login=viewer as mine,
      case
        when btrim(w.avatar_path) ~ '^[a-zA-Z0-9_.-]+(/[a-zA-Z0-9_.-]+)*$' and strpos(w.avatar_path,'..')=0
          then avatar_root||btrim(w.avatar_path)
        when starts_with(w.avatar_url,avatar_root) and w.avatar_url !~ '[<>[:space:]]'
          then w.avatar_url
      end as avatar_url,
      count(*) over() as total
    from pd_admin_read_private.bp_presence b
    join public.ws_profiles w on w.login=b.login
    where b.seen_at>=now()-interval '90 seconds' and nullif(btrim(w.nickname),'') is not null
    order by b.seen_at desc,w.nickname,b.login
    limit 80
  ) r;
  return payload;
end;
$$;

create function public.pd_battle_pass_online(p_token text)
returns jsonb language sql stable security invoker set search_path='' as $$
  select pd_admin_read_private.bp_online(p_token);
$$;

revoke all on function public.pd_battle_pass_heartbeat(text),
  pd_admin_read_private.bp_online(text),public.pd_battle_pass_online(text) from public,anon,authenticated;
grant execute on function public.pd_battle_pass_heartbeat(text) to service_role;
grant execute on function pd_admin_read_private.bp_online(text),public.pd_battle_pass_online(text) to anon,authenticated,service_role;

commit;
