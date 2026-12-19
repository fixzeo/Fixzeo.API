-- Workshop owners: see the repairs sent to their workshop, and the workshop's opening hours now count.
--
--   * shop_repairs(shop, open): members (owner or staff) of a workshop list the repair orders of THAT workshop.
--     It is read-only. The expert on the job stays responsible for it and still records pickup, stages and
--     delivery (workshop_pickup, workshop_stage, workshop_deliver). No customer name, address, phone, photos or
--     notes are shown: the owner sees the appliance, the expert, the stage and the promised time.
--   * Hours: workshop_propose refuses a closed workshop (shop_closed), using the same private.shop_is_open as
--     material shops; workshop_shops tells the expert which workshops are open now. A workshop with no hours
--     set counts as open. Orders the customer already approved are not affected by hours.

create function public.shop_repairs(p_shop_id uuid, p_open boolean default true)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
begin
  if not private.is_shop_member(p_shop_id)
     or not exists (select 1 from public.shops s where s.id = p_shop_id and 'workshop' = any (s.abilities)) then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  return coalesce((
    select jsonb_agg(jsonb_build_object(
             'order_id', w.id, 'status', w.status, 'appliances', to_jsonb(private.case_appliance_types(w.case_id)),
             'pro_name', pr.full_name, 'declared_value_paise', w.declared_value_paise,
             'promised_days', w.promised_days, 'due_at', w.due_at,
             'created_at', w.created_at, 'updated_at', w.updated_at,
             'stages', (select coalesce(jsonb_agg(jsonb_build_object('stage', e.stage, 'at', e.created_at) order by e.created_at, e.id), '[]'::jsonb)
                          from public.workshop_events e where e.order_id = w.id)
           ) order by w.updated_at desc)
      from (select * from public.workshop_orders w0
             where w0.shop_id = p_shop_id and w0.status not in ('proposed', 'declined')
               and (w0.status in ('approved', 'picked_up', 'at_shop', 'diagnosed', 'repairing', 'ready')) = p_open
             order by w0.updated_at desc limit 100) w
      join public.pros pr on pr.id = w.pro_id), '[]'::jsonb);
end;
$$;
revoke all on function public.shop_repairs(uuid, boolean) from public, anon;
grant execute on function public.shop_repairs(uuid, boolean) to authenticated;

-- The expert's list of workshops now says which are open.
create or replace function public.workshop_shops(p_job_id uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_job public.jobs;
begin
  select * into v_job from public.jobs where id = p_job_id and pro_id = auth.uid();
  if not found then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  return coalesce((
    select jsonb_agg(jsonb_build_object('id', s.id, 'name', s.name, 'address', s.address, 'phone', s.phone,
                                        'hours', s.hours, 'value_cap_paise', s.value_cap_paise,
                                        'open_now', coalesce((st.j ->> 'open')::boolean, true),
                                        'next_open', st.j ->> 'next_open') order by s.name)
      from public.shops s
      cross join lateral (select private.shop_status(s.id) as j) st
     where private.pro_shop_ok(auth.uid(), s.id, v_job.case_id)
  ), '[]'::jsonb);
end;
$$;

-- Same as before, plus: a closed workshop takes no new proposal (shop_closed).
create or replace function public.workshop_propose(p_job_id uuid, p_shop_id uuid, p_value_paise integer)
returns uuid
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_job public.jobs;
  v_case public.cases;
  v_cap integer;
  v_id uuid;
  v_hours integer;
begin
  select * into v_job from public.jobs where id = p_job_id and pro_id = auth.uid() for update;
  if not found then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  select * into v_case from public.cases where id = v_job.case_id for update;
  if v_case.trade <> 'appliances' or v_job.status <> 'started' or v_case.status <> 'approved' then
    raise exception using errcode = 'P0001', message = 'invalid_step';
  end if;
  if p_value_paise is null or p_value_paise < 0 then
    raise exception using errcode = 'P0001', message = 'invalid_order';
  end if;
  -- The promise to the customer: the longest limit among the appliances on the booking (or, for a described problem, on the quote).
  select coalesce(max(t.shop_hours), 24) into v_hours
    from public.appliance_types t
   where t.code = any (private.case_appliance_types(v_case.id));
  if not private.pro_shop_ok(auth.uid(), p_shop_id, v_case.id) then
    raise exception using errcode = 'P0001', message = 'shop_not_ok';
  end if;
  if not private.shop_is_open(p_shop_id) then
    raise exception using errcode = 'P0001', message = 'shop_closed';
  end if;
  select value_cap_paise into v_cap from public.shops where id = p_shop_id;
  if p_value_paise > v_cap then
    raise exception using errcode = 'P0001', message = 'value_too_high';
  end if;
  -- A new proposal replaces one the customer has not answered.
  update public.workshop_orders set status = 'cancelled', updated_at = now()
   where case_id = v_case.id and status = 'proposed';
  begin
    insert into public.workshop_orders (case_id, job_id, pro_id, shop_id, declared_value_paise, promised_days, promised_hours)
    values (v_case.id, v_job.id, auth.uid(), p_shop_id, p_value_paise, greatest(1, (v_hours + 23) / 24), v_hours)
    returning id into v_id;
  exception when unique_violation then
    raise exception using errcode = 'P0001', message = 'invalid_step';
  end;
  return v_id;
end;
$$;
