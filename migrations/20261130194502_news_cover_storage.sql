begin;

insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('pd-news-covers', 'pd-news-covers', true, 2097152, array['image/webp'])
on conflict (id) do update
  set public = excluded.public,
      file_size_limit = excluded.file_size_limit,
      allowed_mime_types = excluded.allowed_mime_types;

create policy pd_news_covers_server_insert on storage.objects
  as restrictive for insert to anon, authenticated
  with check (bucket_id <> 'pd-news-covers');

create policy pd_news_covers_server_update on storage.objects
  as restrictive for update to anon, authenticated
  using (bucket_id <> 'pd-news-covers')
  with check (bucket_id <> 'pd-news-covers');

create policy pd_news_covers_server_delete on storage.objects
  as restrictive for delete to anon, authenticated
  using (bucket_id <> 'pd-news-covers');

commit;
