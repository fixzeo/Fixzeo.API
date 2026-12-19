-- Appliances: the customer books a named service ("Fridge repair", "AC service") and sees a starting price that the expert
-- confirms after checking. Nothing is booked as a separate paid inspection any more in the customer's eyes: the
-- visit fee (waived when the quote is approved) stays as it was.
--
--   * Each appliance has a list of faults (services with an appliance_type). The old one-line "repair" service per
--     appliance is switched off. The ₹99 appliance visit stays: it is what a booking is made on.
--   * New appliance type Gas stove.
--   * A repair at a shop has a time limit by appliance: 6 hours for small appliances, 1 day for large ones. The expert
--     no longer types a number of days; the server sets the promise from the appliances on the booking.
--   * A quote can only list faults of the appliances on the booking (checked by appliance_type).
-- Services that are switched off are not deleted, so old bookings keep their lines.
-- The prices of the faults are a first guess and are set again when the price list is reviewed.

-- ---------------------------------------------------------------- columns
alter table public.services add column appliance_type text references public.appliance_types (code);
alter table public.appliance_types add column shop_hours smallint not null default 24 check (shop_hours between 1 and 72);
alter table public.case_appliances add column fault_service_id uuid references public.services (id);
alter table public.workshop_orders add column promised_hours smallint;
update public.workshop_orders set promised_hours = promised_days * 24 where promised_hours is null;
alter table public.workshop_orders alter column promised_hours set not null;
alter table public.workshop_orders add constraint workshop_orders_promised_hours_check check (promised_hours between 1 and 72);

-- ---------------------------------------------------------------- Gas stove and the time limits
insert into public.appliance_types (code, name_en, name_hi, sort_order)
values ('gas_stove', 'Gas stove', 'गैस स्टोव', 120)
on conflict (code) do nothing;
update public.appliance_types set shop_hours = 6
 where code in ('grinder', 'mixer', 'gas_stove', 'microwave', 'geyser', 'stabiliser', 'water_pump', 'ro');
update public.appliance_types set shop_hours = 24
 where code in ('washing_machine', 'fridge', 'ac', 'tv');

-- ---------------------------------------------------------------- the old repair lines are switched off
update public.services set is_active = false where code ~ '^ap_[a-z_]+_repair$';

-- ---------------------------------------------------------------- services
with s (type, code, name_en, name_hi, sort_order, t1, t2, t3) as (
  values
    ('grinder', 'ap_grinder_fix', 'Grinder repair', 'ग्राइंडर रिपेयर', 9200, 299, 249, 179),
    ('mixer', 'ap_mixer_fix', 'Mixer repair', 'मिक्सर रिपेयर', 9210, 299, 249, 179),
    ('washing_machine', 'ap_washing_machine_fix', 'Washing machine repair', 'वॉशिंग मशीन रिपेयर', 9220, 449, 349, 249),
    ('fridge', 'ap_fridge_fix', 'Fridge repair', 'फ़्रिज रिपेयर', 9230, 699, 549, 399),
    ('ac', 'ap_ac_fix', 'AC repair', 'एसी रिपेयर', 9240, 799, 649, 499),
    ('ac', 'ap_ac_service', 'AC service', 'एसी सर्विस', 9250, 599, 499, 399),
    ('ac', 'ap_ac_install', 'AC installation', 'एसी लगाना', 9260, 1499, 1199, 899),
    ('ac', 'ap_ac_uninstall', 'AC uninstallation', 'एसी उतारना', 9270, 799, 649, 499),
    ('microwave', 'ap_microwave_fix', 'Microwave repair', 'माइक्रोवेव रिपेयर', 9280, 549, 449, 329),
    ('geyser', 'ap_geyser_fix', 'Geyser repair', 'गीज़र रिपेयर', 9290, 499, 399, 299),
    ('tv', 'ap_tv_fix', 'TV repair', 'टीवी रिपेयर', 9300, 599, 499, 379),
    ('ro', 'ap_ro_fix', 'RO repair', 'RO रिपेयर', 9310, 399, 299, 229),
    ('stabiliser', 'ap_stabiliser_fix', 'Stabiliser repair', 'स्टेबलाइज़र रिपेयर', 9320, 399, 299, 229),
    ('water_pump', 'ap_water_pump_motor_fix', 'Water motor repair', 'वाटर मोटर रिपेयर', 9330, 449, 349, 249),
    ('water_pump', 'ap_water_pump_fix', 'Water pump repair', 'वाटर पंप रिपेयर', 9340, 449, 349, 249),
    ('gas_stove', 'ap_gas_stove_fix', 'Gas stove repair', 'गैस स्टोव रिपेयर', 9350, 299, 249, 179)
), inserted as (
  insert into public.services (code, trade, job_type, category_id, name_en, name_hi, sort_order, appliance_type)
  select s.code, c.trade, 'after_inspection'::public.job_type, c.id, s.name_en, s.name_hi, s.sort_order, s.type
    from s join public.service_categories c on c.code = 'ap_repair'
  on conflict (code) do nothing
  returning id, code
)
insert into public.rate_card (service_id, city_tier, price_paise)
select i.id, t.tier, (case t.tier when 1 then s.t1 when 2 then s.t2 else s.t3 end) * 100
  from inserted i join s on s.code = i.code
 cross join (values (1), (2), (3)) as t (tier)
on conflict (service_id, city_tier) do nothing;

-- ---------------------------------------------------------------- booking: one named fault per appliance
create or replace function public.book_appliances(p_case_id uuid, p_home_id uuid, p_appliances jsonb, p_slot_start timestamptz)
returns uuid
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_user uuid := auth.uid();
  v_service uuid;
  v_desc text;
  v_types text[];
begin
  if v_user is null then
    raise exception using errcode = '42501', message = 'not_signed_in';
  end if;
  if exists (select 1 from public.cases where id = p_case_id and customer_id = v_user) then
    return p_case_id;
  end if;
  if p_slot_start is null then
    raise exception using errcode = 'P0001', message = 'now_unavailable';
  end if;
  if p_appliances is null or jsonb_typeof(p_appliances) <> 'array' or jsonb_array_length(p_appliances) not between 1 and 5
     or exists (
       select 1 from jsonb_array_elements(p_appliances) e
        where jsonb_typeof(e) <> 'object'
           or coalesce(e ->> 'type', '') = ''
           or char_length(coalesce(btrim(e ->> 'problem'), '')) > 300
           or coalesce(e ->> 'fault', '') = ''
           or char_length(coalesce(e ->> 'brand', '')) > 40
           or (coalesce(e ->> 'age_years', '') <> '' and (e ->> 'age_years') !~ '^[0-9]{1,2}$')
     ) then
    raise exception using errcode = 'P0001', message = 'invalid_appliances';
  end if;
  select array_agg(e ->> 'type') into v_types from jsonb_array_elements(p_appliances) e;
  if not private.appliance_types_valid(v_types) then
    raise exception using errcode = 'P0001', message = 'invalid_appliances';
  end if;
  if exists (
    select 1 from jsonb_array_elements(p_appliances) e
     where not exists (select 1 from public.services s
                        where s.code = e ->> 'fault' and s.is_active and s.appliance_type = e ->> 'type')
  ) then
    raise exception using errcode = 'P0001', message = 'invalid_appliances';
  end if;
  select id into v_service from public.services where code = 'ap_inspection_visit' and is_active;
  if v_service is null then
    raise exception using errcode = 'P0001', message = 'invalid_items';
  end if;

  select string_agg(
           t.name_en
             || case when nullif(btrim(coalesce(e ->> 'brand', '')), '') is not null or nullif(e ->> 'age_years', '') is not null
                     then ' (' || concat_ws(', ', nullif(btrim(coalesce(e ->> 'brand', '')), ''),
                                            case when nullif(e ->> 'age_years', '') is not null then (e ->> 'age_years') || ' yrs' end) || ')'
                     else '' end
             || ': ' || (select s.name_en from public.services s where s.code = e ->> 'fault')
             || coalesce(' - ' || nullif(btrim(coalesce(e ->> 'problem', '')), ''), ''), E'\n' order by t.sort_order)
    into v_desc
    from jsonb_array_elements(p_appliances) e
    join public.appliance_types t on t.code = e ->> 'type';

  perform public.book_case(p_case_id, p_home_id, 'appliances',
    jsonb_build_array(jsonb_build_object('service_id', v_service, 'quantity', 1)), p_slot_start, v_desc);

  insert into public.case_appliances (case_id, appliance_type, brand, age_years, problem, fault_service_id)
  select p_case_id, e ->> 'type', nullif(btrim(coalesce(e ->> 'brand', '')), ''), nullif(e ->> 'age_years', '')::smallint,
         left(f.name_en || coalesce(' - ' || nullif(btrim(coalesce(e ->> 'problem', '')), ''), ''), 300), f.id
    from jsonb_array_elements(p_appliances) e
    join public.services f on f.code = e ->> 'fault';
  -- Matching ran inside book_case, before the appliances were on the booking: take back offers to experts who
  -- cannot repair all of them.
  update public.job_offers o set status = 'expired', responded_at = now()
   where o.status = 'pending'
     and o.job_id in (select j.id from public.jobs j where j.case_id = p_case_id)
     and not private.pro_can_do_case_appliances(o.pro_id, p_case_id);
  return p_case_id;
end;
$$;

-- ---------------------------------------------------------------- quote: only faults of the booked appliances
create or replace function public.submit_quote(p_job_id uuid, p_items jsonb, p_note text default null, p_parts jsonb default '[]'::jsonb)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_job public.jobs;
  v_case public.cases;
  v_factor numeric := (select value::numeric from private.settings where key = 'quote_max_factor');
  v_factor_survey numeric := (select value::numeric from private.settings where key = 'quote_max_factor_survey');
  v_note text := nullif(btrim(coalesce(p_note, '')), '');
  v_rows int;
  v_distinct int;
  v_matched int;
  v_bad_qty int;
  v_bad_price int;
  v_total bigint;
  v_part_rows int;
  v_part_distinct int;
  v_part_matched int;
  v_part_bad int;
  v_parts_total bigint;
begin
  select * into v_job from public.jobs where id = p_job_id and pro_id = auth.uid() for update;
  if not found then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  select * into v_case from public.cases where id = v_job.case_id for update;
  if v_job.status <> 'started' or v_case.job_type <> 'diagnose_and_fix'
     or v_case.status not in ('inspected', 'quoted', 'approved') then
    raise exception using errcode = 'P0001', message = 'invalid_step';
  end if;

  if p_items is null or jsonb_typeof(p_items) <> 'array'
     or jsonb_array_length(p_items) not between 1 and 15
     or p_parts is null or jsonb_typeof(p_parts) <> 'array'
     or jsonb_array_length(p_parts) > 10
     or (v_note is not null and char_length(v_note) > 500) then
    raise exception using errcode = 'P0001', message = 'invalid_items';
  end if;
  if exists (
    select 1 from jsonb_array_elements(p_items) e
     where jsonb_typeof(e) <> 'object'
        or coalesce(e ->> 'service_id', '') !~ '^[0-9a-fA-F-]{36}$'
        or coalesce(e ->> 'quantity', '') !~ '^[0-9]{1,2}$'
        or coalesce(e ->> 'unit_price_paise', '') !~ '^[0-9]{1,9}$'
  ) or exists (
    select 1 from jsonb_array_elements(p_parts) e
     where jsonb_typeof(e) <> 'object'
        or coalesce(e ->> 'part_id', '') !~ '^[0-9a-fA-F-]{36}$'
        or coalesce(e ->> 'quantity', '') !~ '^[0-9]{1,2}$'
  ) then
    raise exception using errcode = 'P0001', message = 'invalid_items';
  end if;

  with req as (
    select (e ->> 'service_id')::uuid as service_id,
           (e ->> 'quantity')::int as quantity,
           (e ->> 'unit_price_paise')::int as price
      from jsonb_array_elements(p_items) e
  )
  select count(*),
         count(distinct r.service_id),
         count(rc.price_paise),
         count(*) filter (where r.quantity not between 1 and 10),
         count(*) filter (where rc.price_paise is not null and (
           r.price < rc.price_paise
           or r.price > case when s.job_type = 'after_inspection'
                             then floor(rc.price_paise * case when s.survey_first then v_factor_survey else v_factor end)
                             else rc.price_paise end
         )),
         coalesce(sum(r.price::bigint * r.quantity), 0)
    into v_rows, v_distinct, v_matched, v_bad_qty, v_bad_price, v_total
    from req r
    left join public.services s
      on s.id = r.service_id and s.is_active and s.trade = v_case.trade
     and s.job_type in ('quick_fix', 'after_inspection')
     and not exists (select 1 from public.service_categories cat where cat.id = s.category_id and not cat.is_active)
    left join public.rate_card rc on rc.service_id = s.id and rc.city_tier = v_case.city_tier;

  if v_distinct <> v_rows or v_matched <> v_rows or v_bad_qty > 0 then
    raise exception using errcode = 'P0001', message = 'invalid_items';
  end if;
  if v_bad_price > 0 then
    raise exception using errcode = 'P0001', message = 'price_out_of_range';
  end if;
  -- An appliance repair line must be for an appliance that is on this booking.
  if exists (
    select 1
      from jsonb_array_elements(p_items) e
      join public.services s on s.id = (e ->> 'service_id')::uuid
     where s.appliance_type is not null
       and not (
         case when exists (select 1 from public.case_appliances where case_id = v_case.id)
              then exists (select 1 from public.case_appliances ca where ca.case_id = v_case.id and ca.appliance_type = s.appliance_type)
              else private.pro_can_do_appliance(auth.uid(), s.appliance_type)
         end)
  ) then
    raise exception using errcode = 'P0001', message = 'appliance_not_on_booking';
  end if;

  with req as (
    select (e ->> 'part_id')::uuid as part_id, (e ->> 'quantity')::int as quantity
      from jsonb_array_elements(p_parts) e
  )
  select count(*),
         count(distinct r.part_id),
         count(pr.price_paise),
         count(*) filter (where r.quantity not between 1 and 10),
         coalesce(sum(pr.price_paise::bigint * r.quantity), 0)
    into v_part_rows, v_part_distinct, v_part_matched, v_part_bad, v_parts_total
    from req r
    left join public.parts pt on pt.id = r.part_id and pt.is_active and pt.trade = v_case.trade
    left join public.part_rate_card pr on pr.part_id = pt.id and pr.city_tier = v_case.city_tier;

  if v_part_distinct <> v_part_rows or v_part_matched <> v_part_rows or v_part_bad > 0 then
    raise exception using errcode = 'P0001', message = 'invalid_items';
  end if;

  delete from public.quote_items where case_id = v_case.id;
  insert into public.quote_items (case_id, service_id, quantity, unit_price_paise)
  select v_case.id, (e ->> 'service_id')::uuid, (e ->> 'quantity')::int, (e ->> 'unit_price_paise')::int
    from jsonb_array_elements(p_items) e;

  delete from public.quote_parts where case_id = v_case.id;
  insert into public.quote_parts (case_id, part_id, quantity, unit_price_paise)
  select v_case.id, r.part_id, r.quantity, pr.price_paise
    from (select (e ->> 'part_id')::uuid as part_id, (e ->> 'quantity')::int as quantity
            from jsonb_array_elements(p_parts) e) r
    join public.part_rate_card pr on pr.part_id = r.part_id and pr.city_tier = v_case.city_tier;

  update public.cases
     set status = 'quoted',
         quote_total_paise = v_total + v_parts_total,
         parts_total_paise = v_parts_total,
         advice_only = false,
         quote_note = v_note,
         quoted_at = now(),
         quote_decided_at = null
   where id = v_case.id;
end;
$$;

-- ---------------------------------------------------------------- a described problem (no appliance picked)
-- A customer who describes the problem instead of picking a service books an appliance visit with no appliances on it.
-- Matching then sends it to any expert who can repair some appliance with an approved shop, he quotes appliance
-- services he is able to do, and the shop checks use the appliances on the quote.
create function private.case_appliance_types(p_case uuid) returns text[]
language sql stable security definer set search_path = ''
as $$
  select coalesce(
    (select array_agg(distinct ca.appliance_type) from public.case_appliances ca where ca.case_id = p_case),
    (select array_agg(distinct s.appliance_type) from public.quote_items qi join public.services s on s.id = qi.service_id
      where qi.case_id = p_case and s.appliance_type is not null),
    '{}'::text[])
$$;
revoke all on function private.case_appliance_types(uuid) from public, anon, authenticated;

create or replace function private.pro_can_do_case_appliances(p_pro uuid, p_case uuid) returns boolean
language sql stable security definer set search_path = ''
as $$
  select case
    when exists (select 1 from public.case_appliances where case_id = p_case)
      then not exists (select 1 from public.case_appliances ca
                        where ca.case_id = p_case and not private.pro_can_do_appliance(p_pro, ca.appliance_type))
    else exists (select 1 from public.pro_appliances pa
                  where pa.pro_id = p_pro and private.pro_can_do_appliance(p_pro, pa.appliance_type))
  end
$$;

create or replace function private.pro_shop_ok(p_pro uuid, p_shop uuid, p_case uuid) returns boolean
language sql stable security definer set search_path = ''
as $$
  select exists (select 1 from public.cases where id = p_case and trade = 'appliances')
     and exists (select 1 from public.shops s join public.shop_links l on l.shop_id = s.id and l.pro_id = p_pro
                  where s.id = p_shop and s.status = 'active' and 'workshop' = any (s.abilities) and l.status = 'approved')
     and not exists (
       select 1 from unnest(private.case_appliance_types(p_case)) as t (appliance_type)
        where not exists (select 1 from public.shops s join public.shop_links l on l.shop_id = s.id and l.pro_id = p_pro
                           where s.id = p_shop and l.status = 'approved'
                             and t.appliance_type = any (l.appliances) and t.appliance_type = any (s.appliances)))
$$;

-- ---------------------------------------------------------------- shop promise in hours, set by the server
drop function public.workshop_propose(uuid, uuid, integer, integer);
create function public.workshop_propose(p_job_id uuid, p_shop_id uuid, p_value_paise integer)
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
revoke execute on function public.workshop_propose(uuid, uuid, integer) from public, anon;
grant execute on function public.workshop_propose(uuid, uuid, integer) to authenticated;

create or replace function public.workshop_respond(p_case_id uuid, p_approve boolean)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_order public.workshop_orders;
begin
  select w.* into v_order from public.workshop_orders w join public.cases c on c.id = w.case_id
   where w.case_id = p_case_id and c.customer_id = auth.uid() and w.status = 'proposed' for update of w;
  if not found then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  update public.workshop_orders
     set status = case when p_approve then 'approved' else 'declined' end,
         due_at = case when p_approve then now() + make_interval(hours => promised_hours) end,
         updated_at = now()
   where id = v_order.id;
end;
$$;

create or replace function public.workshop_for_case(p_case_id uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_order public.workshop_orders;
  v_customer boolean;
begin
  select exists (select 1 from public.cases c where c.id = p_case_id and c.customer_id = auth.uid()) into v_customer;
  if not (v_customer or private.is_on_case(p_case_id) or private.is_staff()) then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  select * into v_order from public.workshop_orders
   where case_id = p_case_id and status not in ('declined', 'cancelled')
   order by created_at desc limit 1;
  if not found then
    -- The customer is told when a proposal was declined or cancelled, so the app can stop showing it.
    return null;
  end if;
  return jsonb_build_object(
    'id', v_order.id, 'status', v_order.status, 'declared_value_paise', v_order.declared_value_paise,
    'promised_days', v_order.promised_days, 'promised_hours', v_order.promised_hours, 'due_at', v_order.due_at,
    'overdue', v_order.due_at is not null and v_order.due_at < now() and v_order.status <> 'delivered',
    'pickup_code', case when v_customer and v_order.status = 'approved' then v_order.pickup_code end,
    'delivery_code', case when v_customer and v_order.status = 'ready' then v_order.delivery_code end,
    'shop', (select jsonb_build_object('name', s.name, 'address', s.address, 'phone', s.phone, 'hours', s.hours)
               from public.shops s where s.id = v_order.shop_id),
    'events', coalesce((select jsonb_agg(jsonb_build_object('stage', e.stage, 'photos', e.photos, 'note', e.note,
                                                            'at', e.created_at) order by e.created_at)
                          from public.workshop_events e where e.order_id = v_order.id), '[]'::jsonb));
end;
$$;
