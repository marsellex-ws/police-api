alter table public.pd_handbook_sections
  add column is_important boolean not null default false;
