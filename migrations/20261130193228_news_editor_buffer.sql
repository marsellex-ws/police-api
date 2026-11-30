begin;

alter table public.pd_news_posts
  add column category_color text not null default '#155795'
  check (category_color ~ '^#[0-9a-f]{6}$');
grant select (category_color) on public.pd_news_posts to anon, authenticated;

create table public.pd_news_editor_assets (
  kind text not null,
  value text not null,
  color text,
  touched_at timestamptz not null default now(),
  asset_key text generated always as (md5(case when kind = 'category' then lower(value) else value end)) stored,
  primary key (kind, asset_key),
  check (
    (kind = 'image' and value like 'https://%' and char_length(value) <= 1500 and color is null)
    or (kind = 'category' and char_length(btrim(value)) between 1 and 32
        and color is not null and color ~ '^#[0-9a-f]{6}$')
  )
);
create index pd_news_editor_assets_recent on public.pd_news_editor_assets (kind, touched_at desc, asset_key);
alter table public.pd_news_editor_assets enable row level security;
revoke all on public.pd_news_editor_assets from public, anon, authenticated;
grant select, insert, update on public.pd_news_editor_assets to service_role;

insert into public.pd_news_editor_assets (kind, value, color, touched_at)
select distinct on (lower(category)) 'category', category, category_color, created_at
from public.pd_news_posts
order by lower(category), created_at desc, id desc;

insert into public.pd_news_editor_assets (kind, value, touched_at)
select distinct on (image_url) 'image', image_url, created_at
from public.pd_news_posts
order by image_url, created_at desc, id desc;

create function pd_admin_read_private.remember_news_assets()
returns trigger
language plpgsql security invoker set search_path = ''
as $$
begin
  insert into public.pd_news_editor_assets (kind, value, color)
  values ('category', new.category, new.category_color), ('image', new.image_url, null)
  on conflict (kind, asset_key) do update
    set value = excluded.value, color = excluded.color,
        touched_at = greatest(public.pd_news_editor_assets.touched_at, excluded.touched_at);
  return new;
end;
$$;
revoke execute on function pd_admin_read_private.remember_news_assets() from public, anon, authenticated;
create trigger pd_news_remember_assets
after insert or update of category, category_color, image_url on public.pd_news_posts
for each row execute function pd_admin_read_private.remember_news_assets();

create or replace function pd_admin_read_private.news(p_session_token text, p_offset integer)
returns jsonb
language plpgsql stable security definer set search_path = ''
as $$
begin
  if (pd_admin_read_private.read(p_session_token, 'me', null) #>> '{user,is_admin}') is distinct from 'true' then
    raise sqlstate 'PT403' using message = 'Недостаточно прав';
  end if;
  return jsonb_build_object(
    'ok', true,
    'items', coalesce((
      select jsonb_agg(to_jsonb(post) order by post.created_at desc, post.id desc)
      from (
        select id, category, category_color, title, image_url, body, mirror_to_vk, version, created_at
        from public.pd_news_posts
        order by created_at desc, id desc
        offset greatest(coalesce(p_offset, 0), 0) limit 16
      ) post
    ), '[]'::jsonb),
    'images', coalesce((
      select jsonb_agg(value order by touched_at desc, asset_key)
      from (
        select value, touched_at, asset_key from public.pd_news_editor_assets
        where kind = 'image' order by touched_at desc, asset_key limit 10
      ) recent
    ), '[]'::jsonb),
    'categories', coalesce((
      select jsonb_agg(jsonb_build_object('name', value, 'color', color) order by touched_at desc, asset_key)
      from (
        select value, color, touched_at, asset_key from public.pd_news_editor_assets
        where kind = 'category' order by touched_at desc, asset_key limit 10
      ) recent
    ), '[]'::jsonb)
  );
end;
$$;

commit;
