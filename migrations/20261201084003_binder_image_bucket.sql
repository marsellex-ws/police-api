begin;

insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('pd-binder-images', 'pd-binder-images', true, 2097152, array['image/webp'])
on conflict (id) do update
  set public = excluded.public,
      file_size_limit = excluded.file_size_limit,
      allowed_mime_types = excluded.allowed_mime_types;

create policy pd_binder_images_server_insert on storage.objects
  as restrictive for insert to anon, authenticated
  with check (bucket_id <> 'pd-binder-images');

create policy pd_binder_images_server_update on storage.objects
  as restrictive for update to anon, authenticated
  using (bucket_id <> 'pd-binder-images')
  with check (bucket_id <> 'pd-binder-images');

create policy pd_binder_images_server_delete on storage.objects
  as restrictive for delete to anon, authenticated
  using (bucket_id <> 'pd-binder-images');

commit;
