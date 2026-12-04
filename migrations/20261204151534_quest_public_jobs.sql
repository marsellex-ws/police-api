begin;

create function pd_admin_read_private.quest_public_jobs()
returns jsonb language sql stable security definer set search_path = '' as $$
  select jsonb_build_object('ok',true,'items',coalesce(jsonb_agg(to_jsonb(j) order by j.sort_order,j.id),'[]'::jsonb))
  from (
    select id,title,audience,points_min,points_max,calc_type,requirements,daily_limit,weekly_limit,sort_order
    from public.pd_quest_catalog where active
  ) j;
$$;

create or replace function public.pd_quest_workspace(p_resource text,p_session_token text default null)
returns jsonb language sql stable security invoker set search_path = '' as $$
  select case p_resource
    when 'rewards' then pd_admin_read_private.quest_exchange_catalog()
    when 'jobs' then pd_admin_read_private.quest_public_jobs()
    else pd_admin_read_private.quest_workspace(p_session_token,p_resource) end;
$$;

revoke all on function pd_admin_read_private.quest_public_jobs() from public,anon,authenticated;
grant execute on function pd_admin_read_private.quest_public_jobs() to anon,authenticated,service_role;

commit;
