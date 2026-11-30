begin;

alter table public.pd_homepage_binder
  add column buttons jsonb check (
    buttons is null or (jsonb_typeof(buttons) = 'array' and jsonb_array_length(buttons) <= 8)
  ),
  add column tile_order text[] not null default '{}' check (cardinality(tile_order) <= 10);

commit;
