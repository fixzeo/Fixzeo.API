-- Direct Service v2.
--
--   * Direct Service (quick_fix) slots: today only (setting direct_slot_days_ahead, default 0) and only where
--     professionals realistically cover the slot (private.slot_capacity). A slot job is offered to professionals
--     shortly before its time (setting slot_dispatch_lead_minutes), not at the moment of booking.
--   * Direct Service never gets an extra day or another visit: refused in request_extension, in respond_extension
--     and by a trigger on jobs.visit_no.
--   * One material workflow for Direct Service: the expert lists the material, the system ranks eligible shops around
--     the customer's address, the CUSTOMER approves material, shop, price and fulfilment, and only then does the order
--     reach the shop and stock get reserved. A shop that declines or times out is replaced by the next best shop
--     (a new proposal the customer approves again).
--   * One bill: private.case_bill() is used by collect_cash() and by job_bill(), so the amount the expert is asked to
--     collect and the amount recorded are the same number. A part cannot be billed twice (quote part and shop material).
--   * Inspection (diagnose_and_fix) and appliance jobs keep their existing material and extension rules.
--
-- Local migration only. Nothing here has been applied to the hosted project.

-- ---------------------------------------------------------------------------
-- Settings (tunable by the business, never hardcoded)
-- ---------------------------------------------------------------------------
insert into private.settings (key, value) values
  ('direct_slot_days_ahead', '0'),               -- 0 = today only. 1 would add tomorrow.
  ('slot_dispatch_lead_minutes', '30'),          -- a Direct Service slot job is offered to experts this long before its time
  ('slot_coverage_required', 'true'),           -- true = a slot is offered and accepted only where experts realistically cover it
  ('slot_coverage_seen_hours', '12'),            -- an expert counts towards slot capacity if online now or seen within this many hours
  ('slot_coverage_radius_m', '10000'),           -- ... and, when their last position is known and recent, within this distance of the home
  ('material_delivery_enabled', 'false'),       -- Direct Service shop delivery: built, but off until the business decides the delivery charge
  ('material_penalty_paise_per_km', '2000')      -- shop ranking: each km from the home adds this much to a shop's effective cost (half for the expert's detour)
on conflict (key) do nothing;

-- ---------------------------------------------------------------------------
-- Columns: a shop proposal waits on the item until the customer approves it; an order remembers pickup or delivery
-- ---------------------------------------------------------------------------
alter table public.material_request_items
  add column proposed_shop_id uuid references public.shops (id),
  add column proposed_inventory_id uuid references public.shop_inventory (id),
  add column proposed_unit_price_paise integer check (proposed_unit_price_paise >= 0),
  add column proposed_fulfilment text check (proposed_fulfilment in ('pickup', 'delivery')),
  add column proposed_at timestamptz;

alter table public.procurement_orders
  add column fulfilment text not null default 'pickup' check (fulfilment in ('pickup', 'delivery'));

-- ---------------------------------------------------------------------------
-- Slots: realistic coverage, today only, offered close to the time
-- ---------------------------------------------------------------------------
-- How many more bookings a slot can take: experts who could realistically do it, minus bookings already waiting for it.
create function private.slot_capacity(p_home_id uuid, p_trade public.trade, p_slot timestamptz, p_customer uuid)
returns integer
language sql stable security definer set search_path = ''
as $$
  with h as (select hh.zone_id, hh.location from public.homes hh where hh.id = p_home_id),
  eligible as (
    select p.id
      from public.pros p, h
     where p.status = 'active'
       and p_trade = any (p.trades)
       and p.id is distinct from p_customer
       and (p.home_zone_id is null or p.home_zone_id = h.zone_id)
       and (p.is_online
            or p.last_seen_at > now() - make_interval(hours => coalesce((select value::integer from private.settings where key = 'slot_coverage_seen_hours'), 12)))
       and (h.location is null or p.last_location is null or p.last_location_at is null
            or p.last_location_at < now() - make_interval(hours => coalesce((select value::integer from private.settings where key = 'slot_coverage_seen_hours'), 12))
            or extensions.st_dwithin(p.last_location, h.location, coalesce((select value::integer from private.settings where key = 'slot_coverage_radius_m'), 10000)))
       and not exists (
         select 1 from public.jobs j join public.cases c on c.id = j.case_id
          where (j.pro_id = p.id
                 or exists (select 1 from public.job_partners jp where jp.job_id = j.id and jp.pro_id = p.id and jp.status = 'active'))
            and j.status in ('accepted', 'en_route', 'arrived', 'started')
            and coalesce(j.next_visit_start, case when c.requested_now then null else c.slot_start end) = p_slot)
  ),
  waiting as (
    select count(*) as n
      from public.jobs j
      join public.cases c on c.id = j.case_id
      join public.homes h2 on h2.id = c.home_id, h
     where j.status = 'requested' and c.trade = p_trade and not c.requested_now and c.slot_start = p_slot
       and h2.zone_id is not distinct from h.zone_id
  )
  select greatest((select count(*) from eligible) - (select n from waiting), 0)::integer;
$$;
revoke all on function private.slot_capacity(uuid, public.trade, timestamptz, uuid) from public, anon, authenticated;

create function private.check_direct_slot(p_slot timestamptz, p_home_id uuid, p_trade public.trade, p_customer uuid)
returns void
language plpgsql stable security definer set search_path = ''
as $$
begin
  if (p_slot at time zone 'Asia/Kolkata')::date
       > (now() at time zone 'Asia/Kolkata')::date + coalesce((select value::integer from private.settings where key = 'direct_slot_days_ahead'), 0) then
    raise exception using errcode = 'P0001', message = 'slot_unavailable';
  end if;
  if coalesce((select value from private.settings where key = 'slot_coverage_required'), 'true') <> 'false'
     and private.slot_capacity(p_home_id, p_trade, p_slot, p_customer) <= 0 then
    raise exception using errcode = 'P0001', message = 'slot_full';
  end if;
end;
$$;
revoke all on function private.check_direct_slot(timestamptz, uuid, public.trade, uuid) from public, anon, authenticated;

-- The slots a customer may pick for a Direct Service, each marked available only when an expert could realistically take it.
create function public.slot_availability(p_home_id uuid, p_trade public.trade)
returns jsonb
language plpgsql stable security definer set search_path = ''
as $$
declare
  v_days integer := coalesce((select value::integer from private.settings where key = 'direct_slot_days_ahead'), 0);
  v_today date := (now() at time zone 'Asia/Kolkata')::date;
  v_cover text := coalesce((select value from private.settings where key = 'slot_coverage_required'), 'true');
begin
  if auth.uid() is null then
    raise exception using errcode = '42501', message = 'not_signed_in';
  end if;
  if not exists (select 1 from public.homes where id = p_home_id and owner_id = auth.uid()) then
    raise exception using errcode = 'P0001', message = 'home_not_found';
  end if;
  return coalesce((
    select jsonb_agg(jsonb_build_object(
             'start', s.start_at, 'date', s.d, 'hour', s.h,
             'available', s.start_at >= now() + interval '90 minutes'
                          and (v_cover = 'false' or private.slot_capacity(p_home_id, p_trade, s.start_at, auth.uid()) > 0)
           ) order by s.start_at)
      from (select ((v_today + o.off) + make_interval(hours => hr.h)) at time zone 'Asia/Kolkata' as start_at,
                   (v_today + o.off) as d, hr.h
              from generate_series(0, v_days) o(off), unnest(array[8, 10, 12, 14, 16, 18]) hr(h)) s
  ), '[]'::jsonb);
end;
$$;
revoke all on function public.slot_availability(uuid, public.trade) from public, anon;
grant execute on function public.slot_availability(uuid, public.trade) to authenticated;

-- No second visit for a Direct Service, whatever calls get there.
create function private.jobs_direct_one_visit() returns trigger
language plpgsql security definer set search_path = ''
as $$
begin
  if new.visit_no > old.visit_no
     and exists (select 1 from public.cases c where c.id = new.case_id and c.job_type = 'quick_fix') then
    raise exception using errcode = 'P0001', message = 'not_allowed_for_quick_fix';
  end if;
  return new;
end;
$$;
revoke all on function private.jobs_direct_one_visit() from public, anon, authenticated;
create trigger jobs_direct_one_visit before update of visit_no on public.jobs
  for each row execute function private.jobs_direct_one_visit();

-- ---------------------------------------------------------------------------
-- Shops: one ranking engine for the expert's list, the customer's options and the automatic next-best proposal
-- ---------------------------------------------------------------------------
-- Anchor = the customer's address when a case is given (eligibility is then the same test the order itself uses).
-- sort: best (default: price, distance from the home and the expert's detour), nearest, cheapest. The "recommended"
-- flag always follows "best", whatever the list is sorted by, and never simply the cheapest shop.
create function private.shop_options(
  p_case uuid, p_anchor extensions.geography, p_pro extensions.geography, p_pincode text, p_items jsonb,
  p_sort text, p_include_closed boolean, p_limit integer, p_exclude uuid[]
) returns jsonb
language plpgsql stable security definer set search_path = ''
as $$
declare
  v_count integer;
  v_result jsonb;
  v_pen numeric := coalesce((select value::numeric from private.settings where key = 'material_penalty_paise_per_km'), 2000);
begin
  select count(distinct e ->> 'part_id') into v_count from jsonb_array_elements(p_items) e;

  with want as (
    select (e ->> 'part_id')::uuid as part_id, (e ->> 'qty')::numeric as qty from jsonb_array_elements(p_items) e
  ), near as (
    select s.id, s.name, s.address, s.pincode, s.phone, s.delivers,
           round(extensions.st_distance(s.location, p_anchor))::integer as distance_m,
           case when p_pro is not null then round(extensions.st_distance(s.location, p_pro))::integer end as distance_pro_m,
           case when (st.j ->> 'scheduled')::boolean then (st.j ->> 'open')::boolean end as open_now,
           (st.j ->> 'closes_at') as closes_at, (st.j ->> 'next_open') as next_open, (st.j ->> 'reason') as closed_reason
      from public.shops s
      cross join lateral (select private.shop_status(s.id) as j) st
     where s.status = 'active' and 'parts' = any (s.abilities)
       and not (s.id = any (coalesce(p_exclude, '{}'::uuid[])))
       and (p_include_closed or coalesce((st.j ->> 'open')::boolean, true))
       and (case when p_case is not null
                 then private.shop_serves_case(s.id, p_case)
                 else extensions.st_dwithin(s.location, p_anchor, 25000)
                      and (extensions.st_dwithin(s.location, p_anchor, s.service_radius_m)
                           or (p_pincode is not null and exists (select 1 from public.shop_pincodes c where c.shop_id = s.id and c.pincode = p_pincode)))
            end)
  ), lines as (
    select n.id as shop_id, w.part_id, w.qty, i.price_paise,
           greatest(coalesce(i.stock_qty - i.reserved_qty, 0), 0) as available_qty,
           coalesce(i.stock_qty - i.reserved_qty >= w.qty, false) as enough
      from near n cross join want w
      left join public.shop_inventory i
        on i.shop_id = n.id and i.part_id = w.part_id and i.deleted_at is null and i.is_available
  ), summed as (
    select shop_id,
           jsonb_agg(jsonb_build_object('part_id', part_id, 'qty', qty, 'price_paise', price_paise,
                       'available_qty', available_qty, 'enough', enough) order by part_id) as lines,
           count(*) filter (where enough) as covered,
           coalesce(sum(round(price_paise * qty)) filter (where enough), 0)::bigint as total_paise
      from lines group by shop_id
  ), ranked as (
    select n.*, m.lines, m.covered, m.total_paise, (m.covered = v_count) as all_covered,
           (m.total_paise::numeric + v_pen * (n.distance_m / 1000.0)
              + v_pen * 0.5 * (coalesce(n.distance_pro_m, n.distance_m) / 1000.0)) as cost_score
      from near n join summed m on m.shop_id = n.id
     where m.covered > 0
  ), ordered as (
    select r.*,
           row_number() over (order by coalesce(r.open_now, true) desc, r.all_covered desc, r.covered desc, r.cost_score, r.distance_m, r.id) as best_rn,
           row_number() over (order by coalesce(r.open_now, true) desc, r.all_covered desc,
                                       (case when p_sort in ('best', 'cheapest') then r.covered end) desc nulls last,
                                       (case when p_sort = 'cheapest' then r.total_paise::numeric when p_sort = 'best' then r.cost_score end) nulls last,
                                       r.distance_m, r.id) as show_rn
      from ranked r
  )
  select coalesce(jsonb_agg(jsonb_build_object(
           'shop_id', o.id, 'name', o.name, 'address', o.address, 'pincode', o.pincode, 'phone', o.phone,
           'delivers', o.delivers, 'distance_m', o.distance_m, 'distance_pro_m', o.distance_pro_m,
           'open_now', o.open_now, 'closes_at', o.closes_at, 'next_open', o.next_open, 'closed_reason', o.closed_reason,
           'all_covered', o.all_covered, 'covered', o.covered, 'total_paise', o.total_paise, 'lines', o.lines,
           'recommended', (o.best_rn = 1 and o.all_covered and coalesce(o.open_now, true)),
           'fulfilment_options', case when o.delivers and private.delivery_enabled() then jsonb_build_array('pickup', 'delivery') else jsonb_build_array('pickup') end
         ) order by o.show_rn), '[]'::jsonb)
    into v_result
    from ordered o
   where o.show_rn <= least(greatest(coalesce(p_limit, 10), 1), 30);
  return v_result;
end;
$$;
revoke all on function private.shop_options(uuid, extensions.geography, extensions.geography, text, jsonb, text, boolean, integer, uuid[]) from public, anon, authenticated;

-- The expert's shop list. Given the case, shops are found around the CUSTOMER'S address and eligibility is the same
-- test the order uses; the expert's own position only adds the detour to the ranking.
drop function public.shops_for_materials(double precision, double precision, jsonb, text, text, integer, boolean);
create function public.shops_for_materials(
  p_lat double precision, p_lng double precision, p_items jsonb, p_pincode text default null, p_sort text default 'nearest',
  p_limit integer default 10, p_include_closed boolean default false, p_case_id uuid default null
) returns jsonb
language plpgsql stable security definer set search_path = ''
as $$
declare
  v_count integer;
  v_pro extensions.geography;
  v_anchor extensions.geography;
  v_pincode text := p_pincode;
  v_home public.homes;
begin
  if not (private.is_staff() or exists (select 1 from public.pros where id = auth.uid() and status = 'active')) then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  if p_lat is null or p_lng is null or p_lat not between -90 and 90 or p_lng not between -180 and 180 then
    raise exception using errcode = 'P0001', message = 'invalid_location';
  end if;
  if p_items is null or jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items) not between 1 and 30 then
    raise exception using errcode = 'P0001', message = 'invalid_items';
  end if;
  begin
    select count(distinct e ->> 'part_id') into v_count from jsonb_array_elements(p_items) e
     where (e ->> 'part_id')::uuid is not null and (e ->> 'qty')::numeric > 0 and (e ->> 'qty')::numeric <= 1000;
  exception when others then
    raise exception using errcode = 'P0001', message = 'invalid_items';
  end;
  if v_count <> jsonb_array_length(p_items) then
    raise exception using errcode = 'P0001', message = 'invalid_items';
  end if;
  if p_sort is null or p_sort not in ('best', 'nearest', 'cheapest') then
    raise exception using errcode = 'P0001', message = 'invalid_items';
  end if;
  v_pro := extensions.st_setsrid(extensions.st_makepoint(p_lng, p_lat), 4326)::extensions.geography;
  v_anchor := v_pro;
  if p_case_id is not null then
    if not (private.is_on_case(p_case_id) or private.is_staff()) then
      raise exception using errcode = 'P0001', message = 'not_found';
    end if;
    select h.* into v_home from public.homes h join public.cases c on c.home_id = h.id where c.id = p_case_id;
    if v_home.location is not null then
      v_anchor := v_home.location;
    end if;
    v_pincode := coalesce(v_pincode, v_home.pincode);
  end if;
  return private.shop_options(p_case_id, v_anchor, v_pro, v_pincode, p_items, p_sort, p_include_closed, p_limit, null);
end;
$$;
revoke all on function public.shops_for_materials(double precision, double precision, jsonb, text, text, integer, boolean, uuid) from public, anon;
grant execute on function public.shops_for_materials(double precision, double precision, jsonb, text, text, integer, boolean, uuid) to authenticated;

create function private.delivery_enabled() returns boolean
language sql stable security definer set search_path = ''
as $$ select coalesce((select value from private.settings where key = 'material_delivery_enabled'), 'false') = 'true' $$;
revoke all on function private.delivery_enabled() from public, anon, authenticated;

-- A shop an expert may not pick: his own shop, while another open shop near the job can supply the items.
create function private.mat_own_shop_blocked(p_shop uuid, p_case uuid, p_ids uuid[], p_user uuid)
returns boolean
language sql stable security definer set search_path = ''
as $$
  select exists (select 1 from public.shop_members m where m.shop_id = p_shop and m.user_id = p_user and m.status = 'active')
     and exists (
       select 1 from public.shops s2
        where s2.id <> p_shop
          and private.shop_serves_case(s2.id, p_case)
          and private.shop_is_open(s2.id)
          and not exists (select 1 from public.shop_members m2 where m2.shop_id = s2.id and m2.user_id = p_user and m2.status = 'active')
          and not exists (select 1 from public.material_request_items x where x.id = any (p_ids) and s2.id = any (x.excluded_shops))
          and private.mat_shop_covers(s2.id, p_ids));
$$;
revoke all on function private.mat_own_shop_blocked(uuid, uuid, uuid[], uuid) from public, anon, authenticated;

-- ---------------------------------------------------------------------------
-- Direct Service materials: the expert PROPOSES a shop; nothing reaches the shop until the customer approves
-- ---------------------------------------------------------------------------
create function public.pro_propose_shop(p_request_id uuid, p_shop_id uuid, p_item_ids uuid[] default null, p_fulfilment text default 'pickup')
returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  v_req public.material_requests;
  v_case public.cases;
  v_ids uuid[];
  v_total bigint := 0;
  r record;
begin
  perform private.mat_expire();
  select * into v_req from public.material_requests where id = p_request_id for update;
  if not found or not private.is_on_case(v_req.case_id) then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  select * into v_case from public.cases where id = v_req.case_id;
  if v_case.job_type <> 'quick_fix' or v_req.status <> 'open'
     or not exists (select 1 from public.shops where id = p_shop_id and status = 'active') then
    raise exception using errcode = 'P0001', message = 'invalid_step';
  end if;
  if not private.shop_serves_case(p_shop_id, v_req.case_id) then
    raise exception using errcode = 'P0001', message = 'shop_not_eligible';
  end if;
  if not private.shop_is_open(p_shop_id) then
    raise exception using errcode = 'P0001', message = 'shop_closed';
  end if;
  if p_fulfilment is null or p_fulfilment not in ('pickup', 'delivery')
     or (p_fulfilment = 'delivery' and (not private.delivery_enabled() or not exists (select 1 from public.shops where id = p_shop_id and delivers))) then
    raise exception using errcode = 'P0001', message = 'invalid_items';
  end if;
  select array_agg(i.id) into v_ids from public.material_request_items i
   where i.request_id = p_request_id and i.status = 'requested' and (p_item_ids is null or i.id = any (p_item_ids));
  if v_ids is null or (p_item_ids is not null and cardinality(v_ids) <> cardinality(p_item_ids)) then
    raise exception using errcode = 'P0001', message = 'invalid_items';
  end if;
  if exists (select 1 from public.material_request_items i where i.id = any (v_ids) and p_shop_id = any (i.excluded_shops)) then
    raise exception using errcode = 'P0001', message = 'shop_not_eligible';
  end if;
  if private.mat_own_shop_blocked(p_shop_id, v_req.case_id, v_ids, auth.uid()) then
    raise exception using errcode = 'P0001', message = 'own_shop_not_allowed';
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
    update public.material_request_items
       set proposed_shop_id = p_shop_id, proposed_inventory_id = r.inv_id, proposed_unit_price_paise = r.price_paise,
           proposed_fulfilment = p_fulfilment, proposed_at = now()
     where id = r.item_id;
    v_total := v_total + round(r.price_paise * r.qty_needed)::bigint;
  end loop;
  return jsonb_build_object('shop_id', p_shop_id, 'items', cardinality(v_ids), 'total_paise', v_total, 'fulfilment', p_fulfilment);
end;
$$;
revoke all on function public.pro_propose_shop(uuid, uuid, uuid[], text) from public, anon;
grant execute on function public.pro_propose_shop(uuid, uuid, uuid[], text) to authenticated;

-- The shops the customer can switch to for what is waiting for his approval (no phone, no street address).
create function public.customer_material_options(p_case_id uuid)
returns jsonb
language plpgsql stable security definer set search_path = ''
as $$
declare
  v_case public.cases;
  v_home public.homes;
  v_items jsonb;
  v_exclude uuid[];
begin
  select * into v_case from public.cases where id = p_case_id and customer_id = auth.uid();
  if not found or v_case.job_type <> 'quick_fix' then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  select * into v_home from public.homes where id = v_case.home_id;
  select jsonb_agg(jsonb_build_object('part_id', i.part_id, 'qty', i.qty_needed)),
         coalesce((select array_agg(distinct x) from public.material_request_items i2
                     join public.material_requests r2 on r2.id = i2.request_id, unnest(i2.excluded_shops) x
                    where r2.case_id = p_case_id and i2.status = 'requested' and i2.proposed_shop_id is not null), '{}'::uuid[])
    into v_items, v_exclude
    from public.material_request_items i
    join public.material_requests r on r.id = i.request_id
   where r.case_id = p_case_id and i.status = 'requested' and i.proposed_shop_id is not null;
  if v_items is null then
    return '[]'::jsonb;
  end if;
  return coalesce((
    select jsonb_agg(e - 'phone' - 'address' order by ord)
      from jsonb_array_elements(private.shop_options(p_case_id, v_home.location, null, v_home.pincode, v_items, 'best', false, 10, v_exclude))
           with ordinality as t(e, ord)
  ), '[]'::jsonb);
end;
$$;
revoke all on function public.customer_material_options(uuid) from public, anon;
grant execute on function public.customer_material_options(uuid) to authenticated;

-- The customer approves what is waiting (optionally switching shop or choosing delivery). Only now does the order reach
-- the shop. p_expected_paise guards against a price that moved since the customer looked.
create function public.customer_approve_materials(
  p_case_id uuid, p_shop_id uuid default null, p_fulfilment text default null, p_expected_paise bigint default null
) returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  v_case public.cases;
  v_req public.material_requests;
  v_pro uuid;
  v_order uuid;
  v_own boolean;
  v_total bigint := 0;
  v_fulfil text;
  v_count integer := 0;
  g record;
  r record;
begin
  perform private.mat_expire();
  select * into v_case from public.cases where id = p_case_id and customer_id = auth.uid() for update;
  if not found then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  if v_case.job_type <> 'quick_fix' then
    raise exception using errcode = 'P0001', message = 'invalid_step';
  end if;
  select * into v_req from public.material_requests where case_id = p_case_id for update;
  if not found or v_req.status <> 'open'
     or not exists (select 1 from public.material_request_items i
                     where i.request_id = v_req.id and i.status = 'requested' and i.proposed_shop_id is not null) then
    raise exception using errcode = 'P0001', message = 'invalid_step';
  end if;
  select pro_id into v_pro from public.jobs where id = v_req.job_id;
  if p_fulfilment is not null and p_fulfilment not in ('pickup', 'delivery') then
    raise exception using errcode = 'P0001', message = 'invalid_items';
  end if;

  for g in
    select coalesce(p_shop_id, i.proposed_shop_id) as shop_id, array_agg(i.id) as ids, max(i.proposed_fulfilment) as fulfil
      from public.material_request_items i
     where i.request_id = v_req.id and i.status = 'requested' and i.proposed_shop_id is not null
     group by 1
  loop
    if not exists (select 1 from public.shops where id = g.shop_id and status = 'active')
       or not private.shop_serves_case(g.shop_id, p_case_id)
       or exists (select 1 from public.material_request_items i where i.id = any (g.ids) and g.shop_id = any (i.excluded_shops)) then
      raise exception using errcode = 'P0001', message = 'shop_not_eligible';
    end if;
    if not private.shop_is_open(g.shop_id) then
      raise exception using errcode = 'P0001', message = 'shop_closed';
    end if;
    v_fulfil := coalesce(p_fulfilment, g.fulfil, 'pickup');
    if v_fulfil = 'delivery' and (not private.delivery_enabled() or not exists (select 1 from public.shops where id = g.shop_id and delivers)) then
      raise exception using errcode = 'P0001', message = 'invalid_items';
    end if;
    if private.mat_own_shop_blocked(g.shop_id, p_case_id, g.ids, v_pro) then
      raise exception using errcode = 'P0001', message = 'own_shop_not_allowed';
    end if;
    v_own := exists (select 1 from public.shop_members m where m.shop_id = g.shop_id and m.user_id = v_pro and m.status = 'active');

    select id into v_order from public.procurement_orders
     where request_id = v_req.id and shop_id = g.shop_id and status not in ('cancelled', 'closed');
    if v_order is null then
      insert into public.procurement_orders (request_id, shop_id, pro_id, own_shop, fulfilment)
      values (v_req.id, g.shop_id, v_pro, v_own, v_fulfil) returning id into v_order;
    end if;

    for r in
      select i.id as item_id, i.qty_needed, inv.id as inv_id, inv.price_paise, inv.stock_qty - inv.reserved_qty as free_qty
        from public.material_request_items i
        left join public.shop_inventory inv on inv.shop_id = g.shop_id and inv.part_id = i.part_id
                                           and inv.deleted_at is null and inv.is_available
       where i.id = any (g.ids)
    loop
      if r.inv_id is null or r.free_qty < r.qty_needed then
        raise exception using errcode = 'P0001', message = 'out_of_stock';
      end if;
      update public.material_request_items
         set status = 'awaiting_shop', order_id = v_order, inventory_id = r.inv_id, routed_at = now(),
             est_unit_price_paise = r.price_paise, approved_qty = r.qty_needed, approved_unit_price_paise = r.price_paise,
             extra = false, proposed_shop_id = null, proposed_inventory_id = null, proposed_unit_price_paise = null,
             proposed_fulfilment = null, proposed_at = null
       where id = r.item_id;
      v_total := v_total + round(r.price_paise * r.qty_needed)::bigint;
      v_count := v_count + 1;
    end loop;
    perform private.mat_sync_order(v_order);
  end loop;

  if p_expected_paise is not null and p_expected_paise <> v_total then
    raise exception using errcode = 'P0001', message = 'price_changed';
  end if;
  return jsonb_build_object('items', v_count, 'total_paise', v_total);
end;
$$;
revoke all on function public.customer_approve_materials(uuid, uuid, text, bigint) from public, anon;
grant execute on function public.customer_approve_materials(uuid, uuid, text, bigint) to authenticated;

-- When a shop declines or lets an item time out on a Direct Service, the next best eligible shop becomes the new
-- proposal (the customer approves it again). With none left, the expert chooses by hand.
create function private.mat_repropose(p_item uuid)
returns void
language plpgsql security definer set search_path = ''
as $$
declare
  v public.material_request_items;
  v_case public.cases;
  v_home public.homes;
  v_pro uuid;
  v_pick jsonb;
  v_shop uuid;
  v_inv uuid;
  v_price integer;
  v_exclude uuid[];
begin
  select * into v from public.material_request_items where id = p_item;
  select c.* into v_case from public.cases c join public.material_requests r on r.case_id = c.id where r.id = v.request_id;
  if not found or v_case.job_type <> 'quick_fix' or v.status <> 'requested' then
    return;
  end if;
  select pro_id into v_pro from public.jobs j join public.material_requests r on r.job_id = j.id where r.id = v.request_id;
  select * into v_home from public.homes where id = v_case.home_id;
  v_exclude := v.excluded_shops || coalesce((select array_agg(m.shop_id) from public.shop_members m where m.user_id = v_pro and m.status = 'active'), '{}'::uuid[]);
  v_pick := private.shop_options(v_case.id, v_home.location, null, v_home.pincode,
                                 jsonb_build_array(jsonb_build_object('part_id', v.part_id, 'qty', v.qty_needed)),
                                 'best', false, 1, v_exclude);
  if jsonb_array_length(v_pick) = 0 or not (v_pick -> 0 ->> 'all_covered')::boolean then
    return;
  end if;
  v_shop := (v_pick -> 0 ->> 'shop_id')::uuid;
  select id, price_paise into v_inv, v_price from public.shop_inventory
   where shop_id = v_shop and part_id = v.part_id and deleted_at is null and is_available;
  update public.material_request_items
     set proposed_shop_id = v_shop, proposed_inventory_id = v_inv, proposed_unit_price_paise = v_price,
         proposed_fulfilment = 'pickup', proposed_at = now()
   where id = p_item;
end;
$$;
revoke all on function private.mat_repropose(uuid) from public, anon, authenticated;

-- ---------------------------------------------------------------------------
-- One bill
-- ---------------------------------------------------------------------------
-- The amounts collect_cash() records for a case right now. Used by collect_cash() and by job_bill().
create function private.case_bill(p_case uuid)
returns jsonb
language plpgsql stable security definer set search_path = ''
as $$
declare
  v_case public.cases;
  v_total bigint;
  v_parts bigint;
  v_mat bigint;
begin
  select * into v_case from public.cases where id = p_case;
  v_total := coalesce(v_case.estimate_paise, 0);
  v_mat := private.mat_billable(p_case);
  -- Parts are billed only when the quote was approved (not for a declined quote or advice only).
  v_parts := case when v_case.status = 'closed' then 0 else least(v_case.parts_total_paise, v_total) end;
  return jsonb_build_object(
    'labour_paise', v_total - v_parts, 'parts_paise', v_parts, 'priority_paise', v_case.priority_paise,
    'materials_paise', v_mat, 'total_paise', v_total + v_case.priority_paise + v_mat);
end;
$$;
revoke all on function private.case_bill(uuid) from public, anon, authenticated;

-- The bill for a booking: what is due now, or what was paid. Same numbers collect_cash() will record.
create function public.job_bill(p_case_id uuid)
returns jsonb
language plpgsql stable security definer set search_path = ''
as $$
declare
  -- the booking's id, or the id of its job (the expert's app knows the job)
  v_case uuid := coalesce((select id from public.cases where id = p_case_id), (select case_id from public.jobs where id = p_case_id));
  v_pay public.job_payments;
  v_bill jsonb;
  v_pro boolean;
begin
  v_pro := private.is_on_case(v_case);
  if not (v_pro or private.is_staff()
          or exists (select 1 from public.cases c where c.id = v_case and c.customer_id = auth.uid())) then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  select * into v_pay from public.job_payments where case_id = v_case;
  if found then
    return jsonb_build_object(
      'status', 'paid', 'method', v_pay.method, 'labour_paise', v_pay.labour_paise, 'parts_paise', v_pay.parts_paise,
      'priority_paise', v_pay.priority_paise, 'materials_paise', v_pay.materials_paise, 'total_paise', v_pay.total_paise,
      'open_materials', 0, 'pro_paise', case when v_pro then v_pay.pro_paise end);
  end if;
  v_bill := private.case_bill(v_case);
  return v_bill || jsonb_build_object(
    'status', 'due', 'method', null, 'open_materials', private.mat_open_count(v_case),
    'pro_paise', case when v_pro then private.pro_share_of_labour((v_bill ->> 'labour_paise')::bigint)
                                      + (v_bill ->> 'parts_paise')::bigint + (v_bill ->> 'priority_paise')::bigint end);
end;
$$;
revoke all on function public.job_bill(uuid) from public, anon;
grant execute on function public.job_bill(uuid) to authenticated;

-- ---------------------------------------------------------------------------
-- Existing functions, changed (each one is its previous definition plus the Direct Service rule above)
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.book_case(p_case_id uuid, p_home_id uuid, p_trade trade, p_items jsonb, p_slot_start timestamp with time zone, p_description text DEFAULT NULL::text)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_user uuid := auth.uid();
  v_tier smallint;
  v_description text := nullif(btrim(coalesce(p_description, '')), '');
  v_rows int;
  v_distinct int;
  v_matched int;
  v_quick int;
  v_diagnose int;
  v_qty_ok boolean;
  v_total bigint;
  v_max_qty int;
  v_job_type public.job_type;
  v_title text;
  v_now boolean := p_slot_start is null;
  v_hour int := extract(hour from (now() at time zone 'Asia/Kolkata'))::int;
  v_job_id uuid;
begin
  if v_user is null then
    raise exception using errcode = '42501', message = 'not_signed_in';
  end if;

  if exists (select 1 from public.cases where id = p_case_id and customer_id = v_user) then
    return p_case_id;
  end if;

  select coalesce(
           z.city_tier,
           (select az.city_tier from public.zones az where az.is_active order by az.created_at limit 1)
         )
    into v_tier
    from public.homes h
    left join public.zones z on z.id = h.zone_id
   where h.id = p_home_id and h.owner_id = v_user;
  if not found then
    raise exception using errcode = 'P0001', message = 'home_not_found';
  end if;
  if v_tier is null then
    raise exception using errcode = 'P0001', message = 'no_service_area';
  end if;

  if (select count(*) from public.cases
       where customer_id = v_user and status in ('new', 'triaged', 'inspection_booked', 'scheduled', 'in_progress')) >= 5 then
    raise exception using errcode = 'P0001', message = 'too_many_open';
  end if;

  if p_items is null or jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items) > 10 then
    raise exception using errcode = 'P0001', message = 'invalid_items';
  end if;
  if exists (
    select 1 from jsonb_array_elements(p_items) e
     where jsonb_typeof(e) <> 'object'
        or coalesce(e ->> 'service_id', '') !~ '^[0-9a-fA-F-]{36}$'
        or coalesce(e ->> 'quantity', '') !~ '^[0-9]{1,2}$'
  ) then
    raise exception using errcode = 'P0001', message = 'invalid_items';
  end if;

  with req as (
    select (e ->> 'service_id')::uuid as service_id, (e ->> 'quantity')::int as quantity
      from jsonb_array_elements(p_items) e
  )
  select count(*),
         count(distinct r.service_id),
         count(rc.price_paise),
         count(*) filter (where s.job_type = 'quick_fix'),
         count(*) filter (where s.job_type = 'diagnose_and_fix'),
         coalesce(bool_and(r.quantity between 1 and 10), true),
         coalesce(sum(rc.price_paise::bigint * r.quantity), 0),
         coalesce(max(r.quantity), 0)
    into v_rows, v_distinct, v_matched, v_quick, v_diagnose, v_qty_ok, v_total, v_max_qty
    from req r
    left join public.services s on s.id = r.service_id and s.is_active and s.trade = p_trade
    left join public.rate_card rc on rc.service_id = s.id and rc.city_tier = v_tier;

  if v_distinct <> v_rows or v_matched <> v_rows or not v_qty_ok then
    raise exception using errcode = 'P0001', message = 'invalid_items';
  end if;

  if v_rows > 0 and v_quick = v_rows then
    v_job_type := 'quick_fix';
    if v_total < 14900 then
      raise exception using errcode = 'P0001', message = 'below_minimum';
    end if;
  elsif v_rows = 0 or (v_rows = 1 and v_diagnose = 1 and v_max_qty = 1) then
    v_job_type := 'diagnose_and_fix';
    if v_description is null or char_length(v_description) < 10 then
      raise exception using errcode = 'P0001', message = 'description_required';
    end if;
  else
    raise exception using errcode = 'P0001', message = 'invalid_items';
  end if;

  if v_description is not null and char_length(v_description) > 2000 then
    raise exception using errcode = 'P0001', message = 'invalid_items';
  end if;

  if v_now then
    -- Instant booking: a quick fix or a described problem (inspection visit), during working hours.
    if v_hour < (select value::int from private.settings where key = 'now_start_hour')
       or v_hour >= (select value::int from private.settings where key = 'now_end_hour') then
      raise exception using errcode = 'P0001', message = 'now_unavailable';
    end if;
  else
    perform private.check_customer_slot(p_slot_start);
    if v_job_type = 'quick_fix' then
      perform private.check_direct_slot(p_slot_start, p_home_id, p_trade, v_user);
    end if;
  end if;

  if v_rows = 0 then
    v_title := initcap(p_trade::text) || ' problem';
  else
    select s.name_en || case when v_rows > 1 then ' + ' || (v_rows - 1) || ' more' else '' end
      into v_title
      from jsonb_array_elements(p_items) e
      join public.services s on s.id = (e ->> 'service_id')::uuid
     order by s.sort_order
     limit 1;
  end if;

  insert into public.cases (
    id, customer_id, home_id, trade, job_type, status, title, description,
    slot_start, slot_end, city_tier, estimate_paise, requested_now
  ) values (
    p_case_id, v_user, p_home_id, p_trade, v_job_type, 'new', left(v_title, 120), v_description,
    p_slot_start, p_slot_start + interval '2 hours', v_tier, case when v_rows = 0 then null else v_total end, v_now
  );

  insert into public.case_items (case_id, service_id, quantity, unit_price_paise)
  select p_case_id, (e ->> 'service_id')::uuid, (e ->> 'quantity')::int, rc.price_paise
    from jsonb_array_elements(p_items) e
    join public.rate_card rc on rc.service_id = (e ->> 'service_id')::uuid and rc.city_tier = v_tier;

  if v_now then
    insert into public.jobs (case_id) values (p_case_id) returning id into v_job_id;
    perform private.match_job(v_job_id);
  end if;

  return p_case_id;
end;
$function$;

CREATE OR REPLACE FUNCTION public.move_now_to_slot(p_case_id uuid, p_slot_start timestamp with time zone)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_case public.cases;
  v_job public.jobs;
  v_new uuid;
begin
  select * into v_case from public.cases where id = p_case_id and customer_id = auth.uid() for update;
  if not found then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  select * into v_job from public.jobs where case_id = p_case_id and status = 'requested' for update;
  if not found or not v_case.requested_now or v_case.status not in ('new', 'triaged') then
    raise exception using errcode = 'P0001', message = 'invalid_step';
  end if;
  perform private.check_customer_slot(p_slot_start);
  if v_case.job_type = 'quick_fix' then
    perform private.check_direct_slot(p_slot_start, v_case.home_id, v_case.trade, auth.uid());
  end if;

  update public.job_offers set status = 'withdrawn', responded_at = now()
   where job_id = v_job.id and status = 'pending';
  update public.jobs set status = 'cancelled', cancelled_at = now() where id = v_job.id;
  update public.cases
     set requested_now = false, slot_start = p_slot_start, slot_end = p_slot_start + interval '2 hours', priority_paise = 0
   where id = p_case_id;
  insert into public.jobs (case_id) values (p_case_id) returning id into v_new;
  perform private.match_job(v_new);
end;
$function$;

CREATE OR REPLACE FUNCTION private.match_job(p_job_id uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_job public.jobs;
  v_trade public.trade;
  v_customer uuid;
  v_zone uuid;
  v_location extensions.geography;
  v_now boolean;
  v_slot timestamptz;
  v_radius_m integer;
  v_window interval;
  v_jtype public.job_type;
begin
  select * into v_job from public.jobs where id = p_job_id for update;
  if not found then
    return;
  end if;

  update public.job_offers
     set status = 'expired', responded_at = now()
   where job_id = p_job_id and status = 'pending' and expires_at <= now();

  if v_job.status <> 'requested' then
    return;
  end if;
  if exists (select 1 from public.job_offers where job_id = p_job_id and status = 'pending') then
    return;
  end if;

  select c.trade, c.job_type, c.customer_id, c.requested_now and v_job.next_visit_start is null,
         coalesce(v_job.next_visit_start, c.slot_start),
         coalesce(h.zone_id, (select z.id from public.zones z where z.is_active order by z.created_at limit 1)),
         h.location
    into v_trade, v_jtype, v_customer, v_now, v_slot, v_zone, v_location
    from public.cases c
    join public.homes h on h.id = c.home_id
   where c.id = v_job.case_id;

  if v_now and now() - v_job.search_started_at
                > make_interval(mins => (select value::int from private.settings where key = 'now_search_minutes')) then
    return;
  end if;

  -- A Direct Service slot is offered to experts shortly before its time, so the people alerted are the ones who are
  -- working then, not whoever happened to be online when it was booked.
  if v_jtype = 'quick_fix' and not v_now and v_slot is not null
     and now() < v_slot - make_interval(mins => coalesce((select value::integer from private.settings where key = 'slot_dispatch_lead_minutes'), 30)) then
    return;
  end if;

  v_radius_m := case when now() - v_job.search_started_at > interval '60 seconds' then 10000 else 5000 end;
  v_window := case when v_now then interval '45 seconds'
                   else make_interval(mins => (select value::int from private.settings where key = 'scheduled_offer_minutes'))
              end;

  insert into public.job_offers (job_id, pro_id, round, expires_at)
  select p_job_id, p.id, v_job.search_round + 1, now() + v_window
    from public.pros p
   where p.status = 'active'
     and p.is_online
     and v_trade = any (p.trades)
     -- Appliances: only an expert who repairs every appliance on the booking and has an approved shop for each.
     and (v_trade <> 'appliances' or private.pro_can_do_case_appliances(p.id, v_job.case_id))
     and p.id <> v_customer
     and (p.home_zone_id is null or p.home_zone_id = v_zone)
     and not exists (select 1 from public.job_offers o where o.job_id = p_job_id and o.pro_id = p.id)
     -- "Now": only pros with the app open, not on a live visit or with a next visit within 3 hours
     -- (their own, or one they go along on).
     and (not v_now or (
       p.last_seen_at > now() - interval '2 minutes'
       and not exists (
         select 1 from public.jobs j
          where (j.pro_id = p.id
                 or exists (select 1 from public.job_partners jp
                             where jp.job_id = j.id and jp.pro_id = p.id and jp.status = 'active'))
            and (j.status in ('en_route', 'arrived', 'started')
                 or (j.status = 'accepted' and (j.next_visit_start is null or j.next_visit_start < now() + interval '3 hours')))
       )
     ))
     -- Scheduled: not if the pro already has a visit in that slot.
     and (v_now or v_slot is null or not exists (
       select 1 from public.jobs j join public.cases c2 on c2.id = j.case_id
        where (j.pro_id = p.id
               or exists (select 1 from public.job_partners jp
                           where jp.job_id = j.id and jp.pro_id = p.id and jp.status = 'active'))
          and j.status in ('accepted', 'en_route', 'arrived', 'started')
          and coalesce(j.next_visit_start, c2.slot_start) = v_slot
     ))
     and (v_location is null or p.last_location is null
          or extensions.st_dwithin(p.last_location, v_location, v_radius_m))
   order by case when v_location is not null and p.last_location is not null
                 then extensions.st_distance(p.last_location, v_location) end nulls last,
            p.level desc,
            random()
   limit 3;

  if found then
    update public.jobs set search_round = search_round + 1 where id = p_job_id;
  end if;
end;
$function$;

CREATE OR REPLACE FUNCTION public.request_extension(p_job_id uuid, p_reason extension_reason, p_done text, p_left text, p_slot_start timestamp with time zone)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_pro uuid := auth.uid();
  v_job public.jobs;
  v_case public.cases;
  v_done text := btrim(coalesce(p_done, ''));
  v_left text := btrim(coalesce(p_left, ''));
  v_id uuid;
begin
  select * into v_job from public.jobs where id = p_job_id and pro_id = v_pro for update;
  if not found then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  select * into v_case from public.cases where id = v_job.case_id;
  -- A Direct Service is a fixed-price job done in one visit: no extra day, no second visit, for any reason.
  if v_case.job_type = 'quick_fix' then
    raise exception using errcode = 'P0001', message = 'not_allowed_for_quick_fix';
  end if;
  -- Only while working, and for an inspection job only after the customer approved the quote.
  if v_job.status <> 'started'
     or (v_case.job_type = 'diagnose_and_fix' and v_case.status <> 'approved')
     or (v_case.job_type <> 'diagnose_and_fix' and v_case.status <> 'in_progress') then
    raise exception using errcode = 'P0001', message = 'invalid_step';
  end if;
  if p_reason is null or char_length(v_done) not between 3 and 500 or char_length(v_left) not between 3 and 500 then
    raise exception using errcode = 'P0001', message = 'invalid_extension';
  end if;
  if v_job.visit_no >= 5 then
    raise exception using errcode = 'P0001', message = 'too_many_visits';
  end if;

  perform private.check_slot(p_slot_start);
  if (p_slot_start at time zone 'Asia/Kolkata')::date > (now() at time zone 'Asia/Kolkata')::date + 7 then
    raise exception using errcode = 'P0001', message = 'slot_unavailable';
  end if;
  if exists (
    select 1 from public.jobs j join public.cases c on c.id = j.case_id
     where j.pro_id = v_pro and j.id <> p_job_id
       and j.status in ('accepted', 'en_route', 'arrived', 'started')
       and coalesce(j.next_visit_start, c.slot_start) = p_slot_start
  ) then
    raise exception using errcode = 'P0001', message = 'pro_busy_in_slot';
  end if;
  if exists (
    select 1 from public.jobs j
     where j.pro_id = v_pro and j.id <> p_job_id and j.visit_no > 1
       and j.status in ('accepted', 'en_route', 'arrived', 'started')
  ) or exists (
    select 1 from public.job_extensions e where e.pro_id = v_pro and e.job_id <> p_job_id and e.status = 'pending'
  ) then
    raise exception using errcode = 'P0001', message = 'multi_day_limit';
  end if;

  -- A new request replaces one still waiting for the customer.
  update public.job_extensions set status = 'expired', decided_at = now()
   where job_id = p_job_id and status = 'pending';
  insert into public.job_extensions (job_id, case_id, pro_id, for_visit, reason, done_note, left_note, slot_start, slot_end)
  values (p_job_id, v_case.id, v_pro, v_job.visit_no, p_reason, v_done, v_left, p_slot_start, p_slot_start + interval '2 hours')
  returning id into v_id;
  return v_id;
end;
$function$;

CREATE OR REPLACE FUNCTION public.respond_extension(p_id uuid, p_approve boolean)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_ext public.job_extensions;
  v_job public.jobs;
begin
  select e.* into v_ext
    from public.job_extensions e join public.cases c on c.id = e.case_id
   where e.id = p_id and c.customer_id = auth.uid()
   for update of e;
  if not found then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  select * into v_job from public.jobs where id = v_ext.job_id for update;
  if p_approve is true and exists (select 1 from public.cases c where c.id = v_ext.case_id and c.job_type = 'quick_fix') then
    raise exception using errcode = 'P0001', message = 'not_allowed_for_quick_fix';
  end if;
  if v_ext.status <> 'pending' or p_approve is null
     or v_job.status <> 'started' or v_job.visit_no <> v_ext.for_visit or v_job.pro_id <> v_ext.pro_id then
    raise exception using errcode = 'P0001', message = 'invalid_step';
  end if;
  if v_ext.slot_start <= now() then
    update public.job_extensions set status = 'expired', decided_at = now() where id = p_id;
    raise exception using errcode = 'P0001', message = 'extension_expired';
  end if;

  if not p_approve then
    update public.job_extensions set status = 'declined', decided_at = now() where id = p_id;
    return;
  end if;

  update public.job_extensions set status = 'approved', decided_at = now() where id = p_id;
  insert into public.job_visits (job_id, visit_no, pro_id, en_route_at, arrived_at, started_at)
  values (v_job.id, v_job.visit_no, v_job.pro_id, v_job.en_route_at, v_job.arrived_at, v_job.started_at);
  update public.jobs
     set status = 'accepted',
         visit_no = visit_no + 1,
         next_visit_start = v_ext.slot_start,
         next_visit_end = v_ext.slot_end,
         en_route_at = null,
         arrived_at = null,
         started_at = null,
         start_code = lpad((floor(random() * 10000))::int::text, 4, '0')
   where id = v_job.id;
end;
$function$;

CREATE OR REPLACE FUNCTION public.collect_cash(p_job_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_job public.jobs;
  v_case public.cases;
  v_pay public.job_payments;
  v_total bigint;
  v_parts bigint;
  v_labour bigint;
  v_pro bigint;
  v_priority bigint;
  v_mat bigint;
  v_bill jsonb;
begin
  select * into v_job from public.jobs where id = p_job_id and pro_id = auth.uid() for update;
  if not found then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  select * into v_case from public.cases where id = v_job.case_id for update;

  if exists (select 1 from public.workshop_orders w where w.case_id = v_case.id
               and w.status not in ('delivered', 'cancelled', 'declined')) then
    raise exception using errcode = 'P0001', message = 'invalid_step';
  end if;

  select * into v_pay from public.job_payments where case_id = v_case.id;
  if not found then
    if v_job.status not in ('started', 'work_done')
       or (v_case.job_type = 'diagnose_and_fix' and v_case.status not in ('approved', 'completed', 'closed')) then
      raise exception using errcode = 'P0001', message = 'invalid_step';
    end if;
    v_total := coalesce(v_case.estimate_paise, 0);
    if v_total <= 0 then
      raise exception using errcode = 'P0001', message = 'invalid_step';
    end if;
    if private.mat_open_count(v_case.id) > 0 then
      raise exception using errcode = 'P0001', message = 'materials_open';
    end if;
    -- Materials never sent to a shop are dropped, and the list is closed for good.
    update public.material_request_items i set status = 'cancelled'
      from public.material_requests r where r.id = i.request_id and r.case_id = v_case.id and i.status = 'requested';
    update public.material_requests set status = 'closed', closed_at = now() where case_id = v_case.id and status = 'open';
    -- The same bill job_bill() shows the customer and the expert before this point.
    v_bill := private.case_bill(v_case.id);
    v_mat := (v_bill ->> 'materials_paise')::bigint;
    v_parts := (v_bill ->> 'parts_paise')::bigint;
    v_labour := (v_bill ->> 'labour_paise')::bigint;
    v_priority := (v_bill ->> 'priority_paise')::bigint;
    v_pro := private.pro_share_of_labour(v_labour) + v_parts + v_priority;
    v_total := (v_bill ->> 'total_paise')::bigint;
    insert into public.job_payments
      (case_id, job_id, customer_id, pro_id, method, status, total_paise, labour_paise, parts_paise,
       pro_paise, fixzeo_paise, gateway_paise, priority_paise, materials_paise, collected_at)
    values
      (v_case.id, v_job.id, v_case.customer_id, v_job.pro_id, 'cash', 'captured', v_total, v_labour, v_parts,
       v_pro, v_total - v_pro, 0, v_priority, v_mat, now())
    returning * into v_pay;
    perform private.mat_post_ledger(v_case.id);
  end if;

  return jsonb_build_object(
    'payment_id', v_pay.id, 'status', v_pay.status, 'method', v_pay.method,
    'total_paise', v_pay.total_paise, 'labour_paise', v_pay.labour_paise, 'parts_paise', v_pay.parts_paise,
    'pro_paise', v_pay.pro_paise, 'fixzeo_paise', v_pay.fixzeo_paise, 'priority_paise', v_pay.priority_paise,
    'materials_paise', v_pay.materials_paise);
end;
$function$;

CREATE OR REPLACE FUNCTION public.customer_decide_material(p_item_id uuid, p_approve boolean)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v public.material_request_items;
begin
  select i.* into v
    from public.material_request_items i
    join public.material_requests q on q.id = i.request_id
    join public.cases c on c.id = q.case_id
   where i.id = p_item_id and c.customer_id = auth.uid() for update of i;
  if not found then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  if v.status = 'requested' and v.proposed_shop_id is not null then
    if p_approve is not false then
      raise exception using errcode = 'P0001', message = 'invalid_step';
    end if;
    update public.material_request_items
       set status = 'cancelled', proposed_shop_id = null, proposed_inventory_id = null, proposed_unit_price_paise = null,
           proposed_fulfilment = null, proposed_at = null
     where id = p_item_id;
    return;
  end if;
  if p_approve is null or not v.extra or v.approved_qty is not null or v.status not in ('requested', 'awaiting_shop') then
    raise exception using errcode = 'P0001', message = 'invalid_step';
  end if;
  if p_approve then
    update public.material_request_items
       set approved_qty = qty_needed, approved_unit_price_paise = est_unit_price_paise
     where id = p_item_id;
  elsif v.status = 'requested' then
    update public.material_request_items set status = 'cancelled' where id = p_item_id;
  else
    perform private.mat_release(p_item_id, 'cancelled');
  end if;
end;
$function$;

CREATE OR REPLACE FUNCTION public.pro_choose_shop(p_request_id uuid, p_shop_id uuid, p_item_ids uuid[] DEFAULT NULL::uuid[])
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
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
  if exists (select 1 from public.cases c where c.id = v_req.case_id and c.job_type = 'quick_fix') then
    -- Direct Service: the expert proposes (pro_propose_shop) and the customer approves; nothing is ordered before that.
    raise exception using errcode = 'P0001', message = 'approval_needed';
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
$function$;

CREATE OR REPLACE FUNCTION public.pro_request_materials(p_job_id uuid, p_items jsonb, p_origin text DEFAULT 'service'::text)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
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

  if exists (select 1 from public.quote_parts qp, jsonb_array_elements(p_items) e
              where qp.case_id = v_case.id and qp.part_id = (e ->> 'part_id')::uuid) then
    raise exception using errcode = 'P0001', message = 'duplicate_part';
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
$function$;

CREATE OR REPLACE FUNCTION public.submit_quote(p_job_id uuid, p_items jsonb, p_note text DEFAULT NULL::text, p_parts jsonb DEFAULT '[]'::jsonb)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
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

  if exists (select 1 from public.material_request_items i
               join public.material_requests q on q.id = i.request_id,
               jsonb_array_elements(p_parts) e
              where q.case_id = v_case.id and i.status <> 'cancelled' and i.part_id = (e ->> 'part_id')::uuid) then
    raise exception using errcode = 'P0001', message = 'duplicate_part';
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
$function$;

CREATE OR REPLACE FUNCTION private.mat_release(p_item uuid, p_to text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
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
           qty_handed = null, qty_received = null, reserved_at = null,
           proposed_shop_id = null, proposed_inventory_id = null, proposed_unit_price_paise = null,
           proposed_fulfilment = null, proposed_at = null
     where id = p_item;
    perform private.mat_repropose(p_item);
  else
    update public.material_request_items set status = 'cancelled' where id = p_item;
  end if;
  if v.order_id is not null then
    perform private.mat_sync_order(v.order_id);
  end if;
end;
$function$;

CREATE OR REPLACE FUNCTION private.mat_items_json(p_request uuid, p_contact boolean)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  select coalesce(jsonb_agg(jsonb_build_object(
      'id', i.id, 'part_id', i.part_id, 'name_en', p.name_en, 'name_hi', p.name_hi, 'unit', p.unit,
      'status', i.status, 'extra', i.extra,
      'qty_needed', i.qty_needed, 'qty_confirmed', i.qty_confirmed, 'qty_handed', i.qty_handed,
      'qty_received', i.qty_received, 'qty_issued', i.qty_issued, 'qty_consumed', i.qty_consumed,
      'qty_return_sent', i.qty_return_sent, 'qty_return_received', i.qty_return_received,
      'est_unit_price_paise', i.est_unit_price_paise, 'issue_price_paise', i.issue_price_paise,
      'approved_unit_price_paise', i.approved_unit_price_paise, 'approved_qty', i.approved_qty,
      'approval_needed', (i.extra and i.approved_qty is null and i.status in ('requested', 'awaiting_shop'))
                         or (i.status = 'requested' and i.proposed_shop_id is not null),
      'proposal_pending', i.status = 'requested' and i.proposed_shop_id is not null,
      'proposed_shop_id', i.proposed_shop_id, 'proposed_shop_name', ps.name,
      'proposed_unit_price_paise', i.proposed_unit_price_paise,
      'proposed_total_paise', case when i.proposed_unit_price_paise is not null then round(i.proposed_unit_price_paise * i.qty_needed)::bigint end,
      'proposed_fulfilment', i.proposed_fulfilment, 'proposed_shop_delivers', ps.delivers,
      'fulfilment', o.fulfilment,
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
  left join public.shops ps on ps.id = i.proposed_shop_id
  where i.request_id = p_request
$function$;

CREATE OR REPLACE FUNCTION public.shop_orders(p_shop_id uuid, p_open boolean DEFAULT true)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_mins integer := coalesce((select value::integer from private.settings where key = 'material_shop_response_minutes'), 0);
begin
  if not private.is_shop_member(p_shop_id) then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  return coalesce((
    select jsonb_agg(jsonb_build_object(
             'order_id', o.id, 'status', o.status, 'created_at', o.created_at, 'reserve_until', o.reserve_until,
             'pro_name', pr.full_name, 'own_shop', o.own_shop, 'fulfilment', o.fulfilment,
             'delivery_area', case when o.fulfilment = 'delivery' then
                (select coalesce(h.landmark || ', ', '') || h.pincode
                   from public.material_requests rq join public.cases c on c.id = rq.case_id join public.homes h on h.id = c.home_id
                  where rq.id = o.request_id) end,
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
$function$;

