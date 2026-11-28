begin;

create table public.pd_homepage_binder (
  id smallint primary key check (id = 1),
  background_color text not null default '#185aab' check (background_color ~ '^#[0-9a-fA-F]{6}$'),
  background_url text not null default '' check (char_length(background_url)<=700),
  links jsonb not null default '[]'::jsonb check (jsonb_typeof(links)='array' and jsonb_array_length(links)<=12),
  version integer not null default 1 check (version > 0)
);
insert into public.pd_homepage_binder (id,links) values (1,'[{"label":"Биндеры для сотрудников на форуме","url":"https://forum.gta-samp.ru/index.php?/topic/1148254-police-department-ps-allpd-sb-%D0%B1%D0%B8%D0%BD%D0%B4%D0%B5%D1%80%D1%8B-%D0%B4%D0%BB%D1%8F-%D1%81%D0%BE%D1%82%D1%80%D1%83%D0%B4%D0%BD%D0%B8%D0%BA%D0%BE%D0%B2-%D0%BE%D0%B1%D1%83%D1%87%D0%B0%D1%8E%D1%89%D0%B8%D0%B5-%D0%B2%D0%B8%D0%B4%D0%B5%D0%BE/"}]'::jsonb);

alter table public.pd_homepage_binder enable row level security;
revoke all on public.pd_homepage_binder from public, anon, authenticated;
grant select on public.pd_homepage_binder to anon, authenticated;
grant select, update on public.pd_homepage_binder to service_role;
create policy pd_homepage_binder_read on public.pd_homepage_binder
  for select to anon, authenticated using (id=1);

commit;
