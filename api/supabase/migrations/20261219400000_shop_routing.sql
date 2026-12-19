-- Shop routing: the server decides which shops may take a request, a shop that does not answer loses it, and an
-- expert buying from a shop he belongs to is allowed only when no other shop could supply the items.
--
-- Changes (the material tables and statuses are unchanged; everything here is additive or create-or-replace):
--   * private.shop_serves_case: active material shop that serves the booking's address (distance and pincode
--     rules of shops_for_materials). pro_choose_shop now enforces it, so discovery filters are no longer the
--     only line of defence.
--   * material_shop_response_minutes (private.settings): how long a shop has to confirm or decline. 0 turns
--     the timeout off. After it, the item goes back to the expert and the shop is not offered that item again.
--   * A shop that declines an item is excluded from it as well (material_request_items.excluded_shops).
--   * Self-dealing: choosing a shop you are a member of is refused (own_shop_not_allowed) while another
--     eligible, open shop near the job can supply every selected item. When it is allowed the order is flagged
--     own_shop; the customer, the shop and staff can see that (case_materials, staff_own_shop_orders).
--
-- New error codes: shop_not_eligible, own_shop_not_allowed.

insert into private.settings (key, value) values
  ('material_shop_response_minutes', '10')    -- how long a shop has to answer a request; 0 = no timeout
on conflict (key) do nothing;

alter table public.material_request_items
  add column routed_at timestamptz,
  add column excluded_shops uuid[] not null default '{}';
alter table public.procurement_orders
  add column own_shop boolean not null default false;

-- Existing items already waiting get a start time, so the timeout applies to them too.
update public.material_request_items set routed_at = coalesce(routed_at, now()) where status = 'awaiting_shop';

-- ---------------------------------------------------------------------------
-- Eligibility helpers
-- ---------------------------------------------------------------------------
create function private.shop_serves_case(p_shop uuid, p_case uuid) returns boolean
language sql stable security definer set search_path = ''
as $$
  select exists (
    select 1
      from public.shops s
      join public.cases c on c.id = p_case
      join public.homes h on h.id = c.home_id
     where s.id = p_shop and s.status = 'active' and 'parts' = any (s.abilities)
       and (
         (h.location is not null and s.location is not null
          and extensions.st_dwithin(s.location, h.location, 25000)
          and (extensions.st_dwithin(s.location, h.location, s.service_radius_m)
               or exists (select 1 from public.shop_pincodes sp where sp.shop_id = s.id and sp.pincode = h.pincode)))
         or ((h.location is null or s.location is null)
             and (s.pincode = h.pincode
                  or exists (select 1 from public.shop_pincodes sp where sp.shop_id = s.id and sp.pincode = h.pincode)))
       )
  )
$$;
revoke all on function private.shop_serves_case(uuid, uuid) from public, anon, authenticated;

-- Does the shop have every one of these items in stock (unreserved), at its listed availability?
create function private.mat_shop_covers(p_shop uuid, p_items uuid[]) returns boolean
language sql stable security definer set search_path = ''
as $$
  select not exists (
    select 1 from public.material_request_items i
      left join public.shop_inventory inv on inv.shop_id = p_shop and inv.part_id = i.part_id
                                         and inv.deleted_at is null and inv.is_available
     where i.id = any (p_items) and (inv.id is null or inv.stock_qty - inv.reserved_qty < i.qty_needed))
$$;
revoke all on function private.mat_shop_covers(uuid, uuid[]) from public, anon, authenticated;

-- ---------------------------------------------------------------------------
-- pro_choose_shop: same behaviour as before, plus the server-side rules
-- ---------------------------------------------------------------------------
create or replace function public.pro_choose_shop(p_request_id uuid, p_shop_id uuid, p_item_ids uuid[] default null)
returns uuid
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_req public.material_requests;
  v_order uuid;
  v_ids uuid[];
  v_own boolean;
  v_tol integer := (select value::integer from private.settings where key = 'material_price_tolerance_bps');
  r record;
begin
  perform private.mat_expire();
  select * into v_req from public.material_requests where id = p_request_id for update;
  if not found or not private.is_on_case(v_req.case_id) then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  if v_req.status <> 'open' or not exists (select 1 from public.shops where id = p_shop_id and status = 'active') then
    raise exception using errcode = 'P0001', message = 'invalid_step';
  end if;
  -- Only a material shop that serves this address may be chosen.
  if not private.shop_serves_case(p_shop_id, v_req.case_id) then
    raise exception using errcode = 'P0001', message = 'shop_not_eligible';
  end if;
  -- a closed shop takes no new order (orders already confirmed are not affected: nothing else checks hours)
  if not private.shop_is_open(p_shop_id) then
    raise exception using errcode = 'P0001', message = 'shop_closed';
  end if;
  select array_agg(i.id) into v_ids from public.material_request_items i
   where i.request_id = p_request_id and i.status = 'requested' and (p_item_ids is null or i.id = any (p_item_ids));
  if v_ids is null or (p_item_ids is not null and cardinality(v_ids) <> cardinality(p_item_ids)) then
    raise exception using errcode = 'P0001', message = 'invalid_items';
  end if;
  -- A shop that declined or let an item time out is not given that item again.
  if exists (select 1 from public.material_request_items i where i.id = any (v_ids) and p_shop_id = any (i.excluded_shops)) then
    raise exception using errcode = 'P0001', message = 'shop_not_eligible';
  end if;

  -- Self-dealing: a shop the expert belongs to is only for when nobody else near the job can supply the items.
  v_own := exists (select 1 from public.shop_members m
                    where m.shop_id = p_shop_id and m.user_id = auth.uid() and m.status = 'active');
  if v_own and exists (
       select 1 from public.shops s2
        where s2.id <> p_shop_id
          and private.shop_serves_case(s2.id, v_req.case_id)
          and private.shop_is_open(s2.id)
          and not exists (select 1 from public.shop_members m2
                           where m2.shop_id = s2.id and m2.user_id = auth.uid() and m2.status = 'active')
          and not exists (select 1 from public.material_request_items x where x.id = any (v_ids) and s2.id = any (x.excluded_shops))
          and private.mat_shop_covers(s2.id, v_ids)) then
    raise exception using errcode = 'P0001', message = 'own_shop_not_allowed';
  end if;

  select id into v_order from public.procurement_orders
   where request_id = p_request_id and shop_id = p_shop_id and status not in ('cancelled', 'closed');
  if v_order is null then
    insert into public.procurement_orders (request_id, shop_id, pro_id, own_shop) values (p_request_id, p_shop_id, auth.uid(), v_own)
    returning id into v_order;
  end if;

  for r in
    select i.id as item_id, i.qty_needed, inv.id as inv_id, inv.price_paise, inv.stock_qty - inv.reserved_qty as free_qty
      from public.material_request_items i
      left join public.shop_inventory inv on inv.shop_id = p_shop_id and inv.part_id = i.part_id
                                         and inv.deleted_at is null and inv.is_available
     where i.id = any (v_ids)
  loop
    if r.inv_id is null or r.free_qty < r.qty_needed then
      raise exception using errcode = 'P0001', message = 'out_of_stock';
    end if;
    -- The shop's price is fixed here (the customer sees it). If the customer had approved a lower price and
    -- this one is above the tolerance, the item needs his approval again before the shop can reserve it.
    update public.material_request_items
       set status = 'awaiting_shop', order_id = v_order, inventory_id = r.inv_id, est_unit_price_paise = r.price_paise,
           routed_at = now(),
           approved_qty = case when approved_unit_price_paise is not null
                                and r.price_paise > approved_unit_price_paise * (10000 + v_tol) / 10000.0 then null else approved_qty end,
           extra = extra or (approved_unit_price_paise is not null
                             and r.price_paise > approved_unit_price_paise * (10000 + v_tol) / 10000.0),
           approved_unit_price_paise = case when approved_unit_price_paise is not null
                                and r.price_paise > approved_unit_price_paise * (10000 + v_tol) / 10000.0 then null else approved_unit_price_paise end
     where id = r.item_id;
  end loop;
  perform private.mat_sync_order(v_order);
  return v_order;
end;
$$;

-- ---------------------------------------------------------------------------
-- A shop that does not answer loses the item; a shop that declines is not offered it again
-- ---------------------------------------------------------------------------
create or replace function private.mat_expire()
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  r record;
  v_mins integer := coalesce((select value::integer from private.settings where key = 'material_shop_response_minutes'), 0);
begin
  for r in
    select i.id from public.material_request_items i
      join public.procurement_orders o on o.id = i.order_id
     where i.status in ('reserved', 'ready') and o.reserve_until is not null and o.reserve_until < now()
       for update of i
  loop
    perform private.mat_release(r.id, 'requested');
  end loop;

  if v_mins > 0 then
    for r in
      select i.id, o.shop_id from public.material_request_items i
        join public.procurement_orders o on o.id = i.order_id
       where i.status = 'awaiting_shop' and i.routed_at is not null
         and i.routed_at < now() - make_interval(mins => v_mins)
         for update of i
    loop
      update public.material_request_items
         set excluded_shops = array_append(excluded_shops, r.shop_id)
       where id = r.id and not (r.shop_id = any (excluded_shops));
      perform set_config('fixzeo.reason', 'timeout', true);
      perform private.mat_release(r.id, 'requested');
      perform set_config('fixzeo.reason', '', true);
    end loop;
  end if;
end;
$$;

create or replace function public.shop_decline_item(p_item_id uuid)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v public.material_request_items;
  v_shop uuid;
begin
  v := private.mat_shop_item(p_item_id);
  if v.status not in ('awaiting_shop', 'reserved', 'ready') then
    raise exception using errcode = 'P0001', message = 'invalid_step';
  end if;
  select shop_id into v_shop from public.procurement_orders where id = v.order_id;
  update public.material_request_items
     set excluded_shops = array_append(excluded_shops, v_shop)
   where id = p_item_id and not (v_shop = any (excluded_shops));
  perform private.mat_release(p_item_id, 'requested');
end;
$$;

-- ---------------------------------------------------------------------------
-- What the apps see: who is waiting on whom, by when, and whether the shop is the expert's own
-- ---------------------------------------------------------------------------
create or replace function private.mat_items_json(p_request uuid, p_contact boolean)
returns jsonb
language sql
stable
security definer
set search_path = ''
as $$
  select coalesce(jsonb_agg(jsonb_build_object(
      'id', i.id, 'part_id', i.part_id, 'name_en', p.name_en, 'name_hi', p.name_hi, 'unit', p.unit,
      'status', i.status, 'extra', i.extra,
      'qty_needed', i.qty_needed, 'qty_confirmed', i.qty_confirmed, 'qty_handed', i.qty_handed,
      'qty_received', i.qty_received, 'qty_issued', i.qty_issued, 'qty_consumed', i.qty_consumed,
      'qty_return_sent', i.qty_return_sent, 'qty_return_received', i.qty_return_received,
      'est_unit_price_paise', i.est_unit_price_paise, 'issue_price_paise', i.issue_price_paise,
      'approved_unit_price_paise', i.approved_unit_price_paise, 'approved_qty', i.approved_qty,
      'approval_needed', i.extra and i.approved_qty is null and i.status in ('requested', 'awaiting_shop'),
      'order_id', i.order_id, 'shop_id', o.shop_id, 'shop_name', s.name,
      'shop_address', case when p_contact then s.address end, 'shop_phone', case when p_contact then s.phone end,
      'reserve_until', o.reserve_until,
      'own_shop', coalesce(o.own_shop, false),
      'respond_by', case when i.status = 'awaiting_shop' and i.routed_at is not null
                         then i.routed_at + make_interval(mins => coalesce((select value::integer from private.settings
                                                                             where key = 'material_shop_response_minutes'), 0)) end,
      'shop_declined', cardinality(i.excluded_shops) > 0,
      'excluded_shop_ids', case when p_contact then to_jsonb(i.excluded_shops) end
    ) order by i.created_at, i.id), '[]'::jsonb)
  from public.material_request_items i
  join public.parts p on p.id = i.part_id
  left join public.procurement_orders o on o.id = i.order_id
  left join public.shops s on s.id = o.shop_id
  where i.request_id = p_request
$$;
revoke all on function private.mat_items_json(uuid, boolean) from public, anon, authenticated;

-- Staff: every order where the expert bought from a shop he belongs to.
create function public.staff_own_shop_orders(p_limit integer default 100)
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
  return coalesce((
    select jsonb_agg(jsonb_build_object(
             'order_id', o.id, 'status', o.status, 'created_at', o.created_at, 'case_id', r.case_id,
             'shop_id', o.shop_id, 'shop_name', s.name, 'pro_id', o.pro_id, 'pro_name', pr.full_name,
             'items', (select count(*) from public.material_request_items i where i.order_id = o.id)
           ) order by o.created_at desc)
      from (select * from public.procurement_orders where own_shop order by created_at desc
             limit least(greatest(coalesce(p_limit, 100), 1), 500)) o
      join public.material_requests r on r.id = o.request_id
      join public.shops s on s.id = o.shop_id
      join public.pros pr on pr.id = o.pro_id), '[]'::jsonb);
end;
$$;
revoke all on function public.staff_own_shop_orders(integer) from public, anon;
grant execute on function public.staff_own_shop_orders(integer) to authenticated;

-- The shop's order list also shows by when each waiting item must be answered, and whether the expert is a
-- member of the shop.
create or replace function public.shop_orders(p_shop_id uuid, p_open boolean default true)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_mins integer := coalesce((select value::integer from private.settings where key = 'material_shop_response_minutes'), 0);
begin
  if not private.is_shop_member(p_shop_id) then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  return coalesce((
    select jsonb_agg(jsonb_build_object(
             'order_id', o.id, 'status', o.status, 'created_at', o.created_at, 'reserve_until', o.reserve_until,
             'pro_name', pr.full_name, 'own_shop', o.own_shop,
             'items', (select coalesce(jsonb_agg(jsonb_build_object(
                         'id', i.id, 'name_en', p.name_en, 'name_hi', p.name_hi, 'unit', p.unit, 'status', i.status,
                         'qty_needed', i.qty_needed, 'qty_confirmed', i.qty_confirmed, 'qty_handed', i.qty_handed,
                         'qty_issued', i.qty_issued, 'qty_consumed', i.qty_consumed,
                         'qty_return_sent', i.qty_return_sent, 'qty_return_received', i.qty_return_received,
                         'unit_price_paise', coalesce(i.issue_price_paise, i.est_unit_price_paise),
                         'extra', i.extra, 'approval_needed', i.extra and i.approved_qty is null,
                         'respond_by', case when i.status = 'awaiting_shop' and i.routed_at is not null and v_mins > 0
                                            then i.routed_at + make_interval(mins => v_mins) end
                       ) order by i.created_at, i.id), '[]'::jsonb)
                       from public.material_request_items i join public.parts p on p.id = i.part_id
                      where i.order_id = o.id)
           ) order by o.created_at desc)
      from (select * from public.procurement_orders o0
             where o0.shop_id = p_shop_id
               and (o0.status not in ('closed', 'cancelled')) = p_open
             order by o0.created_at desc limit 100) o
      join public.pros pr on pr.id = o.pro_id), '[]'::jsonb);
end;
$$;
