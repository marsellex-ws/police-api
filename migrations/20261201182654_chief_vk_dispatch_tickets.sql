begin;
create table public.pd_chief_vk_dispatch_tickets (
  token_hash bytea primary key,
  expires_at timestamptz not null
);
alter table public.pd_chief_vk_dispatch_tickets enable row level security;
revoke all on public.pd_chief_vk_dispatch_tickets from public,anon,authenticated;

-- The shared pg_net queue does not carry a reusable dispatch credential.
create or replace function public.pd_claim_chief_vk(p_dispatch_key text)
returns jsonb language plpgsql security definer set search_path='' as $$
declare
  community_key text;
  jobs jsonb;
begin
  delete from public.pd_chief_vk_dispatch_tickets
    where token_hash=extensions.digest(p_dispatch_key,'sha256') and expires_at>now();
  if not found then
    raise sqlstate 'PT401' using message='Недействительный ключ отправки';
  end if;
  select v.decrypted_secret into community_key from public.pd_chief_vk_config_state settings
    join vault.decrypted_secrets v on v.id=settings.vk_secret_id where settings.id=1 and settings.enabled;
  if community_key is null then return jsonb_build_object('jobs','[]'::jsonb); end if;

  update public.pd_chief_vk_outbox set state='failed',last_error=coalesce(last_error,'Превышено число попыток отправки')
    where state='pending' and attempts>=8 and next_try<=now();
  with due as (
    select o.id from public.pd_chief_vk_outbox o
    join public.pd_chief_vk_config_state s on s.id=1 and s.enabled and o.recipient=any(s.recipients)
    where o.state='pending' and o.next_try<=now() and o.attempts<8
    order by o.next_try,o.id limit 8 for update of o skip locked
  ), taken as (
    update public.pd_chief_vk_outbox o set attempts=o.attempts+1,next_try=now()+interval '5 minutes'
    from due where o.id=due.id
    returning o.id,o.recipient,o.nickname,o.kind,o.points,o.happened_at,o.attempts
  )
  select jsonb_agg(to_jsonb(taken) order by id) into jobs from taken;
  return jsonb_build_object('token',case when jobs is not null then community_key end,'jobs',coalesce(jobs,'[]'::jsonb));
end;
$$;

create or replace function pd_admin_read_private.dispatch_chief_vk()
returns void language plpgsql volatile security invoker set search_path='' as $$
declare
  ticket text;
begin
  delete from public.pd_chief_vk_dispatch_tickets where expires_at<=now();
  if exists(select from public.pd_chief_vk_config_state where id=1 and enabled)
     and exists(select from public.pd_chief_vk_outbox where state='pending' and next_try<=now()) then
    ticket:=encode(extensions.gen_random_bytes(32),'hex');
    insert into public.pd_chief_vk_dispatch_tickets(token_hash,expires_at)
      values(extensions.digest(ticket,'sha256'),now()+interval '3 minutes');
    perform net.http_post(
      url:='https://police-api-b2y4.onrender.com/api/portal/internal/chief-vk',
      headers:=jsonb_build_object('Content-Type','application/json','Authorization','Bearer '||ticket),
      timeout_milliseconds:=60000);
  end if;
end;
$$;
commit;
