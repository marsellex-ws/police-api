begin;
create table public.pd_binder_guides (
  binder_id uuid primary key,
  title text not null check (char_length(title) between 1 and 120),
  body_html text not null check (octet_length(body_html) between 1 and 600000),
  is_important boolean not null default false,
  version integer not null default 1 check(version>0),
  updated_at timestamptz not null default now()
);
alter table public.pd_binder_guides enable row level security;
revoke all on public.pd_binder_guides from public,anon,authenticated;

create function pd_admin_read_private.binder_link_ids(links jsonb,previous jsonb)
returns jsonb language plpgsql volatile security invoker set search_path='' as $$
declare
  link jsonb;
  current_id text;
  ids text[]:='{}';
  result jsonb:='[]';
begin
  for link in select value from jsonb_array_elements(coalesce(links,'[]'::jsonb)) loop
    current_id:=lower(link->>'id');
    if current_id is null or current_id !~ '^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$' or current_id=any(ids) then
      select old->>'id' into current_id
      from jsonb_array_elements(coalesce(previous,'[]'::jsonb)) old
      where old->>'url'=link->>'url' and old->>'id' ~ '^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$'
        and not ((old->>'id')=any(ids))
      order by (old->>'label'=link->>'label') desc nulls last limit 1;
    end if;
    current_id:=coalesce(current_id,gen_random_uuid()::text);
    ids:=array_append(ids,current_id);
    result:=result||jsonb_build_array(link||jsonb_build_object('id',current_id));
  end loop;
  return result;
end;
$$;
revoke execute on function pd_admin_read_private.binder_link_ids(jsonb,jsonb) from public,anon,authenticated;

create function pd_admin_read_private.homepage_binder_ids()
returns trigger language plpgsql security definer set search_path='' as $$
declare
  item jsonb;
  earlier jsonb;
  new_buttons jsonb:='[]';
begin
  new.links:=pd_admin_read_private.binder_link_ids(new.links,old.links);
  if new.buttons is not null then
    for item in select value from jsonb_array_elements(new.buttons) loop
      if item->>'type'='list' then
        select p->'links' into earlier from jsonb_array_elements(coalesce(old.buttons,'[]'::jsonb)) p
        where p->>'type'='list' and (
          lower(p->>'label')=lower(item->>'label') or
          (p->>'label' ilike '%биндер%' and item->>'label' ilike '%биндер%'))
        order by (lower(p->>'label')=lower(item->>'label')) desc limit 1;
        item:=item||jsonb_build_object('links',pd_admin_read_private.binder_link_ids(item->'links',
          coalesce(earlier,case when item->>'label' ilike '%биндер%' then old.links end)));
      end if;
      new_buttons:=new_buttons||jsonb_build_array(item);
    end loop;
    new.buttons:=new_buttons;
  end if;
  return new;
end;
$$;
revoke execute on function pd_admin_read_private.homepage_binder_ids() from public,anon,authenticated;
create trigger pd_binder_link_identity before update of links,buttons on public.pd_homepage_binder
for each row execute function pd_admin_read_private.homepage_binder_ids();
update public.pd_homepage_binder set links=links,buttons=buttons,version=version+1 where id=1;

create function pd_admin_read_private.binder_links()
returns table(id uuid,label text,download_url text,enabled boolean,sort_index bigint)
language sql stable security invoker set search_path='' as $$
  select (x.link->>'id')::uuid,x.link->>'label',x.link->>'url',x.link->>'enabled' is distinct from 'false',x.n
  from public.pd_homepage_binder s
  cross join lateral jsonb_array_elements(coalesce(
    (select item->'links' from jsonb_array_elements(s.buttons) item
      where item->>'type'='list' and item->>'label' ilike '%биндер%' limit 1),s.links)
  ) with ordinality as x(link,n)
  where s.id=1 and x.link->>'id' ~ '^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$'
$$;
revoke execute on function pd_admin_read_private.binder_links() from public,anon,authenticated;

create function pd_admin_read_private.binder_guide_read(p_id uuid,p_session_token text)
returns jsonb language plpgsql stable security definer set search_path='' as $$
declare
  editor boolean:=p_session_token is not null;
  result jsonb;
begin
  if editor and coalesce(pd_admin_read_private.read(p_session_token,'me',null)#>>'{user,role}','')
    not in ('admin','developer','minister') then
    raise sqlstate 'PT403' using message='Недостаточно прав';
  end if;
  if p_id is null then
    select coalesce(jsonb_agg(jsonb_build_object('slug',l.id,'title',coalesce(g.title,l.label),'label',l.label,
      'is_important',coalesce(g.is_important,false),'published',g.binder_id is not null)
      order by g.is_important desc nulls last,l.sort_index),'[]'::jsonb) into result
    from pd_admin_read_private.binder_links() l left join public.pd_binder_guides g on g.binder_id=l.id
    where editor or (l.enabled and g.binder_id is not null);
    return jsonb_build_object('items',result);
  end if;
  select jsonb_build_object('slug',l.id,'title',coalesce(g.title,l.label),'label',l.label,
    'download_url',l.download_url,'body_html',coalesce(g.body_html,''),
    'version',coalesce(g.version,0),'is_important',coalesce(g.is_important,false),'published',g.binder_id is not null)
  into result
  from pd_admin_read_private.binder_links() l left join public.pd_binder_guides g on g.binder_id=l.id
  where l.id=p_id and (editor or (l.enabled and g.binder_id is not null));
  if result is null then raise sqlstate 'PT404' using message='Инструкция не найдена'; end if;
  return jsonb_build_object('section',result);
end;
$$;

create function public.pd_binder_guide_read(p_id uuid default null,p_session_token text default null)
returns jsonb language sql stable security invoker set search_path=''
as $$ select pd_admin_read_private.binder_guide_read(p_id,p_session_token) $$;
revoke execute on function public.pd_binder_guide_read(uuid,text),pd_admin_read_private.binder_guide_read(uuid,text)
  from public;
grant execute on function public.pd_binder_guide_read(uuid,text),pd_admin_read_private.binder_guide_read(uuid,text)
  to anon,authenticated;

create function public.pd_save_binder_guide(p_id uuid,p_title text,p_body_html text,p_version integer,p_is_important boolean)
returns jsonb language plpgsql security definer set search_path='' as $$
declare
  changed public.pd_binder_guides%rowtype;
begin
  perform id from public.pd_homepage_binder where id=1 for share;
  if not exists(select from pd_admin_read_private.binder_links() where id=p_id) then
    raise sqlstate 'PT404' using message='Биндер не найден';
  end if;
  if p_version=0 then
    insert into public.pd_binder_guides(binder_id,title,body_html,is_important)
    values(p_id,p_title,p_body_html,p_is_important)
    on conflict do nothing returning * into changed;
  else
    update public.pd_binder_guides set title=p_title,body_html=p_body_html,is_important=p_is_important,
      version=version+1,updated_at=now()
    where binder_id=p_id and version=p_version returning * into changed;
  end if;
  if changed.binder_id is null then raise sqlstate 'PT409' using message='Инструкция уже изменилась'; end if;
  return jsonb_build_object('slug',p_id,'title',changed.title,'body_html',changed.body_html,
    'version',changed.version,'is_important',changed.is_important,'published',true);
end;
$$;
revoke execute on function public.pd_save_binder_guide(uuid,text,text,integer,boolean) from public,anon,authenticated;
grant execute on function public.pd_save_binder_guide(uuid,text,text,integer,boolean) to service_role;
notify pgrst,'reload schema';
commit;
