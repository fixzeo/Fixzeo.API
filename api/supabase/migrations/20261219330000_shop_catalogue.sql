-- Slice 3 of the materials engine: the shop's side of the catalogue (stock and price per part, a
-- history of both, custom materials that staff review) and nearest-shop discovery.
--
-- Money is integer paise. Every function is security definer with an empty search_path; the tables
-- stay read-only for the app, so a shop can only change its stock through these functions.
-- Errors are raised as errcode P0001 with a short code: not_found, invalid_step, invalid_price,
-- invalid_stock, invalid_part, part_exists, too_many_proposals, invalid_items, invalid_location.

alter table public.parts
  add column review_note text check (char_length(review_note) <= 300),
  add column reviewed_at timestamptz;

-- ---------------------------------------------------------------------------
-- Shop: what the catalogue looks like to this shop, with its own price and stock
-- ---------------------------------------------------------------------------
create function public.shop_catalogue(p_shop_id uuid, p_query text default null, p_trade text default null)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_q text := nullif(btrim(coalesce(p_query, '')), '');
begin
  if not private.is_shop_member(p_shop_id) then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  return coalesce((
    select jsonb_agg(row_to_json(x)::jsonb order by x.stocked desc, x.sort_order, x.name_en)
      from (
        select p.id as part_id, p.code, p.name_en, p.name_hi, p.trade::text as trade, p.unit, p.sort_order,
               (i.id is not null) as stocked,
               i.price_paise, i.stock_qty, i.reserved_qty, i.is_available, i.brand
          from public.parts p
          left join public.shop_inventory i
            on i.part_id = p.id and i.shop_id = p_shop_id and i.deleted_at is null
         where p.status = 'active' and p.is_active
           and (p_trade is null or p.trade::text = p_trade)
           and (v_q is null or p.name_en ilike '%' || v_q || '%' or p.name_hi ilike '%' || v_q || '%')
         limit 300
      ) x), '[]'::jsonb);
end;
$$;

-- Set a shop's price and stock for one catalogue part (adds it to the shop's list when new).
-- Stock may not drop below what is already reserved for a booking.
create function public.shop_set_stock(
  p_shop_id uuid, p_part_id uuid, p_price_paise integer, p_stock_qty numeric,
  p_available boolean default true, p_brand text default null)
returns uuid
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_status text;
  v_inv public.shop_inventory;
  v_brand text := nullif(btrim(coalesce(p_brand, '')), '');
begin
  if not private.is_shop_member(p_shop_id) then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  -- only an approved material shop keeps stock; an appliance workshop has no material catalogue
  select status into v_status from public.shops where id = p_shop_id and 'parts' = any (abilities);
  if v_status is distinct from 'active' then
    raise exception using errcode = 'P0001', message = 'invalid_step';
  end if;
  if not exists (select 1 from public.parts where id = p_part_id and status = 'active' and is_active) then
    raise exception using errcode = 'P0001', message = 'invalid_part';
  end if;
  if p_price_paise is null or p_price_paise < 1 or p_price_paise > 10000000 then
    raise exception using errcode = 'P0001', message = 'invalid_price';
  end if;
  if p_stock_qty is null or p_stock_qty < 0 or p_stock_qty > 100000 or p_available is null
     or (v_brand is not null and char_length(v_brand) > 60) then
    raise exception using errcode = 'P0001', message = 'invalid_stock';
  end if;

  select * into v_inv from public.shop_inventory where shop_id = p_shop_id and part_id = p_part_id for update;
  if not found then
    insert into public.shop_inventory (shop_id, part_id, price_paise, stock_qty, is_available, brand)
    values (p_shop_id, p_part_id, p_price_paise, p_stock_qty, p_available, v_brand)
    returning * into v_inv;
    return v_inv.id;
  end if;
  if p_stock_qty < v_inv.reserved_qty then
    raise exception using errcode = 'P0001', message = 'invalid_stock';
  end if;
  perform set_config('app.inv_kind', case when p_stock_qty > v_inv.stock_qty then 'stock_in' else 'adjust' end, true);
  update public.shop_inventory
     set price_paise = p_price_paise, stock_qty = p_stock_qty, is_available = p_available,
         brand = v_brand, deleted_at = null
   where id = v_inv.id;
  perform set_config('app.inv_kind', '', true);
  return v_inv.id;
end;
$$;

-- Take a part off the shop's list. Refused while a booking has stock reserved or handed out.
create function public.shop_remove_stock(p_shop_id uuid, p_part_id uuid)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_inv public.shop_inventory;
begin
  if not private.is_shop_member(p_shop_id) then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  select * into v_inv from public.shop_inventory
   where shop_id = p_shop_id and part_id = p_part_id and deleted_at is null for update;
  if not found then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  if v_inv.reserved_qty > 0 then
    raise exception using errcode = 'P0001', message = 'invalid_step';
  end if;
  update public.shop_inventory set deleted_at = now(), is_available = false where id = v_inv.id;
end;
$$;

-- The last price changes and stock movements of one part at this shop.
create function public.shop_stock_history(p_shop_id uuid, p_part_id uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_inv uuid;
begin
  if not private.is_shop_member(p_shop_id) then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  select id into v_inv from public.shop_inventory where shop_id = p_shop_id and part_id = p_part_id;
  if v_inv is null then
    return jsonb_build_object('prices', '[]'::jsonb, 'moves', '[]'::jsonb);
  end if;
  return jsonb_build_object(
    'prices', coalesce((select jsonb_agg(jsonb_build_object('old_price_paise', old_price_paise,
              'new_price_paise', new_price_paise, 'at', created_at) order by id desc)
          from (select * from public.material_price_history where inventory_id = v_inv order by id desc limit 30) h), '[]'::jsonb),
    'moves', coalesce((select jsonb_agg(jsonb_build_object('kind', kind, 'stock_delta', stock_delta,
              'reserved_delta', reserved_delta, 'stock_after', stock_after, 'at', created_at) order by id desc)
          from (select * from public.inventory_transactions where inventory_id = v_inv order by id desc limit 30) t), '[]'::jsonb));
end;
$$;

-- ---------------------------------------------------------------------------
-- Custom materials: a shop proposes a part the catalogue lacks; staff approve, reject or merge it
-- ---------------------------------------------------------------------------
create function public.shop_propose_part(p_shop_id uuid, p_name text, p_trade text, p_unit text default 'piece')
returns uuid
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_name text := btrim(coalesce(p_name, ''));
  v_id uuid;
begin
  if not private.is_shop_member(p_shop_id) then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  if char_length(v_name) < 2 or char_length(v_name) > 80
     or p_trade not in (select unnest(enum_range(null::public.trade))::text)
     or p_unit not in ('piece', 'metre', 'kg', 'litre', 'set', 'pair', 'box') then
    raise exception using errcode = 'P0001', message = 'invalid_part';
  end if;
  if exists (select 1 from public.parts
              where lower(name_en) = lower(v_name) and trade::text = p_trade and status in ('active', 'pending_review')) then
    raise exception using errcode = 'P0001', message = 'part_exists';
  end if;
  if (select count(*) from public.parts where proposed_by_shop = p_shop_id and status = 'pending_review') >= 20 then
    raise exception using errcode = 'P0001', message = 'too_many_proposals';
  end if;
  insert into public.parts (code, trade, name_en, name_hi, unit, is_active, status, proposed_by_shop, sort_order)
  values ('shop_' || substr(md5(gen_random_uuid()::text), 1, 12), p_trade::public.trade, v_name, v_name, p_unit,
          false, 'pending_review', p_shop_id, 9999)
  returning id into v_id;
  return v_id;
end;
$$;

create function public.shop_my_proposals(p_shop_id uuid)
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
    select jsonb_agg(jsonb_build_object('part_id', p.id, 'name', p.name_en, 'trade', p.trade::text, 'unit', p.unit,
             'status', p.status, 'note', p.review_note, 'merged_into_name', m.name_en, 'created_at', p.created_at)
           order by p.created_at desc)
      from public.parts p
      left join public.parts m on m.id = p.merged_into
     where p.proposed_by_shop = p_shop_id), '[]'::jsonb);
end;
$$;

-- Staff: the review queue, with a few catalogue parts that may be the same thing.
create function public.staff_material_proposals(p_status text default 'pending_review')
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
    select jsonb_agg(jsonb_build_object('part_id', p.id, 'name', p.name_en, 'trade', p.trade::text, 'unit', p.unit,
             'status', p.status, 'note', p.review_note, 'shop_id', p.proposed_by_shop, 'shop_name', s.name,
             'created_at', p.created_at,
             'similar', coalesce((select jsonb_agg(jsonb_build_object('part_id', c.id, 'name', c.name_en) order by c.name_en)
                  from (select id, name_en from public.parts c
                         where c.status = 'active' and c.trade = p.trade and c.id <> p.id
                           and c.name_en ilike '%' || split_part(p.name_en, ' ', 1) || '%'
                         order by c.name_en limit 5) c), '[]'::jsonb))
           order by p.created_at)
      from public.parts p
      left join public.shops s on s.id = p.proposed_by_shop
     where p.proposed_by_shop is not null and (p_status is null or p.status = p_status)), '[]'::jsonb);
end;
$$;

-- Staff: approve (optionally with a Hindi name), reject (needs a note), or merge into an existing part.
create function public.staff_decide_part(
  p_part_id uuid, p_decision text, p_merge_into uuid default null, p_note text default null, p_name_hi text default null)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_note text := nullif(btrim(coalesce(p_note, '')), '');
  v_hi text := nullif(btrim(coalesce(p_name_hi, '')), '');
begin
  if not private.is_staff() then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  perform 1 from public.parts where id = p_part_id and status = 'pending_review' for update;
  if not found then
    raise exception using errcode = 'P0001', message = 'invalid_step';
  end if;
  if v_note is not null and char_length(v_note) > 300 then
    raise exception using errcode = 'P0001', message = 'invalid_step';
  end if;

  if p_decision = 'approve' then
    update public.parts
       set status = 'active', is_active = true, name_hi = coalesce(v_hi, name_hi),
           review_note = v_note, reviewed_at = now()
     where id = p_part_id;
  elsif p_decision = 'reject' then
    if v_note is null then
      raise exception using errcode = 'P0001', message = 'invalid_step';
    end if;
    update public.parts set status = 'rejected', review_note = v_note, reviewed_at = now() where id = p_part_id;
  elsif p_decision = 'merge' then
    if p_merge_into is null or p_merge_into = p_part_id
       or not exists (select 1 from public.parts where id = p_merge_into and status = 'active') then
      raise exception using errcode = 'P0001', message = 'invalid_part';
    end if;
    update public.parts
       set status = 'merged', merged_into = p_merge_into, review_note = v_note, reviewed_at = now()
     where id = p_part_id;
  else
    raise exception using errcode = 'P0001', message = 'invalid_step';
  end if;
end;
$$;

-- ---------------------------------------------------------------------------
-- Discovery: which active shops near the job can supply these parts, and at what price
-- ---------------------------------------------------------------------------
-- p_items: [{"part_id": "...", "qty": 2}, ...]. A shop is listed when it is active, serves the job
-- location (inside its own radius, or the pincode is on its list) and stocks at least one part.
-- Any eligible shop can be used, for appliance jobs too: shop links only decide who may repair appliances.
-- Ranked: covers everything, open now, nearest. p_sort = 'cheapest' puts the lowest total first among
-- shops that cover the same number of parts.
-- open_now is null for a shop that has not set its hours.
create function public.shops_for_materials(
  p_lat double precision, p_lng double precision, p_items jsonb,
  p_pincode text default null, p_sort text default 'nearest', p_limit integer default 10, p_include_closed boolean default false)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_point extensions.geography;
  v_count integer;
  v_result jsonb;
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
  if p_sort is null or p_sort not in ('nearest', 'cheapest') then
    raise exception using errcode = 'P0001', message = 'invalid_items';
  end if;
  v_point := extensions.st_setsrid(extensions.st_makepoint(p_lng, p_lat), 4326)::extensions.geography;

  with want as (
    select (e ->> 'part_id')::uuid as part_id, (e ->> 'qty')::numeric as qty from jsonb_array_elements(p_items) e
  ), near as (
    select s.id, s.name, s.address, s.pincode, s.phone, s.delivers,
           round(extensions.st_distance(s.location, v_point))::integer as distance_m,
           case when (st.j ->> 'scheduled')::boolean then (st.j ->> 'open')::boolean end as open_now,
           (st.j ->> 'closes_at') as closes_at, (st.j ->> 'next_open') as next_open, (st.j ->> 'reason') as closed_reason
      from public.shops s
      cross join lateral (select private.shop_status(s.id) as j) st
     where s.status = 'active' and 'parts' = any (s.abilities)
       and (p_include_closed or coalesce((st.j ->> 'open')::boolean, true))
       and extensions.st_dwithin(s.location, v_point, 25000)
       and (extensions.st_dwithin(s.location, v_point, s.service_radius_m)
            or (p_pincode is not null and exists (select 1 from public.shop_pincodes c where c.shop_id = s.id and c.pincode = p_pincode)))
  ), lines as (
    select n.id as shop_id, w.part_id, w.qty, i.price_paise,
           greatest(coalesce(i.stock_qty - i.reserved_qty, 0), 0) as available_qty,
           coalesce(i.stock_qty - i.reserved_qty >= w.qty, false) as enough
      from near n
      cross join want w
      left join public.shop_inventory i
        on i.shop_id = n.id and i.part_id = w.part_id and i.deleted_at is null and i.is_available
  ), summed as (
    select shop_id,
           jsonb_agg(jsonb_build_object('part_id', part_id, 'qty', qty, 'price_paise', price_paise,
                       'available_qty', available_qty, 'enough', enough) order by part_id) as lines,
           count(*) filter (where enough) as covered,
           coalesce(sum(round(price_paise * qty)) filter (where enough), 0)::bigint as total_paise
      from lines group by shop_id
  )
  select coalesce(jsonb_agg(jsonb_build_object(
           'shop_id', n.id, 'name', n.name, 'address', n.address, 'pincode', n.pincode, 'phone', n.phone,
           'delivers', n.delivers, 'distance_m', n.distance_m, 'open_now', n.open_now, 'closes_at', n.closes_at,
           'next_open', n.next_open, 'closed_reason', n.closed_reason,
           'all_covered', (m.covered = v_count), 'covered', m.covered, 'total_paise', m.total_paise, 'lines', m.lines)
         order by coalesce(n.open_now, true) desc, (m.covered = v_count) desc, (case when p_sort = 'cheapest' then m.covered end) desc nulls last,
                  (case when p_sort = 'cheapest' then m.total_paise end) nulls last,
                  coalesce(n.open_now, true) desc, n.distance_m, n.id), '[]'::jsonb)
    into v_result
    from (select n2.*, row_number() over (order by coalesce(n2.open_now, true) desc, (s2.covered = v_count) desc, (case when p_sort = 'cheapest' then s2.covered end) desc nulls last,
                                        (case when p_sort = 'cheapest' then s2.total_paise end) nulls last,
                                        coalesce(n2.open_now, true) desc, n2.distance_m, n2.id) rn
            from near n2 join summed s2 on s2.shop_id = n2.id where s2.covered > 0) n
    join summed m on m.shop_id = n.id
   where n.rn <= least(greatest(coalesce(p_limit, 10), 1), 30);
  return v_result;
end;
$$;

revoke all on function
  public.shop_catalogue(uuid, text, text), public.shop_set_stock(uuid, uuid, integer, numeric, boolean, text),
  public.shop_remove_stock(uuid, uuid), public.shop_stock_history(uuid, uuid),
  public.shop_propose_part(uuid, text, text, text), public.shop_my_proposals(uuid),
  public.staff_material_proposals(text), public.staff_decide_part(uuid, text, uuid, text, text),
  public.shops_for_materials(double precision, double precision, jsonb, text, text, integer, boolean)
  from public, anon;
grant execute on function
  public.shop_catalogue(uuid, text, text), public.shop_set_stock(uuid, uuid, integer, numeric, boolean, text),
  public.shop_remove_stock(uuid, uuid), public.shop_stock_history(uuid, uuid),
  public.shop_propose_part(uuid, text, text, text), public.shop_my_proposals(uuid),
  public.staff_material_proposals(text), public.staff_decide_part(uuid, text, uuid, text, text),
  public.shops_for_materials(double precision, double precision, jsonb, text, text, integer, boolean)
  to authenticated;
