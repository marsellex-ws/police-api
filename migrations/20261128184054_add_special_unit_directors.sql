begin;

alter table public.pd_portal_leadership
  drop constraint pd_portal_leadership_slot_check,
  add constraint pd_portal_leadership_slot_check check (slot in (
    'responsible','curator_lspd','curator_sfpd','curator_lvpd','minister',
    'leader_lspd','leader_sfpd','leader_lvpd','swat_commander','swat_commander_2',
    'swat_deputy','swat_deputy_2','swat_director','fbi_hrt_director'
  ));

insert into public.pd_portal_leadership (slot) values ('swat_director'), ('fbi_hrt_director')
on conflict (slot) do nothing;

-- Preserve existing custom ordering and insert the director ahead of the SWAT line.
update public.pd_leadership_order as layout
set slots = (
  select array_agg(slot order by position, priority) from (
    select slot, position, 1 as priority from unnest(layout.slots) with ordinality as existing(slot, position)
    union all
    select 'swat_director', coalesce(min(position), cardinality(layout.slots) + 1), 0
    from unnest(layout.slots) with ordinality as existing(slot, position)
    where slot in ('swat_commander','swat_deputy','swat_deputy_2')
    having not ('swat_director' = any(layout.slots))
    union all
    select 'fbi_hrt_director', cardinality(layout.slots) + 2, 0
    where not ('fbi_hrt_director' = any(layout.slots))
  ) entries
), version = version + 1
where id = 1 and not (slots @> array['swat_director','fbi_hrt_director']);

create or replace function public.pd_move_leadership_slot(p_slot text,p_neighbor text,p_version integer,p_actor text)
returns jsonb
language plpgsql security invoker set search_path = ''
as $$
declare
  v_layout public.pd_leadership_order%rowtype;
  v_curators text[] := array['responsible','curator_lspd','curator_sfpd','curator_lvpd'];
  v_leaders text[] := array['leader_lspd','leader_sfpd','leader_lvpd'];
  v_swat text[] := array['swat_director','swat_commander','swat_deputy','swat_deputy_2'];
  v_line text[];
  v_slots text[];
  v_a integer;
  v_b integer;
begin
  select * into strict v_layout from public.pd_leadership_order where id=1 for update;
  if v_layout.version is distinct from p_version then
    return jsonb_build_object('ok',false,'conflict',true,'slots',v_layout.slots,'version',v_layout.version);
  end if;

  if (select count(*) from public.pd_portal_leadership where slot=any(v_curators)
      and btrim(nickname)<>'' and btrim(vk_url)<>'' and btrim(forum_url)<>'')=4 then
    v_leaders := array_prepend('minister',v_leaders);
  else
    v_curators := array_append(v_curators,'minister');
  end if;

  v_line := case when p_slot=any(v_curators) then v_curators
    when p_slot=any(v_leaders) then v_leaders when p_slot=any(v_swat) then v_swat end;
  if v_line is null or p_neighbor is null or not p_neighbor=any(v_line) then
    return jsonb_build_object('ok',false);
  end if;

  select array_agg(slot order by pos) into v_slots
  from unnest(v_layout.slots) with ordinality as ordered(slot,pos) where slot=any(v_line);
  if abs(array_position(v_slots,p_slot)-array_position(v_slots,p_neighbor)) is distinct from 1 then
    return jsonb_build_object('ok',false);
  end if;

  v_a := array_position(v_layout.slots,p_slot);
  v_b := array_position(v_layout.slots,p_neighbor);
  v_layout.slots[v_a] := p_neighbor;
  v_layout.slots[v_b] := p_slot;
  update public.pd_leadership_order set slots=v_layout.slots,version=version+1
    where id=1 returning * into v_layout;
  insert into public.pd_portal_admin_events(actor,target,action)
    values(p_actor,p_slot,'set_leadership');
  return jsonb_build_object('ok',true,'slots',v_layout.slots,'version',v_layout.version);
end;
$$;
revoke execute on function public.pd_move_leadership_slot(text,text,integer,text) from public, anon, authenticated;
grant execute on function public.pd_move_leadership_slot(text,text,integer,text) to service_role;

commit;
