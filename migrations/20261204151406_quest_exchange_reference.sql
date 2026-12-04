begin;

-- Keep the two manual exchanges visible as references without opening new request types.
update public.pd_quest_rewards set active=false,
  conditions='Требуется согласование с руководством.'
where id in ('senior_21','senior_22') and conditions='';

create function pd_admin_read_private.quest_exchange_catalog()
returns jsonb language sql stable security definer set search_path = '' as $$
  select jsonb_build_object('ok',true,'items',coalesce(jsonb_agg(to_jsonb(r) order by r.sort_order,r.id),'[]'::jsonb))
  from (
    select id,title,audience,cost,cost_label,conditions,sort_order,active
    from public.pd_quest_rewards where active or id in ('senior_21','senior_22')
  ) r;
$$;

create or replace function public.pd_quest_workspace(p_resource text,p_session_token text default null)
returns jsonb language sql stable security invoker set search_path = '' as $$
  select case when p_resource='rewards' then pd_admin_read_private.quest_exchange_catalog()
    else pd_admin_read_private.quest_workspace(p_session_token,p_resource) end;
$$;

revoke all on function pd_admin_read_private.quest_exchange_catalog() from public,anon,authenticated;
grant execute on function pd_admin_read_private.quest_exchange_catalog() to anon,authenticated,service_role;

commit;
