-- Slice 4 of the materials engine: an expert asks for materials on a booking, picks a shop, the shop
-- reserves and hands them over, both sides count the same quantity, the expert reports what he used
-- and returns the rest, the shop counts what comes back. Every step is a function, every move of an
-- item is checked by the transition guard from slice 1 and logged in material_events.
--
-- Nothing is charged here: the amount of each item is qty_consumed x issue_price_paise, and billing
-- reads it in the next slice. Disputes are raised by the system (counts that differ) and settled by staff.
--
-- Errors are raised as errcode P0001 with a short code: not_found, invalid_step, shop_closed, invalid_items,
-- invalid_qty, out_of_stock, approval_needed, count_mismatch.

-- A handover dispute can be settled by staff by issuing the agreed quantity.
insert into private.material_transitions (from_status, to_status) values ('disputed', 'issued');

-- ---------------------------------------------------------------------------
-- Private helpers
-- ---------------------------------------------------------------------------
create function private.mat_inv(p_inv uuid, p_stock numeric, p_reserved numeric, p_kind text, p_item uuid)
returns void
language plpgsql
security definer
set search_path = ''
as $$
begin
  perform set_config('app.inv_kind', p_kind, true);
  perform set_config('app.inv_item', p_item::text, true);
  update public.shop_inventory
     set stock_qty = stock_qty + p_stock, reserved_qty = reserved_qty + p_reserved
   where id = p_inv;
  perform set_config('app.inv_kind', '', true);
  perform set_config('app.inv_item', '', true);
exception when check_violation then
  raise exception using errcode = 'P0001', message = 'out_of_stock';
end;
$$;

-- The order's status follows its items.
create function private.mat_sync_order(p_order uuid)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_st text[];
  v_new text;
begin
  select array_agg(distinct status) into v_st from public.material_request_items where order_id = p_order;
  v_new := case
    when v_st is null then 'cancelled'
    when 'awaiting_shop' = any (v_st) then 'awaiting_shop'
    when 'reserved' = any (v_st) then 'confirmed'
    when 'ready' = any (v_st) then 'ready'
    when 'disputed' = any (v_st) then 'disputed'
    when v_st && array['issued', 'partially_consumed', 'return_requested', 'return_received'] then 'collected'
    when v_st && array['consumed', 'return_verified'] then 'closed'
    else 'cancelled'
  end;
  update public.procurement_orders
     set status = v_new,
         collected_at = case when v_new = 'collected' then coalesce(collected_at, now()) else collected_at end,
         closed_at = case when v_new in ('closed', 'cancelled') then coalesce(closed_at, now()) else closed_at end
   where id = p_order and status <> v_new;
end;
$$;

-- Give back whatever the shop had set aside, then send the item back to the expert's list
-- ('requested') or cancel it.
create function private.mat_release(p_item uuid, p_to text)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v public.material_request_items;
begin
  select * into v from public.material_request_items where id = p_item for update;
  if v.status in ('reserved', 'ready') and v.qty_confirmed > 0 then
    perform private.mat_inv(v.inventory_id, 0, -v.qty_confirmed, 'release', p_item);
  end if;
  if p_to = 'requested' then
    update public.material_request_items
       set status = 'requested', order_id = null, inventory_id = null, qty_confirmed = 0,
           qty_handed = null, qty_received = null, reserved_at = null
     where id = p_item;
  else
    update public.material_request_items set status = 'cancelled' where id = p_item;
  end if;
  if v.order_id is not null then
    perform private.mat_sync_order(v.order_id);
  end if;
end;
$$;

-- Reservations the expert never collected are given back after material_reserve_minutes.
create function private.mat_expire()
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  r record;
begin
  for r in
    select i.id from public.material_request_items i
      join public.procurement_orders o on o.id = i.order_id
     where i.status in ('reserved', 'ready') and o.reserve_until is not null and o.reserve_until < now()
       for update of i
  loop
    perform private.mat_release(r.id, 'requested');
  end loop;
end;
$$;

-- Take the stock out of the shop for an agreed quantity and fix the price at that moment.
create function private.mat_issue(p_item uuid, p_qty numeric)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v public.material_request_items;
  v_price integer;
begin
  select * into v from public.material_request_items where id = p_item for update;
  -- The price shown when the shop was chosen is the most the customer pays; a lower price today wins.
  select least(coalesce(v.est_unit_price_paise, price_paise), price_paise) into v_price
    from public.shop_inventory where id = v.inventory_id;
  perform private.mat_inv(v.inventory_id, -p_qty, -v.qty_confirmed, 'issue', p_item);
  update public.material_request_items
     set status = 'issued', qty_handed = p_qty, qty_received = p_qty, qty_issued = p_qty,
         issue_price_paise = v_price, issued_at = now()
   where id = p_item;
  perform private.mat_sync_order(v.order_id);
end;
$$;

-- Both sides have given a count: the same number issues the item, a different number is a dispute.
create function private.mat_try_issue(p_item uuid)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v public.material_request_items;
begin
  select * into v from public.material_request_items where id = p_item for update;
  if v.qty_handed is null or v.qty_received is null then
    return;
  end if;
  if v.qty_handed <> v.qty_received then
    update public.material_request_items set status = 'disputed' where id = p_item;
    insert into public.procurement_disputes (item_id, order_id, raised_by, raised_role, reason, detail)
    values (p_item, v.order_id, auth.uid(), 'system', 'count_mismatch',
            format('Shop handed %s, expert received %s', v.qty_handed, v.qty_received));
    perform private.mat_sync_order(v.order_id);
    return;
  end if;
  perform private.mat_issue(p_item, v.qty_handed);
end;
$$;

revoke all on function private.mat_inv(uuid, numeric, numeric, text, uuid), private.mat_sync_order(uuid),
  private.mat_release(uuid, text), private.mat_expire(), private.mat_issue(uuid, numeric), private.mat_try_issue(uuid)
  from public, anon, authenticated;

-- One item as the apps show it.
create function private.mat_items_json(p_request uuid, p_contact boolean)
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
      'reserve_until', o.reserve_until
    ) order by i.created_at, i.id), '[]'::jsonb)
  from public.material_request_items i
  join public.parts p on p.id = i.part_id
  left join public.procurement_orders o on o.id = i.order_id
  left join public.shops s on s.id = o.shop_id
  where i.request_id = p_request
$$;
revoke all on function private.mat_items_json(uuid, boolean) from public, anon, authenticated;

-- ---------------------------------------------------------------------------
-- Expert: ask for materials, choose the shop, report use, return the rest
-- ---------------------------------------------------------------------------
-- p_items: [{"part_id": "...", "qty": 2}, ...]. One request per booking: asking again adds to it.
-- Items added after the customer approved the list are marked extra and need the customer's approval.
create function public.pro_request_materials(p_job_id uuid, p_items jsonb, p_origin text default 'service')
returns uuid
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_job public.jobs;
  v_case public.cases;
  v_req public.material_requests;
  v_count integer;
begin
  select * into v_job from public.jobs where id = p_job_id;
  if not found or not private.is_on_case(v_job.case_id) then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  if v_job.status not in ('accepted', 'en_route', 'arrived', 'started', 'work_done') or p_origin not in ('service', 'quote') then
    raise exception using errcode = 'P0001', message = 'invalid_step';
  end if;
  select * into v_case from public.cases where id = v_job.case_id;
  if p_items is null or jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items) not between 1 and 30 then
    raise exception using errcode = 'P0001', message = 'invalid_items';
  end if;
  begin
    select count(distinct e ->> 'part_id') into v_count from jsonb_array_elements(p_items) e
     where (e ->> 'part_id')::uuid is not null and (e ->> 'qty')::numeric > 0 and (e ->> 'qty')::numeric <= 1000;
  exception when others then
    raise exception using errcode = 'P0001', message = 'invalid_items';
  end;
  if v_count <> jsonb_array_length(p_items)
     or exists (select 1 from jsonb_array_elements(p_items) e
                 where not exists (select 1 from public.parts p
                                    where p.id = (e ->> 'part_id')::uuid and p.status = 'active' and p.is_active)) then
    raise exception using errcode = 'P0001', message = 'invalid_items';
  end if;

  if exists (select 1 from public.job_payments where case_id = v_case.id) then
    raise exception using errcode = 'P0001', message = 'invalid_step';
  end if;
  insert into public.material_requests (case_id, job_id, origin, requested_by)
  values (v_case.id, v_job.id, p_origin, auth.uid())
  on conflict (case_id) do nothing;
  select * into v_req from public.material_requests where case_id = v_case.id for update;
  if v_req.status <> 'open' then
    raise exception using errcode = 'P0001', message = 'invalid_step';
  end if;
  if exists (select 1 from public.material_request_items i, jsonb_array_elements(p_items) e
              where i.request_id = v_req.id and i.part_id = (e ->> 'part_id')::uuid and i.status <> 'cancelled')
     or (select count(*) from public.material_request_items where request_id = v_req.id and status <> 'cancelled') + v_count > 50 then
    raise exception using errcode = 'P0001', message = 'invalid_items';
  end if;

  insert into public.material_request_items (request_id, part_id, qty_needed, est_unit_price_paise, extra)
  select v_req.id, (e ->> 'part_id')::uuid, (e ->> 'qty')::numeric,
         (select rc.price_paise from public.part_rate_card rc
           where rc.part_id = (e ->> 'part_id')::uuid and rc.city_tier = v_case.city_tier),
         v_req.approved_at is not null
    from jsonb_array_elements(p_items) e;
  return v_req.id;
end;
$$;

-- Send the waiting items to one shop. The shop must be active and stock each part. Any eligible shop
-- will do: no link between the expert and the shop is needed.
create function public.pro_choose_shop(p_request_id uuid, p_shop_id uuid, p_item_ids uuid[] default null)
returns uuid
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_req public.material_requests;
  v_order uuid;
  v_ids uuid[];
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
  -- a closed shop takes no new order (orders already confirmed are not affected: nothing else checks hours)
  if not private.shop_is_open(p_shop_id) then
    raise exception using errcode = 'P0001', message = 'shop_closed';
  end if;
  select array_agg(i.id) into v_ids from public.material_request_items i
   where i.request_id = p_request_id and i.status = 'requested' and (p_item_ids is null or i.id = any (p_item_ids));
  if v_ids is null or (p_item_ids is not null and cardinality(v_ids) <> cardinality(p_item_ids)) then
    raise exception using errcode = 'P0001', message = 'invalid_items';
  end if;

  select id into v_order from public.procurement_orders
   where request_id = p_request_id and shop_id = p_shop_id and status not in ('cancelled', 'closed');
  if v_order is null then
    insert into public.procurement_orders (request_id, shop_id, pro_id) values (p_request_id, p_shop_id, auth.uid())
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

-- The expert says how much he has used so far (it can only go up, and never above what he was given).
create function public.pro_report_use(p_item_id uuid, p_consumed numeric)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v public.material_request_items;
  v_case uuid;
begin
  select * into v from public.material_request_items where id = p_item_id for update;
  if not found then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  select case_id into v_case from public.material_requests where id = v.request_id;
  if not private.is_on_case(v_case) then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  if v.status not in ('issued', 'partially_consumed') then
    raise exception using errcode = 'P0001', message = 'invalid_step';
  end if;
  if p_consumed is null or p_consumed <= v.qty_consumed or p_consumed > v.qty_issued then
    raise exception using errcode = 'P0001', message = 'invalid_qty';
  end if;
  update public.material_request_items
     set qty_consumed = p_consumed,
         status = case when p_consumed = v.qty_issued then 'consumed' else 'partially_consumed' end
   where id = p_item_id;
  perform private.mat_sync_order(v.order_id);
end;
$$;

-- The expert brings back everything he did not use.
create function public.pro_return_items(p_item_id uuid)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v public.material_request_items;
begin
  select i.* into v from public.material_request_items i
    join public.procurement_orders o on o.id = i.order_id and o.pro_id = auth.uid()
   where i.id = p_item_id for update of i;
  if not found then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  if v.status not in ('issued', 'partially_consumed') or v.qty_issued - v.qty_consumed <= 0 then
    raise exception using errcode = 'P0001', message = 'invalid_step';
  end if;
  update public.material_request_items
     set status = 'return_requested', qty_return_sent = v.qty_issued - v.qty_consumed
   where id = p_item_id;
  perform private.mat_sync_order(v.order_id);
end;
$$;

-- The expert says what he received from the shop (compared with the shop's own count).
create function public.pro_receive_item(p_item_id uuid, p_qty numeric)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v public.material_request_items;
begin
  select i.* into v from public.material_request_items i
    join public.procurement_orders o on o.id = i.order_id and o.pro_id = auth.uid()
   where i.id = p_item_id for update of i;
  if not found then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  if v.status <> 'ready' then
    raise exception using errcode = 'P0001', message = 'invalid_step';
  end if;
  if p_qty is null or p_qty <= 0 or p_qty > v.qty_confirmed then
    raise exception using errcode = 'P0001', message = 'invalid_qty';
  end if;
  update public.material_request_items set qty_received = p_qty where id = p_item_id;
  perform private.mat_try_issue(p_item_id);
end;
$$;

-- The expert drops an item (before it is handed over).
create function public.pro_cancel_item(p_item_id uuid)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v public.material_request_items;
  v_case uuid;
begin
  select * into v from public.material_request_items where id = p_item_id for update;
  if not found then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  select case_id into v_case from public.material_requests where id = v.request_id;
  if not private.is_on_case(v_case) then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  if v.status not in ('requested', 'awaiting_shop', 'reserved', 'ready') then
    raise exception using errcode = 'P0001', message = 'invalid_step';
  end if;
  perform private.mat_release(p_item_id, 'cancelled');
end;
$$;

-- ---------------------------------------------------------------------------
-- Shop: confirm and reserve, hand over, take returns
-- ---------------------------------------------------------------------------
create function private.mat_shop_item(p_item uuid)
returns public.material_request_items
language plpgsql
security definer
set search_path = ''
as $$
declare
  v public.material_request_items;
begin
  select i.* into v from public.material_request_items i
    join public.procurement_orders o on o.id = i.order_id
   where i.id = p_item and private.is_shop_member(o.shop_id) for update of i;
  if not found then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  return v;
end;
$$;
revoke all on function private.mat_shop_item(uuid) from public, anon, authenticated;

-- The shop says how many it can supply and sets them aside for material_reserve_minutes.
create function public.shop_confirm_item(p_item_id uuid, p_qty numeric)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v public.material_request_items;
  v_free numeric;
begin
  perform private.mat_expire();
  v := private.mat_shop_item(p_item_id);
  if v.status <> 'awaiting_shop' then
    raise exception using errcode = 'P0001', message = 'invalid_step';
  end if;
  if v.extra and v.approved_qty is null then
    raise exception using errcode = 'P0001', message = 'approval_needed';
  end if;
  if p_qty is null or p_qty <= 0 or p_qty > coalesce(v.approved_qty, v.qty_needed) then
    raise exception using errcode = 'P0001', message = 'invalid_qty';
  end if;
  select stock_qty - reserved_qty into v_free from public.shop_inventory where id = v.inventory_id for update;
  if v_free < p_qty then
    raise exception using errcode = 'P0001', message = 'out_of_stock';
  end if;
  perform private.mat_inv(v.inventory_id, 0, p_qty, 'reserve', p_item_id);
  update public.material_request_items set status = 'reserved', qty_confirmed = p_qty, reserved_at = now() where id = p_item_id;
  update public.procurement_orders
     set reserve_until = greatest(coalesce(reserve_until, now()),
           now() + make_interval(mins => (select value::int from private.settings where key = 'material_reserve_minutes')))
   where id = v.order_id;
  perform private.mat_sync_order(v.order_id);
end;
$$;

-- The shop cannot supply it (or no longer can): it goes back to the expert to choose another shop.
create function public.shop_decline_item(p_item_id uuid)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v public.material_request_items;
begin
  v := private.mat_shop_item(p_item_id);
  if v.status not in ('awaiting_shop', 'reserved', 'ready') then
    raise exception using errcode = 'P0001', message = 'invalid_step';
  end if;
  perform private.mat_release(p_item_id, 'requested');
end;
$$;

-- Everything reserved is packed and waiting for the expert.
create function public.shop_mark_ready(p_order_id uuid)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_shop uuid;
  v_n integer;
begin
  select shop_id into v_shop from public.procurement_orders where id = p_order_id;
  if v_shop is null or not private.is_shop_member(v_shop) then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  update public.material_request_items set status = 'ready' where order_id = p_order_id and status = 'reserved';
  get diagnostics v_n = row_count;
  if v_n = 0 then
    raise exception using errcode = 'P0001', message = 'invalid_step';
  end if;
  perform private.mat_sync_order(p_order_id);
end;
$$;

-- The shop says how many it handed over (compared with the expert's own count).
create function public.shop_hand_over(p_item_id uuid, p_qty numeric)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v public.material_request_items;
begin
  v := private.mat_shop_item(p_item_id);
  if v.status <> 'ready' then
    raise exception using errcode = 'P0001', message = 'invalid_step';
  end if;
  if p_qty is null or p_qty <= 0 or p_qty > v.qty_confirmed then
    raise exception using errcode = 'P0001', message = 'invalid_qty';
  end if;
  update public.material_request_items set qty_handed = p_qty where id = p_item_id;
  perform private.mat_try_issue(p_item_id);
end;
$$;

-- The shop counts what the expert brought back. A full, undamaged return puts it back in stock;
-- anything else is a dispute for staff.
create function public.shop_receive_return(p_item_id uuid, p_qty numeric, p_ok boolean default true)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v public.material_request_items;
begin
  v := private.mat_shop_item(p_item_id);
  if v.status <> 'return_requested' then
    raise exception using errcode = 'P0001', message = 'invalid_step';
  end if;
  if p_qty is null or p_qty < 0 or p_qty > v.qty_return_sent or p_ok is null then
    raise exception using errcode = 'P0001', message = 'invalid_qty';
  end if;
  update public.material_request_items set qty_return_received = p_qty, returned_at = now() where id = p_item_id;
  if p_qty = v.qty_return_sent and p_ok then
    perform private.mat_inv(v.inventory_id, p_qty, 0, 'return_in', p_item_id);
    update public.material_request_items set status = 'return_received' where id = p_item_id;
    update public.material_request_items set status = 'return_verified' where id = p_item_id;
  else
    update public.material_request_items set status = 'disputed' where id = p_item_id;
    insert into public.procurement_disputes (item_id, order_id, raised_by, raised_role, reason, detail)
    values (p_item_id, v.order_id, auth.uid(), 'shop', case when p_ok then 'return_mismatch' else 'damaged' end,
            format('Expert sent back %s, shop received %s%s', v.qty_return_sent, p_qty, case when p_ok then '' else ' (damaged)' end));
  end if;
  perform private.mat_sync_order(v.order_id);
end;
$$;

-- The shop can read the history of the items sent to it.
create policy "Shop members read events of their orders" on public.material_events for select to authenticated
  using (exists (select 1 from public.procurement_orders o where o.id = order_id and (select private.is_shop_member(o.shop_id))));

-- ---------------------------------------------------------------------------
-- Reading
-- ---------------------------------------------------------------------------
-- The booking's materials for the customer, the expert and staff. Only what was used is billable;
-- the shop's contact is hidden from the customer.
create function public.case_materials(p_case_id uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_req public.material_requests;
  v_pro boolean := private.is_on_case(p_case_id);
  v_staff boolean := private.is_staff();
begin
  if not (v_pro or v_staff or exists (select 1 from public.cases c where c.id = p_case_id and c.customer_id = auth.uid())) then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  select * into v_req from public.material_requests where case_id = p_case_id;
  if not found then
    return null;
  end if;
  return jsonb_build_object(
    'request_id', v_req.id, 'status', v_req.status, 'origin', v_req.origin, 'approved_at', v_req.approved_at,
    'billable_paise', coalesce((select sum(round(i.qty_consumed * i.issue_price_paise))
                                  from public.material_request_items i
                                 where i.request_id = v_req.id and i.issue_price_paise is not null), 0)::bigint,
    'items', private.mat_items_json(v_req.id, v_pro or v_staff));
end;
$$;

-- Orders sent to a shop, newest first; p_open = false lists the finished ones.
create function public.shop_orders(p_shop_id uuid, p_open boolean default true)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
begin
  if not private.is_shop_member(p_shop_id) then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  return coalesce((
    select jsonb_agg(jsonb_build_object(
             'order_id', o.id, 'status', o.status, 'created_at', o.created_at, 'reserve_until', o.reserve_until,
             'pro_name', pr.full_name,
             'items', (select coalesce(jsonb_agg(jsonb_build_object(
                         'id', i.id, 'name_en', p.name_en, 'name_hi', p.name_hi, 'unit', p.unit, 'status', i.status,
                         'qty_needed', i.qty_needed, 'qty_confirmed', i.qty_confirmed, 'qty_handed', i.qty_handed,
                         'qty_issued', i.qty_issued, 'qty_consumed', i.qty_consumed,
                         'qty_return_sent', i.qty_return_sent, 'qty_return_received', i.qty_return_received,
                         'unit_price_paise', coalesce(i.issue_price_paise, i.est_unit_price_paise),
                         'extra', i.extra, 'approval_needed', i.extra and i.approved_qty is null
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

-- ---------------------------------------------------------------------------
-- Staff: disputes
-- ---------------------------------------------------------------------------
create function public.staff_disputes(p_status text default 'open')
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
             'id', d.id, 'item_id', d.item_id, 'reason', d.reason, 'detail', d.detail, 'raised_role', d.raised_role,
             'status', d.status, 'resolution', d.resolution, 'created_at', d.created_at,
             'part_name', p.name_en, 'shop_name', s.name, 'pro_name', pr.full_name,
             'qty_confirmed', i.qty_confirmed, 'qty_handed', i.qty_handed, 'qty_received', i.qty_received,
             'qty_issued', i.qty_issued, 'qty_return_sent', i.qty_return_sent, 'qty_return_received', i.qty_return_received
           ) order by d.created_at)
      from public.procurement_disputes d
      join public.material_request_items i on i.id = d.item_id
      join public.parts p on p.id = i.part_id
      join public.procurement_orders o on o.id = d.order_id
      join public.shops s on s.id = o.shop_id
      join public.pros pr on pr.id = o.pro_id
     where p_status is null or d.status = p_status), '[]'::jsonb);
end;
$$;

-- Settle a dispute. A handover that nobody agreed on is either issued at an agreed quantity or cancelled;
-- a return that did not match is closed at the quantity that actually came back (it goes back into stock).
create function public.staff_resolve_dispute(p_dispute_id uuid, p_action text, p_qty numeric default null, p_note text default null)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  d public.procurement_disputes;
  v public.material_request_items;
  v_note text := nullif(btrim(coalesce(p_note, '')), '');
begin
  if not private.is_staff() then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  select * into d from public.procurement_disputes where id = p_dispute_id and status = 'open' for update;
  if not found or v_note is null or char_length(v_note) > 500 then
    raise exception using errcode = 'P0001', message = 'invalid_step';
  end if;
  select * into v from public.material_request_items where id = d.item_id for update;
  if v.status <> 'disputed' then
    raise exception using errcode = 'P0001', message = 'invalid_step';
  end if;

  if p_action = 'issue' and v.qty_issued = 0 then
    if p_qty is null or p_qty <= 0 or p_qty > v.qty_confirmed then
      raise exception using errcode = 'P0001', message = 'invalid_qty';
    end if;
    update public.material_request_items set qty_handed = p_qty, qty_received = p_qty where id = v.id;
    perform private.mat_issue(v.id, p_qty);
  elsif p_action = 'cancel' and v.qty_issued = 0 then
    -- the guard allows disputed -> cancelled; the reservation is given back first
    perform private.mat_inv(v.inventory_id, 0, -v.qty_confirmed, 'release', v.id);
    update public.material_request_items set status = 'cancelled' where id = v.id;
    perform private.mat_sync_order(v.order_id);
  elsif p_action = 'close_return' and v.qty_return_sent > 0 then
    if p_qty is null or p_qty < 0 or p_qty > v.qty_return_sent then
      raise exception using errcode = 'P0001', message = 'invalid_qty';
    end if;
    if p_qty > 0 then
      perform private.mat_inv(v.inventory_id, p_qty, 0, 'return_in', v.id);
    end if;
    update public.material_request_items set qty_return_received = p_qty, status = 'return_verified' where id = v.id;
    perform private.mat_sync_order(v.order_id);
  else
    raise exception using errcode = 'P0001', message = 'invalid_step';
  end if;

  update public.procurement_disputes
     set status = 'resolved', resolution = v_note, resolved_by = auth.uid(), resolved_at = now()
   where id = d.id;
end;
$$;

-- Staff (or a scheduled job later): give back reservations that were never collected.
create function public.staff_release_expired_reservations()
returns void
language plpgsql
security definer
set search_path = ''
as $$
begin
  if not private.is_staff() then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  perform private.mat_expire();
end;
$$;

revoke all on function
  public.pro_request_materials(uuid, jsonb, text), public.pro_choose_shop(uuid, uuid, uuid[]),
  public.pro_report_use(uuid, numeric), public.pro_return_items(uuid), public.pro_receive_item(uuid, numeric),
  public.pro_cancel_item(uuid), public.shop_confirm_item(uuid, numeric), public.shop_decline_item(uuid),
  public.shop_mark_ready(uuid), public.shop_hand_over(uuid, numeric), public.shop_receive_return(uuid, numeric, boolean),
  public.case_materials(uuid), public.shop_orders(uuid, boolean), public.staff_disputes(text),
  public.staff_resolve_dispute(uuid, text, numeric, text), public.staff_release_expired_reservations()
  from public, anon;
grant execute on function
  public.pro_request_materials(uuid, jsonb, text), public.pro_choose_shop(uuid, uuid, uuid[]),
  public.pro_report_use(uuid, numeric), public.pro_return_items(uuid), public.pro_receive_item(uuid, numeric),
  public.pro_cancel_item(uuid), public.shop_confirm_item(uuid, numeric), public.shop_decline_item(uuid),
  public.shop_mark_ready(uuid), public.shop_hand_over(uuid, numeric), public.shop_receive_return(uuid, numeric, boolean),
  public.case_materials(uuid), public.shop_orders(uuid, boolean), public.staff_disputes(text),
  public.staff_resolve_dispute(uuid, text, numeric, text), public.staff_release_expired_reservations()
  to authenticated;
