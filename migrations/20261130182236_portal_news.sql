begin;

create table public.pd_news_posts (
  id uuid primary key default gen_random_uuid(),
  category text not null check (char_length(btrim(category)) between 1 and 32),
  title text not null check (char_length(btrim(title)) between 1 and 120),
  image_url text not null check (char_length(image_url) <= 1500 and image_url like 'https://%'),
  body text not null check (char_length(btrim(body)) between 1 and 20000),
  mirror_to_vk boolean not null default false,
  created_at timestamptz not null default now(),
  version integer not null default 1 check (version > 0)
);

create index pd_news_posts_feed on public.pd_news_posts (created_at desc, id desc);

alter table public.pd_news_posts enable row level security;
revoke all on public.pd_news_posts from public, anon, authenticated;
grant select (id, category, title, image_url, body, created_at) on public.pd_news_posts to anon, authenticated;
grant select, insert, update on public.pd_news_posts to service_role;
create policy pd_news_posts_read on public.pd_news_posts for select to anon, authenticated using (true);

create function pd_admin_read_private.news(p_session_token text, p_offset integer)
returns jsonb
language plpgsql stable security definer set search_path = ''
as $$
begin
  if (pd_admin_read_private.read(p_session_token, 'me', null) #>> '{user,is_admin}') is distinct from 'true' then
    raise sqlstate 'PT403' using message = 'Недостаточно прав';
  end if;
  return jsonb_build_object('ok', true, 'items', coalesce((
    select jsonb_agg(to_jsonb(post) order by post.created_at desc, post.id desc)
    from (
      select id, category, title, image_url, body, mirror_to_vk, version, created_at
      from public.pd_news_posts
      order by created_at desc, id desc
      offset greatest(coalesce(p_offset, 0), 0) limit 16
    ) post
  ), '[]'::jsonb));
end;
$$;

create function public.pd_admin_news(p_session_token text, p_offset integer default 0)
returns jsonb
language sql stable security invoker set search_path = ''
as $$ select pd_admin_read_private.news(p_session_token, p_offset) $$;

revoke execute on function public.pd_admin_news(text, integer), pd_admin_read_private.news(text, integer)
  from public, anon, authenticated;
grant execute on function public.pd_admin_news(text, integer), pd_admin_read_private.news(text, integer)
  to anon, authenticated;

insert into public.pd_news_posts (category, title, image_url, body, created_at)
values
  ('Реестр', 'Новые возможности реестра',
   'https://police-department.ru/png_police_site/news_police.webp',
   'Удобное управление взысканиями и доступом.', now() - interval '1 second'),
  ('Экзамены', 'Электронная аттестация',
   'https://police-department.ru/png_police_site/news_exams.webp',
   'Проверка знаний сотрудников полиции.', now() - interval '2 seconds'),
  ('Квесты', 'Задания для руководящего состава',
   'https://police-department.ru/png_police_site/news_staff.webp',
   'Новые форматы активности и достижений.', now() - interval '3 seconds');

commit;
