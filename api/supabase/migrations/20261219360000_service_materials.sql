-- Materials a service normally needs, shown before booking (estimate) and to the expert (suggestion).
--
--   * service_materials (created with the engine) maps a service to the catalogue parts it usually needs.
--   * material_estimate(home, items): the customer sees service price and the estimated material price at booking,
--     based on real shop listings near his home (never a hardcoded price). It is always an ESTIMATE: it becomes a
--     confirmed price only when the expert picks a shop (case_materials then shows that shop's locked price).
--     The customer never sees which shop.
--   * pro_suggested_materials(job): the parts the booked services need that are not requested yet, so the expert
--     adds them to the SAME procurement request in one tap (pro_request_materials).
--   * staff_service_materials / staff_set_service_material: staff manage the mapping.
-- One fan regulator pair is seeded because the spec itself uses it as the example; the rest of the list is a
-- business input.

-- Lowest price at an eligible shop (active, in its own radius or pincode list, enough free stock).
create function private.cheapest_part_price(
  p_point extensions.geography, p_pincode text, p_part uuid, p_qty numeric)
returns integer
language sql
stable
security definer
set search_path = ''
as $$
  select min(i.price_paise)::integer
    from public.shops s
    join public.shop_inventory i on i.shop_id = s.id and i.part_id = p_part and i.deleted_at is null and i.is_available
   where s.status = 'active'
     and i.stock_qty - i.reserved_qty >= p_qty
     and extensions.st_dwithin(s.location, p_point, 25000)
     and (extensions.st_dwithin(s.location, p_point, s.service_radius_m)
          or exists (select 1 from public.shop_pincodes c where c.shop_id = s.id and c.pincode = p_pincode));
$$;
revoke all on function private.cheapest_part_price(extensions.geography, text, uuid, numeric) from public, anon, authenticated;

create function public.material_estimate(p_home_id uuid, p_items jsonb)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_home public.homes;
  v_rows jsonb;
begin
  select * into v_home from public.homes where id = p_home_id and owner_id = auth.uid();
  if not found then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  if p_items is null or jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items) not between 1 and 30 then
    raise exception using errcode = 'P0001', message = 'invalid_items';
  end if;

  with want as (
    select (e ->> 'service_id')::uuid as service_id, greatest((e ->> 'quantity')::int, 1) as quantity
      from jsonb_array_elements(p_items) e
  ), need as (
    select m.part_id, sum(m.quantity * w.quantity) as qty
      from want w join public.service_materials m on m.service_id = w.service_id
     group by m.part_id
  ), priced as (
    select p.id as part_id, p.name_en, p.name_hi, p.unit, n.qty,
           case when v_home.location is null then null
                else private.cheapest_part_price(v_home.location, v_home.pincode, p.id, n.qty) end as unit_price
      from need n join public.parts p on p.id = n.part_id and p.is_active and p.status = 'active'
  )
  select coalesce(jsonb_agg(jsonb_build_object(
           'part_id', part_id, 'name_en', name_en, 'name_hi', name_hi, 'unit', unit, 'qty', qty,
           'unit_price_paise', unit_price, 'total_paise', round(unit_price * qty)::int,
           'available', unit_price is not null) order by name_en), '[]'::jsonb)
    into v_rows from priced;

  return jsonb_build_object(
    'basis', 'estimated',
    'materials', v_rows,
    'estimated_paise', (select coalesce(sum((r ->> 'total_paise')::int), 0) from jsonb_array_elements(v_rows) r),
    'complete', not exists (select 1 from jsonb_array_elements(v_rows) r where not (r ->> 'available')::boolean));
exception when invalid_text_representation or invalid_parameter_value or not_null_violation then
  raise exception using errcode = 'P0001', message = 'invalid_items';
end;
$$;

create function public.pro_suggested_materials(p_job_id uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_case uuid;
begin
  select case_id into v_case from public.jobs where id = p_job_id and pro_id = auth.uid();
  if not found then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  return coalesce((
    select jsonb_agg(jsonb_build_object('part_id', p.id, 'name_en', p.name_en, 'name_hi', p.name_hi, 'unit', p.unit,
                                        'qty', x.qty) order by p.name_en)
      from (select m.part_id, sum(m.quantity * ci.quantity) as qty
              from public.case_items ci join public.service_materials m on m.service_id = ci.service_id
             where ci.case_id = v_case
             group by m.part_id) x
      join public.parts p on p.id = x.part_id and p.is_active and p.status = 'active'
     where not exists (select 1 from public.material_request_items i
                         join public.material_requests r on r.id = i.request_id
                        where r.case_id = v_case and i.part_id = x.part_id and i.status <> 'cancelled')), '[]'::jsonb);
end;
$$;

create function public.staff_service_materials()
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
begin
  if not private.is_staff() then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  return coalesce((select jsonb_agg(jsonb_build_object(
           'service_id', s.id, 'service_code', s.code, 'service_name', s.name_en,
           'part_id', p.id, 'part_name', p.name_en, 'unit', p.unit, 'quantity', m.quantity) order by s.name_en, p.name_en)
      from public.service_materials m
      join public.services s on s.id = m.service_id
      join public.parts p on p.id = m.part_id), '[]'::jsonb);
end;
$$;

-- Set the quantity a service needs of a part (null removes the pair).
create function public.staff_set_service_material(p_service_id uuid, p_part_id uuid, p_quantity numeric)
returns void
language plpgsql
security definer
set search_path = ''
as $$
begin
  if not private.is_staff() then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  if not exists (select 1 from public.services where id = p_service_id)
     or not exists (select 1 from public.parts where id = p_part_id and status = 'active') then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  if p_quantity is null then
    delete from public.service_materials where service_id = p_service_id and part_id = p_part_id;
    return;
  end if;
  if p_quantity <= 0 or p_quantity > 100 then
    raise exception using errcode = 'P0001', message = 'invalid_qty';
  end if;
  insert into public.service_materials (service_id, part_id, quantity) values (p_service_id, p_part_id, p_quantity)
  on conflict (service_id, part_id) do update set quantity = excluded.quantity;
end;
$$;

revoke all on function public.material_estimate(uuid, jsonb), public.pro_suggested_materials(uuid),
  public.staff_service_materials(), public.staff_set_service_material(uuid, uuid, numeric) from public, anon;
grant execute on function public.material_estimate(uuid, jsonb), public.pro_suggested_materials(uuid),
  public.staff_service_materials(), public.staff_set_service_material(uuid, uuid, numeric) to authenticated;

-- The spec's own example: the fan regulator service needs one fan regulator.
insert into public.service_materials (service_id, part_id, quantity)
select s.id, p.id, 1 from public.services s, public.parts p
 where s.code = 'el_fan_regulator' and p.code = 'el_p_fan_regulator'
on conflict do nothing;
