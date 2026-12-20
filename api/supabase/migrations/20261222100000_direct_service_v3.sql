-- Direct Service v3: shop products, exact-match search, declined material blocks the job, a local-shop fallback.
--
-- All Direct Service material comes from registered partner shops. A shop lists its own products (brand, model,
-- specifications, photos, price, stock) under a material type. The expert states the need (type, quantity, brand,
-- model, specifications); the search matches it exactly. A product that does not state a requested specification is
-- only "unconfirmed" (the expert must confirm it); a different type is offered only when staff recorded it as an
-- equivalent. Names are never compared.
--
-- If no suitable registered shop can supply a line, the expert may propose a purchase at a local shop that is not a
-- Fixzeo partner. The customer approves BEFORE the purchase, the expert uploads the receipt, and the customer is charged
-- for what was used at the lower of the approved price and the receipt price. No stock, shop order, commission or
-- ledger row is involved, and the bill shows it as its own line.
--
-- A material the customer declines blocks "work done" and cash collection until another option is approved or staff
-- resolve it. The system never creates a fee or a cancellation by itself.

-- ---------------------------------------------------------------------------
-- Shop products
-- ---------------------------------------------------------------------------
alter table public.shop_inventory
  add column name text,
  add column model text check (char_length(model) <= 60),
  add column specs jsonb not null default '{}'::jsonb check (jsonb_typeof(specs) = 'object'),
  add column description text check (char_length(description) <= 500),
  add column photo_paths text[] not null default '{}' check (cardinality(photo_paths) <= 4),
  add column hidden_by_staff boolean not null default false;

update public.shop_inventory i set name = p.name_en from public.parts p where p.id = i.part_id;

create function private.inventory_defaults() returns trigger
language plpgsql security definer set search_path = ''
as $$
begin
  if new.name is null then
    select name_en into new.name from public.parts where id = new.part_id;
  end if;
  return new;
end;
$$;
create trigger shop_inventory_defaults before insert on public.shop_inventory
  for each row execute function private.inventory_defaults();

alter table public.shop_inventory
  alter column name set not null,
  add constraint shop_inventory_name_len check (char_length(name) between 2 and 80);

-- A shop may now list several products of one material type (for example two brands of a fan regulator).
alter table public.shop_inventory drop constraint shop_inventory_shop_id_part_id_key;
create unique index shop_inventory_product_uniq on public.shop_inventory
  (shop_id, part_id, lower(name), lower(coalesce(brand, '')), lower(coalesce(model, ''))) where deleted_at is null;
create index shop_inventory_shop_part_idx on public.shop_inventory (shop_id, part_id) where deleted_at is null;

-- A generic type per trade, used only when the real type is missing (local-shop purchases). No shop lists it.
alter table public.parts add column generic boolean not null default false;
insert into public.parts (code, trade, name_en, name_hi, unit, status, is_active, generic, sort_order)
values ('other_electrical', 'electrical', 'Other material (electrical)', 'अन्य सामग्री (बिजली)', 'piece', 'active', true, true, 9000),
       ('other_plumbing', 'plumbing', 'Other material (plumbing)', 'अन्य सामग्री (प्लंबिंग)', 'piece', 'active', true, true, 9000),
       ('other_carpentry', 'carpentry', 'Other material (carpentry)', 'अन्य सामग्री (बढ़ईगिरी)', 'piece', 'active', true, true, 9000);

-- Staff record that a product of one type can stand in for another. Stored both ways so a lookup is one query.
create table public.part_equivalents (
  part_id uuid not null references public.parts (id) on delete cascade,
  alt_part_id uuid not null references public.parts (id) on delete cascade,
  note text check (char_length(note) <= 200),
  created_by uuid references public.profiles (id),
  created_at timestamptz not null default now(),
  primary key (part_id, alt_part_id),
  check (part_id <> alt_part_id)
);
revoke all on public.part_equivalents from anon, authenticated;
grant select on public.part_equivalents to authenticated;
alter table public.part_equivalents enable row level security;
create policy "Staff read equivalents" on public.part_equivalents for select to authenticated
  using ((select private.is_staff()));

-- ---------------------------------------------------------------------------
-- The need, the decline, the extra line and the local purchase live on the item
-- ---------------------------------------------------------------------------
alter table public.material_request_items
  add column need_brand text check (char_length(need_brand) <= 60),
  add column need_model text check (char_length(need_model) <= 60),
  add column need_specs jsonb not null default '{}'::jsonb check (jsonb_typeof(need_specs) = 'object'),
  add column need_note text check (char_length(need_note) <= 300),
  add column declined_at timestamptz,
  add column declined_inventory_ids uuid[] not null default '{}',
  add column parent_item_id uuid references public.material_request_items (id) on delete restrict,
  add column source text not null default 'partner' check (source in ('partner', 'local')),
  add column local_shop_name text check (char_length(local_shop_name) between 2 and 80),
  add column local_shop_area text check (char_length(local_shop_area) <= 80),
  add column local_product text check (char_length(local_product) between 2 and 80),
  add column local_brand text check (char_length(local_brand) <= 60),
  add column local_model text check (char_length(local_model) <= 60),
  add column local_specs jsonb not null default '{}'::jsonb check (jsonb_typeof(local_specs) = 'object'),
  add column local_reason text check (char_length(local_reason) <= 200),
  add column receipt_path text check (char_length(receipt_path) <= 200),
  add column receipt_amount_paise integer check (receipt_amount_paise > 0),
  add column qty_purchased numeric(10, 2) check (qty_purchased > 0),
  add column purchased_at timestamptz;

-- One extra line per approved line at a time ("I need more of this").
create unique index mri_one_open_extra on public.material_request_items (parent_item_id)
  where parent_item_id is not null and status not in ('cancelled', 'consumed', 'return_verified');

alter table public.material_request_items drop constraint material_request_items_status_check;
alter table public.material_request_items add constraint material_request_items_status_check check (status in (
  'requested', 'awaiting_shop', 'reserved', 'ready', 'issued', 'partially_consumed', 'consumed',
  'return_requested', 'return_received', 'return_verified', 'cancelled', 'disputed', 'approved_local'));
alter table public.material_request_items drop constraint mri_shop_items_have_order;
alter table public.material_request_items add constraint mri_shop_items_have_order check (
  status in ('requested', 'cancelled') or source = 'local' or (order_id is not null and inventory_id is not null));
-- A local line has no shop: its paths are approved_local -> issued (receipt uploaded) -> the usual used states.
insert into private.material_transitions (from_status, to_status) values
  ('requested', 'approved_local'), ('approved_local', 'issued'), ('approved_local', 'cancelled'),
  ('consumed', 'disputed')
on conflict do nothing;

-- A used line is final, with one exception: a LOCAL purchase can still be questioned by the customer until the job is
-- billed (customer_flag_local_purchase checks that), so a fully used local line may move to 'disputed'. Partner (shop)
-- lines stay final: they are settled by the shop's count and have their own dispute path.
create or replace function private.material_item_guard() returns trigger
language plpgsql set search_path = ''
as $$
begin
  if old.status in ('consumed', 'return_verified', 'cancelled')
     and not (old.status = 'consumed' and new.status = 'disputed' and old.source = 'local') then
    raise exception using errcode = 'P0001', message = 'record_is_final';
  end if;
  if new.request_id <> old.request_id or new.part_id <> old.part_id then
    raise exception using errcode = 'P0001', message = 'invalid_change';
  end if;
  if new.status <> old.status
     and not exists (select 1 from private.material_transitions t where t.from_status = old.status and t.to_status = new.status) then
    raise exception using errcode = 'P0001', message = 'invalid_transition';
  end if;
  -- An item may only be issued when both sides counted the same.
  if new.status = 'issued' and old.status <> 'issued' then
    if new.qty_handed is null or new.qty_received is null or new.qty_handed <> new.qty_received or new.qty_handed <= 0
       or new.qty_issued <> new.qty_handed then
      raise exception using errcode = 'P0001', message = 'count_mismatch';
    end if;
  end if;
  return new;
end;
$$;

-- A bill line for what was bought at a local shop. The expert keeps it in full (he paid for it): no Fixzeo share.
alter table public.job_payments
  add column local_materials_paise integer not null default 0 check (local_materials_paise >= 0);
alter table public.job_payments drop constraint job_payments_parts_add_up;
alter table public.job_payments add constraint job_payments_parts_add_up
  check (labour_paise + parts_paise + priority_paise + materials_paise + local_materials_paise = total_paise);

-- ---------------------------------------------------------------------------
-- A material nobody can supply goes to staff. Nothing here charges or pays anyone.
-- ---------------------------------------------------------------------------
create table public.material_blocks (
  id uuid primary key default gen_random_uuid(),
  case_id uuid not null references public.cases (id) on delete restrict,
  job_id uuid references public.jobs (id) on delete restrict,
  raised_by uuid references public.profiles (id),
  reason text not null check (char_length(reason) between 3 and 500),
  status text not null default 'open' check (status in ('open', 'resolved')),
  resolution text check (char_length(resolution) <= 500),
  resolved_by uuid references public.profiles (id),
  resolved_at timestamptz,
  created_at timestamptz not null default now(),
  check ((status = 'resolved') = (resolved_at is not null))
);
create unique index material_blocks_one_open on public.material_blocks (case_id) where status = 'open';
revoke all on public.material_blocks from anon, authenticated;
grant select on public.material_blocks to authenticated;
alter table public.material_blocks enable row level security;
create policy "Staff and the expert read blocks" on public.material_blocks for select to authenticated
  using ((select private.is_staff()) or (select private.is_on_case(case_id)));

-- ---------------------------------------------------------------------------
-- Notifications: the customer is asked to approve, the expert hears the answer
-- ---------------------------------------------------------------------------
alter table public.notifications drop constraint notifications_kind_check;
alter table public.notifications add constraint notifications_kind_check check (kind in (
  'job_offer', 'material_order', 'material_update', 'repair_update', 'business_status',
  'material_approval', 'material_decision'));

-- ---------------------------------------------------------------------------
-- Files: product photos (public to read) and purchase receipts (private)
-- ---------------------------------------------------------------------------
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types) values
  ('shop-products', 'shop-products', true, 3145728, array['image/jpeg', 'image/png', 'image/webp']),
  ('material-receipts', 'material-receipts', false, 5242880, array['image/jpeg', 'image/png', 'image/webp', 'application/pdf'])
on conflict (id) do nothing;

-- A folder name that is not a uuid must deny quietly, not raise: these policies sit beside other buckets' policies.
create function private.safe_uuid(p text) returns uuid
language plpgsql immutable set search_path = ''
as $$
begin
  return p::uuid;
exception when others then
  return null;
end;
$$;
revoke all on function private.safe_uuid(text) from public, anon;
grant execute on function private.safe_uuid(text) to authenticated;

create policy "Shop members upload product photos" on storage.objects for insert to authenticated
  with check (bucket_id = 'shop-products' and (select private.is_shop_member(private.safe_uuid((storage.foldername(name))[1]))));
create policy "Shop members replace product photos" on storage.objects for update to authenticated
  using (bucket_id = 'shop-products' and (select private.is_shop_member(private.safe_uuid((storage.foldername(name))[1]))));
create policy "Shop members delete product photos" on storage.objects for delete to authenticated
  using (bucket_id = 'shop-products' and (select private.is_shop_member(private.safe_uuid((storage.foldername(name))[1]))));
create policy "Everyone reads product photos" on storage.objects for select to anon, authenticated
  using (bucket_id = 'shop-products');

create policy "The expert on the case uploads receipts" on storage.objects for insert to authenticated
  with check (bucket_id = 'material-receipts' and (select private.is_on_case(private.safe_uuid((storage.foldername(name))[1]))));
create policy "The case's parties and staff read receipts" on storage.objects for select to authenticated
  using (bucket_id = 'material-receipts'
         and ((select private.is_staff())
              or (select private.is_on_case(private.safe_uuid((storage.foldername(name))[1])))
              or exists (select 1 from public.cases c
                          where c.id = private.safe_uuid((storage.foldername(name))[1]) and c.customer_id = (select auth.uid()))));

-- ---------------------------------------------------------------------------
-- Matching
-- ---------------------------------------------------------------------------
-- How well a shop product answers a need. exact: every stated attribute matches. unconfirmed: nothing contradicts it,
-- but the shop did not state something the expert asked for (he must confirm it). alternative: staff recorded the
-- product's type as equivalent to the needed type and every attribute is stated and equal. null: not a match.
create function private.match_level(
  p_ipart uuid, p_ibrand text, p_imodel text, p_ispecs jsonb,
  p_wpart uuid, p_wbrand text, p_wmodel text, p_wspecs jsonb
) returns text
language plpgsql stable security definer set search_path = ''
as $$
declare
  v_unconfirmed boolean := false;
  k text;
begin
  if p_wbrand is not null then
    if p_ibrand is null then
      v_unconfirmed := true;
    elsif lower(p_ibrand) <> lower(p_wbrand) then
      return null;
    end if;
  end if;
  if p_wmodel is not null then
    if p_imodel is null then
      v_unconfirmed := true;
    elsif lower(p_imodel) <> lower(p_wmodel) then
      return null;
    end if;
  end if;
  for k in select jsonb_object_keys(coalesce(p_wspecs, '{}'::jsonb)) loop
    if coalesce(p_ispecs, '{}'::jsonb) ? k then
      if lower(p_ispecs ->> k) <> lower(p_wspecs ->> k) then
        return null;
      end if;
    else
      v_unconfirmed := true;
    end if;
  end loop;
  if p_ipart = p_wpart then
    return case when v_unconfirmed then 'unconfirmed' else 'exact' end;
  end if;
  if not v_unconfirmed and exists (select 1 from public.part_equivalents e where e.part_id = p_wpart and e.alt_part_id = p_ipart) then
    return 'alternative';
  end if;
  return null;
end;
$$;
revoke all on function private.match_level(uuid, text, text, jsonb, uuid, text, text, jsonb) from public, anon, authenticated;

-- The best product of one shop for one item (stock first, then exactness, then price). A product the customer already
-- declined for this item is never offered again.
create function private.best_product(p_shop uuid, p_item uuid, p_allow_unconfirmed boolean default true)
returns table (inventory_id uuid, level text, price_paise integer, avail numeric)
language sql stable security definer set search_path = ''
as $$
  select x.id, x.lvl, x.price_paise, x.avail
    from (select i.id, i.price_paise, greatest(i.stock_qty - i.reserved_qty, 0) as avail, it.qty_needed,
                 private.match_level(i.part_id, i.brand, i.model, i.specs, it.part_id, it.need_brand, it.need_model, it.need_specs) as lvl
            from public.material_request_items it
            join public.shop_inventory i on i.shop_id = p_shop and i.deleted_at is null and i.is_available
                                        and not (i.id = any (it.declined_inventory_ids))
           where it.id = p_item) x
   where x.lvl is not null and (p_allow_unconfirmed or x.lvl <> 'unconfirmed')
   order by (x.avail >= x.qty_needed) desc, (case x.lvl when 'exact' then 0 when 'alternative' then 1 else 2 end), x.price_paise, x.id
   limit 1
$$;
revoke all on function private.best_product(uuid, uuid, boolean) from public, anon, authenticated;

create function private.product_level(p_inv uuid, p_item uuid) returns text
language sql stable security definer set search_path = ''
as $$
  select private.match_level(i.part_id, i.brand, i.model, i.specs, it.part_id, it.need_brand, it.need_model, it.need_specs)
    from public.shop_inventory i, public.material_request_items it
   where i.id = p_inv and it.id = p_item and i.deleted_at is null and i.is_available
     and not (i.id = any (it.declined_inventory_ids))
$$;
revoke all on function private.product_level(uuid, uuid) from public, anon, authenticated;

-- A need as the app sends it: brand and model up to 60 characters, a note up to 300, up to ten specifications.
create function private.valid_need(p_need jsonb) returns boolean
language sql immutable set search_path = ''
as $$
  select (coalesce(char_length(p_need ->> 'brand'), 0) <= 60)
     and (coalesce(char_length(p_need ->> 'model'), 0) <= 60)
     and (coalesce(char_length(p_need ->> 'note'), 0) <= 300)
     and (not (p_need ? 'specs') or p_need -> 'specs' = 'null'::jsonb
          or (jsonb_typeof(p_need -> 'specs') = 'object'
              and (select count(*) from jsonb_object_keys(p_need -> 'specs')) <= 10
              and not exists (select 1 from jsonb_each(p_need -> 'specs') s
                               where char_length(s.key) not between 1 and 40 or jsonb_typeof(s.value) <> 'string'
                                  or char_length(s.value #>> '{}') not between 1 and 80)))
$$;
revoke all on function private.valid_need(jsonb) from public, anon, authenticated;

-- Lines the expert has not settled: a proposal waiting for the customer, a declined one, or one that is approved but
-- not yet supplied (waiting for the shop, ready to collect, or for the local-purchase receipt). A line the expert listed
-- and never proposed is not counted: it is dropped at billing, as before.
create function private.mat_unresolved_count(p_case uuid) returns integer
language sql stable security definer set search_path = ''
as $$
  select count(*)::integer
    from public.material_request_items i
    join public.material_requests r on r.id = i.request_id
   where r.case_id = p_case
     and (i.status in ('awaiting_shop', 'reserved', 'ready', 'approved_local')
          or (i.status = 'requested' and (i.proposed_at is not null or i.declined_at is not null)))
$$;
revoke all on function private.mat_unresolved_count(uuid) from public, anon, authenticated;


-- ---------------------------------------------------------------------------
-- Search: products per shop around the customer's address (same ranking as v2)
-- ---------------------------------------------------------------------------
-- p_items: [{part_id, qty, item_id?, brand?, model?, specs?}]. With an item_id of this booking the need is read from the
-- item itself (and products the customer declined for it are left out).
create or replace function private.shop_options(
  p_case uuid, p_anchor extensions.geography, p_pro extensions.geography, p_pincode text, p_items jsonb,
  p_sort text, p_include_closed boolean, p_limit integer, p_exclude uuid[]
) returns jsonb
language plpgsql stable security definer set search_path = ''
as $$
declare
  v_count integer;
  v_result jsonb;
  v_pen numeric := coalesce((select value::numeric from private.settings where key = 'material_penalty_paise_per_km'), 2000);
  v_req uuid := (select r.id from public.material_requests r where r.case_id = p_case);
begin
  select count(distinct e ->> 'part_id') into v_count from jsonb_array_elements(p_items) e;

  with want as (
    select (e ->> 'part_id')::uuid as part_id, (e ->> 'qty')::numeric as qty,
           coalesce(it.need_brand, nullif(btrim(e ->> 'brand'), '')) as brand,
           coalesce(it.need_model, nullif(btrim(e ->> 'model'), '')) as model,
           case when it.id is not null then it.need_specs
                when private.valid_need(e) and jsonb_typeof(e -> 'specs') = 'object' then e -> 'specs'
                else '{}'::jsonb end as specs,
           coalesce(it.declined_inventory_ids, '{}'::uuid[]) as declined
      from jsonb_array_elements(p_items) e
      left join public.material_request_items it
        on it.id = nullif(e ->> 'item_id', '')::uuid and it.request_id = v_req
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
  ), cand as (
    select n.id as shop_id, w.part_id as want_part, w.qty,
           i.id as inventory_id, i.name as product_name, i.brand as product_brand, i.model as product_model,
           i.specs as product_specs, i.photo_paths, i.price_paise,
           greatest(i.stock_qty - i.reserved_qty, 0) as avail,
           private.match_level(i.part_id, i.brand, i.model, i.specs, w.part_id, w.brand, w.model, w.specs) as lvl
      from near n
      cross join want w
      join public.shop_inventory i
        on i.shop_id = n.id and i.deleted_at is null and i.is_available
       and not (i.id = any (w.declined))
       and (i.part_id = w.part_id
            or i.part_id in (select e2.alt_part_id from public.part_equivalents e2 where e2.part_id = w.part_id))
  ), good as (
    select c.*, row_number() over (partition by c.shop_id, c.want_part
                                   order by (c.avail >= c.qty) desc,
                                            (case c.lvl when 'exact' then 0 when 'alternative' then 1 else 2 end),
                                            c.price_paise, c.inventory_id) as rn
      from cand c where c.lvl is not null
  ), lines as (
    select n.id as shop_id, w.part_id, w.qty, g.inventory_id, g.price_paise, coalesce(g.avail, 0) as available_qty,
           coalesce(g.avail >= w.qty, false) as enough, g.lvl, g.product_name, g.product_brand, g.product_model,
           g.product_specs, g.photo_paths,
           (select jsonb_agg(jsonb_build_object(
                     'inventory_id', g2.inventory_id, 'name', g2.product_name, 'brand', g2.product_brand,
                     'model', g2.product_model, 'specs', g2.product_specs, 'photo', g2.photo_paths[1],
                     'price_paise', g2.price_paise, 'available_qty', g2.avail, 'enough', g2.avail >= g2.qty,
                     'match', g2.lvl) order by g2.rn)
              from good g2 where g2.shop_id = n.id and g2.want_part = w.part_id and g2.rn <= 5) as products
      from near n
      cross join want w
      left join good g on g.shop_id = n.id and g.want_part = w.part_id and g.rn = 1
  ), summed as (
    select shop_id,
           jsonb_agg(jsonb_build_object(
                       'part_id', part_id, 'qty', qty, 'price_paise', price_paise, 'available_qty', available_qty,
                       'enough', enough, 'inventory_id', inventory_id, 'product_name', product_name,
                       'brand', product_brand, 'model', product_model, 'specs', product_specs,
                       'photo', photo_paths[1], 'match', lvl, 'products', coalesce(products, '[]'::jsonb))
                     order by part_id) as lines,
           count(*) filter (where enough) as covered,
           coalesce(sum(round(price_paise * qty)) filter (where enough), 0)::bigint as total_paise,
           coalesce(bool_and(enough and lvl in ('exact', 'alternative')), false) as suitable,
           coalesce(bool_or(enough and lvl = 'unconfirmed'), false) as needs_confirmation
      from lines group by shop_id
  ), ranked as (
    select n.*, m.lines, m.covered, m.total_paise, m.suitable, m.needs_confirmation, (m.covered = v_count) as all_covered,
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
           'suitable', (o.all_covered and o.suitable), 'needs_confirmation', o.needs_confirmation,
           'recommended', (o.best_rn = 1 and o.all_covered and o.suitable and coalesce(o.open_now, true)),
           'fulfilment_options', case when o.delivers and private.delivery_enabled() then jsonb_build_array('pickup', 'delivery') else jsonb_build_array('pickup') end
         ) order by o.show_rn), '[]'::jsonb)
    into v_result
    from ordered o
   where o.show_rn <= least(greatest(coalesce(p_limit, 10), 1), 30);
  return v_result;
end;
$$;

-- ---------------------------------------------------------------------------
-- The expert states the need (type, quantity, brand, model, specifications, note)
-- ---------------------------------------------------------------------------
-- (the patched definition of pro_request_materials follows in the generated part)

-- ---------------------------------------------------------------------------
-- Propose a shop and a product. The customer approves before anything is ordered.
-- ---------------------------------------------------------------------------
drop function public.pro_propose_shop(uuid, uuid, uuid[], text);
create function public.pro_propose_shop(
  p_request_id uuid, p_shop_id uuid, p_item_ids uuid[] default null, p_fulfilment text default 'pickup',
  p_picks jsonb default null, p_confirm boolean default false)
returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  v_req public.material_requests;
  v_case public.cases;
  v_ids uuid[];
  v_total bigint := 0;
  v_inv uuid;
  v_lvl text;
  v_price integer;
  v_free numeric;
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

  for r in select i.id as item_id, i.qty_needed from public.material_request_items i where i.id = any (v_ids) loop
    v_inv := (select (e ->> 'inventory_id')::uuid from jsonb_array_elements(coalesce(p_picks, '[]'::jsonb)) e
               where (e ->> 'item_id')::uuid = r.item_id limit 1);
    if v_inv is null then
      select b.inventory_id, b.level into v_inv, v_lvl from private.best_product(p_shop_id, r.item_id) b;
      if v_inv is null then
        raise exception using errcode = 'P0001', message = 'out_of_stock';
      end if;
    else
      if not exists (select 1 from public.shop_inventory x where x.id = v_inv and x.shop_id = p_shop_id) then
        raise exception using errcode = 'P0001', message = 'invalid_items';
      end if;
      v_lvl := private.product_level(v_inv, r.item_id);
      if v_lvl is null then
        raise exception using errcode = 'P0001', message = 'product_not_suitable';
      end if;
    end if;
    select x.price_paise, x.stock_qty - x.reserved_qty into v_price, v_free from public.shop_inventory x where x.id = v_inv;
    if v_free < r.qty_needed then
      raise exception using errcode = 'P0001', message = 'out_of_stock';
    end if;
    if v_lvl = 'unconfirmed' and not coalesce(p_confirm, false) then
      raise exception using errcode = 'P0001', message = 'confirm_product';
    end if;
    update public.material_request_items
       set proposed_shop_id = p_shop_id, proposed_inventory_id = v_inv, proposed_unit_price_paise = v_price,
           proposed_fulfilment = p_fulfilment, proposed_at = now(),
           source = 'partner', local_shop_name = null, local_shop_area = null, local_product = null, local_reason = null
     where id = r.item_id;
    v_total := v_total + round(v_price * r.qty_needed)::bigint;
  end loop;
  return jsonb_build_object('shop_id', p_shop_id, 'items', cardinality(v_ids), 'total_paise', v_total, 'fulfilment', p_fulfilment);
end;
$$;
revoke all on function public.pro_propose_shop(uuid, uuid, uuid[], text, jsonb, boolean) from public, anon;
grant execute on function public.pro_propose_shop(uuid, uuid, uuid[], text, jsonb, boolean) to authenticated;

-- After a shop declines or times out the next best product is proposed (the customer still approves). Only exact or
-- staff-recorded alternative products are proposed on their own.
create or replace function private.mat_repropose(p_item uuid)
returns void
language plpgsql security definer set search_path = ''
as $$
declare
  v public.material_request_items;
  v_case public.cases;
  v_home public.homes;
  v_pro uuid;
  v_pick jsonb;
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
                                 jsonb_build_array(jsonb_build_object('part_id', v.part_id, 'qty', v.qty_needed, 'item_id', v.id)),
                                 'best', false, 1, v_exclude);
  if jsonb_array_length(v_pick) = 0 or not (v_pick -> 0 ->> 'all_covered')::boolean
     or not (v_pick -> 0 ->> 'suitable')::boolean then
    return;
  end if;
  update public.material_request_items
     set proposed_shop_id = (v_pick -> 0 ->> 'shop_id')::uuid,
         proposed_inventory_id = (v_pick -> 0 -> 'lines' -> 0 ->> 'inventory_id')::uuid,
         proposed_unit_price_paise = (v_pick -> 0 -> 'lines' -> 0 ->> 'price_paise')::integer,
         proposed_fulfilment = 'pickup', proposed_at = now()
   where id = p_item;
end;
$$;

-- What the customer sees: the products and shops that could replace a proposal. No phone or address.
-- (patched definition of customer_material_options follows in the generated part)

-- ---------------------------------------------------------------------------
-- What the apps read for each line
-- ---------------------------------------------------------------------------
create or replace function private.mat_items_json(p_request uuid, p_contact boolean)
returns jsonb
language sql stable security definer set search_path = ''
as $$
  select coalesce(jsonb_agg(jsonb_build_object(
      'id', i.id, 'part_id', i.part_id, 'name_en', p.name_en, 'name_hi', p.name_hi, 'unit', p.unit,
      'status', i.status, 'extra', i.extra,
      'qty_needed', i.qty_needed, 'qty_confirmed', i.qty_confirmed, 'qty_handed', i.qty_handed,
      'qty_received', i.qty_received, 'qty_issued', i.qty_issued, 'qty_consumed', i.qty_consumed,
      'qty_return_sent', i.qty_return_sent, 'qty_return_received', i.qty_return_received,
      'est_unit_price_paise', i.est_unit_price_paise, 'issue_price_paise', i.issue_price_paise,
      'approved_unit_price_paise', i.approved_unit_price_paise, 'approved_qty', i.approved_qty,
      'approval_needed', (i.extra and i.approved_qty is null and i.status in ('requested', 'awaiting_shop'))
                         or (i.status = 'requested' and i.proposed_at is not null),
      'proposal_pending', i.status = 'requested' and i.proposed_at is not null,
      'blocked', i.status = 'requested' and i.proposed_at is null and i.declined_at is not null,
      'proposed_shop_id', i.proposed_shop_id, 'proposed_shop_name', ps.name,
      'proposed_unit_price_paise', i.proposed_unit_price_paise,
      'proposed_total_paise', case when i.proposed_unit_price_paise is not null then round(i.proposed_unit_price_paise * i.qty_needed)::bigint end,
      'proposed_fulfilment', i.proposed_fulfilment, 'proposed_shop_delivers', ps.delivers,
      'fulfilment', o.fulfilment
    ) || jsonb_build_object(
      'order_id', i.order_id, 'shop_id', o.shop_id, 'shop_name', s.name,
      'shop_address', case when p_contact then s.address end, 'shop_phone', case when p_contact then s.phone end,
      'reserve_until', o.reserve_until,
      'own_shop', coalesce(o.own_shop, false),
      'respond_by', case when i.status = 'awaiting_shop' and i.routed_at is not null
                         then i.routed_at + make_interval(mins => coalesce((select value::integer from private.settings
                                                                             where key = 'material_shop_response_minutes'), 0)) end,
      'shop_declined', cardinality(i.excluded_shops) > 0,
      'excluded_shop_ids', case when p_contact then to_jsonb(i.excluded_shops) end
    ) || jsonb_build_object(
      'need_brand', i.need_brand, 'need_model', i.need_model, 'need_specs', i.need_specs, 'need_note', i.need_note,
      'product_name', coalesce(i.local_product, pr.name), 'product_brand', coalesce(i.local_brand, pr.brand),
      'product_model', coalesce(i.local_model, pr.model),
      'product_specs', case when i.source = 'local' then i.local_specs else coalesce(pr.specs, '{}'::jsonb) end,
      'product_photo', pr.photo_paths[1],
      'source', i.source, 'local_shop_name', i.local_shop_name, 'local_shop_area', i.local_shop_area,
      'local_product', i.local_product, 'local_reason', i.local_reason,
      'receipt_path', i.receipt_path, 'receipt_amount_paise', i.receipt_amount_paise, 'qty_purchased', i.qty_purchased,
      'parent_item_id', i.parent_item_id
    ) order by i.created_at, i.id), '[]'::jsonb)
  from public.material_request_items i
  join public.parts p on p.id = i.part_id
  left join public.procurement_orders o on o.id = i.order_id
  left join public.shops s on s.id = o.shop_id
  left join public.shops ps on ps.id = i.proposed_shop_id
  left join public.shop_inventory pr on pr.id = coalesce(i.inventory_id, i.proposed_inventory_id)
  where i.request_id = p_request
$$;


-- ---------------------------------------------------------------------------
-- Shop dashboard: the shop manages its own products
-- ---------------------------------------------------------------------------
-- Errors: not_found, invalid_step (shop not active, or the product is hidden by staff / reserved), invalid_part,
-- invalid_product, invalid_price, invalid_stock, invalid_photos, product_exists.
create function public.shop_save_product(
  p_shop_id uuid, p_inventory_id uuid, p_part_id uuid, p_name text, p_brand text, p_model text,
  p_specs jsonb, p_description text, p_price_paise integer, p_stock_qty numeric, p_available boolean default true)
returns uuid
language plpgsql security definer set search_path = ''
as $$
declare
  v_status text;
  v_inv public.shop_inventory;
  v_name text := btrim(coalesce(p_name, ''));
  v_brand text := nullif(btrim(coalesce(p_brand, '')), '');
  v_model text := nullif(btrim(coalesce(p_model, '')), '');
  v_desc text := nullif(btrim(coalesce(p_description, '')), '');
  v_specs jsonb := coalesce(p_specs, '{}'::jsonb);
begin
  if not private.is_shop_member(p_shop_id) then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  select status into v_status from public.shops where id = p_shop_id and 'parts' = any (abilities);
  if v_status is distinct from 'active' then
    raise exception using errcode = 'P0001', message = 'invalid_step';
  end if;
  if not exists (select 1 from public.parts where id = p_part_id and status = 'active' and is_active and not generic) then
    raise exception using errcode = 'P0001', message = 'invalid_part';
  end if;
  if char_length(v_name) not between 2 and 80 or char_length(coalesce(v_brand, '')) > 60 or char_length(coalesce(v_model, '')) > 60
     or char_length(coalesce(v_desc, '')) > 500 or jsonb_typeof(v_specs) <> 'object'
     or not private.valid_need(jsonb_build_object('specs', v_specs)) then
    raise exception using errcode = 'P0001', message = 'invalid_product';
  end if;
  if p_price_paise is null or p_price_paise < 1 or p_price_paise > 10000000 then
    raise exception using errcode = 'P0001', message = 'invalid_price';
  end if;
  if p_stock_qty is null or p_stock_qty < 0 or p_stock_qty > 100000 or p_available is null then
    raise exception using errcode = 'P0001', message = 'invalid_stock';
  end if;

  if p_inventory_id is null then
    insert into public.shop_inventory (shop_id, part_id, name, brand, model, specs, description, price_paise, stock_qty, is_available)
    values (p_shop_id, p_part_id, v_name, v_brand, v_model, v_specs, v_desc, p_price_paise, p_stock_qty, p_available)
    returning * into v_inv;
    return v_inv.id;
  end if;

  select * into v_inv from public.shop_inventory where id = p_inventory_id and shop_id = p_shop_id and deleted_at is null for update;
  if not found then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  if v_inv.hidden_by_staff or v_inv.part_id <> p_part_id then
    raise exception using errcode = 'P0001', message = 'invalid_step';
  end if;
  if p_stock_qty < v_inv.reserved_qty then
    raise exception using errcode = 'P0001', message = 'invalid_stock';
  end if;
  perform set_config('app.inv_kind', case when p_stock_qty > v_inv.stock_qty then 'stock_in' else 'adjust' end, true);
  update public.shop_inventory
     set name = v_name, brand = v_brand, model = v_model, specs = v_specs, description = v_desc,
         price_paise = p_price_paise, stock_qty = p_stock_qty, is_available = p_available
   where id = v_inv.id;
  perform set_config('app.inv_kind', '', true);
  return v_inv.id;
exception when unique_violation then
  raise exception using errcode = 'P0001', message = 'product_exists';
end;
$$;

-- Photos of a product: up to four files the app has just uploaded into <shop id>/ of the shop-products bucket.
create function public.shop_set_product_photos(p_shop_id uuid, p_inventory_id uuid, p_paths text[])
returns void
language plpgsql security definer set search_path = ''
as $$
declare
  v_prefix text := p_shop_id::text || '/';
begin
  if not private.is_shop_member(p_shop_id)
     or not exists (select 1 from public.shop_inventory where id = p_inventory_id and shop_id = p_shop_id and deleted_at is null) then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  if p_paths is null or cardinality(p_paths) > 4
     or exists (select 1 from unnest(p_paths) x where left(x, char_length(v_prefix)) <> v_prefix or char_length(x) > 200) then
    raise exception using errcode = 'P0001', message = 'invalid_photos';
  end if;
  update public.shop_inventory set photo_paths = p_paths where id = p_inventory_id;
end;
$$;

create function public.shop_products(p_shop_id uuid, p_query text default null)
returns jsonb
language plpgsql stable security definer set search_path = ''
as $$
declare
  v_q text := nullif(btrim(coalesce(p_query, '')), '');
begin
  if not private.is_shop_member(p_shop_id) then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  return coalesce((
    select jsonb_agg(jsonb_build_object(
             'id', i.id, 'part_id', i.part_id, 'part_name_en', p.name_en, 'part_name_hi', p.name_hi,
             'trade', p.trade::text, 'unit', p.unit, 'name', i.name, 'brand', i.brand, 'model', i.model,
             'specs', i.specs, 'description', i.description, 'photo_paths', to_jsonb(i.photo_paths),
             'price_paise', i.price_paise, 'stock_qty', i.stock_qty, 'reserved_qty', i.reserved_qty,
             'is_available', i.is_available, 'hidden_by_staff', i.hidden_by_staff) order by p.name_en, i.name, i.id)
      from public.shop_inventory i join public.parts p on p.id = i.part_id
     where i.shop_id = p_shop_id and i.deleted_at is null
       and (v_q is null or i.name ilike '%' || v_q || '%' or p.name_en ilike '%' || v_q || '%' or coalesce(i.brand, '') ilike '%' || v_q || '%')
     limit 300), '[]'::jsonb);
end;
$$;

create function public.shop_remove_product(p_shop_id uuid, p_inventory_id uuid)
returns void
language plpgsql security definer set search_path = ''
as $$
declare
  v_inv public.shop_inventory;
begin
  if not private.is_shop_member(p_shop_id) then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  select * into v_inv from public.shop_inventory where id = p_inventory_id and shop_id = p_shop_id and deleted_at is null for update;
  if not found then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  if v_inv.reserved_qty > 0 then
    raise exception using errcode = 'P0001', message = 'invalid_step';
  end if;
  update public.shop_inventory set deleted_at = now(), is_available = false where id = v_inv.id;
end;
$$;

create function public.shop_product_history(p_shop_id uuid, p_inventory_id uuid)
returns jsonb
language plpgsql stable security definer set search_path = ''
as $$
begin
  if not private.is_shop_member(p_shop_id)
     or not exists (select 1 from public.shop_inventory where id = p_inventory_id and shop_id = p_shop_id) then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  return jsonb_build_object(
    'prices', coalesce((select jsonb_agg(jsonb_build_object('old_price_paise', old_price_paise, 'new_price_paise', new_price_paise, 'at', created_at) order by id desc)
          from (select * from public.material_price_history where inventory_id = p_inventory_id order by id desc limit 30) h), '[]'::jsonb),
    'moves', coalesce((select jsonb_agg(jsonb_build_object('kind', kind, 'stock_delta', stock_delta, 'reserved_delta', reserved_delta,
                                                          'stock_after', stock_after, 'at', created_at) order by id desc)
          from (select * from public.inventory_transactions where inventory_id = p_inventory_id order by id desc limit 30) t), '[]'::jsonb));
end;
$$;

-- Accept or reject a whole order in one step (each item still goes through the same checks as a single confirmation).
create function public.shop_accept_order(p_order_id uuid)
returns void
language plpgsql security definer set search_path = ''
as $$
declare
  v_shop uuid;
  r record;
  v_any boolean := false;
begin
  select shop_id into v_shop from public.procurement_orders where id = p_order_id;
  if not found or not private.is_shop_member(v_shop) then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  for r in select id, coalesce(approved_qty, qty_needed) as q from public.material_request_items
            where order_id = p_order_id and status = 'awaiting_shop' order by created_at, id loop
    perform public.shop_confirm_item(r.id, r.q);
    v_any := true;
  end loop;
  if not v_any then
    raise exception using errcode = 'P0001', message = 'invalid_step';
  end if;
end;
$$;

create function public.shop_reject_order(p_order_id uuid)
returns void
language plpgsql security definer set search_path = ''
as $$
declare
  v_shop uuid;
  r record;
  v_any boolean := false;
begin
  select shop_id into v_shop from public.procurement_orders where id = p_order_id;
  if not found or not private.is_shop_member(v_shop) then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  for r in select id from public.material_request_items where order_id = p_order_id and status = 'awaiting_shop' order by created_at, id loop
    perform public.shop_decline_item(r.id);
    v_any := true;
  end loop;
  if not v_any then
    raise exception using errcode = 'P0001', message = 'invalid_step';
  end if;
end;
$$;

-- ---------------------------------------------------------------------------
-- Staff: moderate products, record equivalents, resolve blocked cases, audit local purchases
-- ---------------------------------------------------------------------------
create function public.staff_products(p_shop_id uuid default null, p_query text default null)
returns jsonb
language plpgsql stable security definer set search_path = ''
as $$
declare
  v_q text := nullif(btrim(coalesce(p_query, '')), '');
begin
  if not private.is_staff() then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  return coalesce((
    select jsonb_agg(jsonb_build_object(
             'id', i.id, 'shop_id', i.shop_id, 'shop_name', s.name, 'part_name', p.name_en, 'name', i.name, 'brand', i.brand,
             'model', i.model, 'price_paise', i.price_paise, 'stock_qty', i.stock_qty, 'is_available', i.is_available,
             'hidden_by_staff', i.hidden_by_staff) order by s.name, i.name, i.id)
      from public.shop_inventory i join public.shops s on s.id = i.shop_id join public.parts p on p.id = i.part_id
     where i.deleted_at is null and (p_shop_id is null or i.shop_id = p_shop_id)
       and (v_q is null or i.name ilike '%' || v_q || '%' or coalesce(i.brand, '') ilike '%' || v_q || '%')
     limit 300), '[]'::jsonb);
end;
$$;

-- Hide a product from every search (the shop cannot show it again) or release it. Existing reservations stand.
create function public.staff_hide_product(p_inventory_id uuid, p_hide boolean)
returns void
language plpgsql security definer set search_path = ''
as $$
begin
  if not private.is_staff() then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  if p_hide is null then
    raise exception using errcode = 'P0001', message = 'invalid_step';
  end if;
  update public.shop_inventory
     set hidden_by_staff = p_hide, is_available = case when p_hide then false else is_available end
   where id = p_inventory_id and deleted_at is null;
  if not found then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
end;
$$;

create function public.staff_set_equivalent(p_part uuid, p_alt uuid, p_on boolean default true, p_note text default null)
returns void
language plpgsql security definer set search_path = ''
as $$
begin
  if not private.is_staff() then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  if p_part is null or p_alt is null or p_part = p_alt or p_on is null
     or not exists (select 1 from public.parts where id = p_part and status = 'active' and not generic)
     or not exists (select 1 from public.parts where id = p_alt and status = 'active' and not generic)
     or char_length(coalesce(p_note, '')) > 200 then
    raise exception using errcode = 'P0001', message = 'invalid_part';
  end if;
  if p_on then
    insert into public.part_equivalents (part_id, alt_part_id, note, created_by)
    values (p_part, p_alt, p_note, auth.uid()), (p_alt, p_part, p_note, auth.uid())
    on conflict do nothing;
  else
    delete from public.part_equivalents where (part_id, alt_part_id) in ((p_part, p_alt), (p_alt, p_part));
  end if;
end;
$$;

create function public.staff_equivalents()
returns jsonb
language plpgsql stable security definer set search_path = ''
as $$
begin
  if not private.is_staff() then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  return coalesce((
    select jsonb_agg(jsonb_build_object('part_id', e.part_id, 'part_name', a.name_en, 'alt_part_id', e.alt_part_id,
                                       'alt_name', b.name_en, 'note', e.note) order by a.name_en, b.name_en)
      from public.part_equivalents e
      join public.parts a on a.id = e.part_id join public.parts b on b.id = e.alt_part_id
     where e.part_id < e.alt_part_id), '[]'::jsonb);
end;
$$;

revoke all on function
  public.shop_save_product(uuid, uuid, uuid, text, text, text, jsonb, text, integer, numeric, boolean),
  public.shop_set_product_photos(uuid, uuid, text[]), public.shop_products(uuid, text),
  public.shop_remove_product(uuid, uuid), public.shop_product_history(uuid, uuid),
  public.shop_accept_order(uuid), public.shop_reject_order(uuid),
  public.staff_products(uuid, text), public.staff_hide_product(uuid, boolean),
  public.staff_set_equivalent(uuid, uuid, boolean, text), public.staff_equivalents()
  from public, anon;
grant execute on function
  public.shop_save_product(uuid, uuid, uuid, text, text, text, jsonb, text, integer, numeric, boolean),
  public.shop_set_product_photos(uuid, uuid, text[]), public.shop_products(uuid, text),
  public.shop_remove_product(uuid, uuid), public.shop_product_history(uuid, uuid),
  public.shop_accept_order(uuid), public.shop_reject_order(uuid),
  public.staff_products(uuid, text), public.staff_hide_product(uuid, boolean),
  public.staff_set_equivalent(uuid, uuid, boolean, text), public.staff_equivalents()
  to authenticated;


-- ---------------------------------------------------------------------------
-- A material the expert has not settled blocks "work done" (Direct Service only)
-- ---------------------------------------------------------------------------
create function private.jobs_materials_gate() returns trigger
language plpgsql security definer set search_path = ''
as $$
begin
  if new.status = 'work_done' and old.status is distinct from 'work_done'
     and exists (select 1 from public.cases c where c.id = new.case_id and c.job_type = 'quick_fix')
     and private.mat_unresolved_count(new.case_id) > 0 then
    raise exception using errcode = 'P0001', message = 'materials_pending';
  end if;
  return new;
end;
$$;
create trigger jobs_materials_gate before update of status on public.jobs
  for each row execute function private.jobs_materials_gate();

-- "No acceptable option": nothing the customer accepts and nobody who can supply it. The case goes to staff. Nothing is
-- charged or paid by the system.
create function public.pro_no_material_option(p_job_id uuid, p_reason text)
returns uuid
language plpgsql security definer set search_path = ''
as $$
declare
  v_job public.jobs;
  v_reason text := btrim(coalesce(p_reason, ''));
  v_id uuid;
begin
  select * into v_job from public.jobs where id = p_job_id;
  if not found or not private.is_on_case(v_job.case_id) then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  if not exists (select 1 from public.cases c where c.id = v_job.case_id and c.job_type = 'quick_fix')
     or private.mat_unresolved_count(v_job.case_id) = 0 or char_length(v_reason) not between 3 and 500 then
    raise exception using errcode = 'P0001', message = 'invalid_step';
  end if;
  insert into public.material_blocks (case_id, job_id, raised_by, reason)
  values (v_job.case_id, v_job.id, auth.uid(), v_reason)
  on conflict (case_id) where status = 'open' do nothing
  returning id into v_id;
  if v_id is null then
    select id into v_id from public.material_blocks where case_id = v_job.case_id and status = 'open';
  end if;
  return v_id;
end;
$$;

create function public.staff_material_blocks(p_status text default 'open')
returns jsonb
language plpgsql stable security definer set search_path = ''
as $$
begin
  if not private.is_staff() then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  return coalesce((
    select jsonb_agg(jsonb_build_object(
             'id', b.id, 'case_id', b.case_id, 'job_id', b.job_id, 'reason', b.reason, 'status', b.status,
             'resolution', b.resolution, 'created_at', b.created_at, 'resolved_at', b.resolved_at,
             'title', c.title, 'trade', c.trade::text, 'pro_name', pr.full_name,
             'lines', (select coalesce(jsonb_agg(jsonb_build_object('item_id', i.id, 'part_name', p.name_en, 'status', i.status,
                                                                     'qty', i.qty_needed, 'declined', i.declined_at is not null) order by i.created_at), '[]'::jsonb)
                         from public.material_request_items i join public.material_requests r on r.id = i.request_id
                         join public.parts p on p.id = i.part_id
                        where r.case_id = b.case_id and i.status in ('requested', 'awaiting_shop', 'reserved', 'ready', 'approved_local'))
           ) order by b.created_at)
      from public.material_blocks b
      join public.cases c on c.id = b.case_id
      left join public.pros pr on pr.id = (select j.pro_id from public.jobs j where j.id = b.job_id)
     where p_status is null or b.status = p_status), '[]'::jsonb);
end;
$$;

-- Staff decide by hand: drop the lines nobody can supply (the job may then finish) or just close the item.
create function public.staff_resolve_material_block(p_id uuid, p_action text, p_note text)
returns void
language plpgsql security definer set search_path = ''
as $$
declare
  v public.material_blocks;
  v_note text := btrim(coalesce(p_note, ''));
  r record;
begin
  if not private.is_staff() then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  select * into v from public.material_blocks where id = p_id for update;
  if not found or v.status <> 'open' or p_action not in ('cancel_lines', 'dismiss') or char_length(v_note) not between 3 and 500 then
    raise exception using errcode = 'P0001', message = 'invalid_step';
  end if;
  if p_action = 'cancel_lines' then
    for r in select i.id, i.status from public.material_request_items i join public.material_requests q on q.id = i.request_id
              where q.case_id = v.case_id and i.status in ('requested', 'awaiting_shop', 'reserved', 'ready', 'approved_local')
              order by i.created_at for update of i loop
      if r.status in ('requested', 'approved_local') then
        update public.material_request_items set status = 'cancelled', proposed_shop_id = null, proposed_inventory_id = null,
               proposed_unit_price_paise = null, proposed_fulfilment = null, proposed_at = null where id = r.id;
      else
        perform private.mat_release(r.id, 'cancelled');
      end if;
    end loop;
  end if;
  update public.material_blocks
     set status = 'resolved', resolution = p_action || ': ' || v_note, resolved_by = auth.uid(), resolved_at = now()
   where id = p_id;
end;
$$;

-- ---------------------------------------------------------------------------
-- More of an approved material: a new line that goes through the same proposal and approval
-- ---------------------------------------------------------------------------
create function public.pro_request_more(p_item_id uuid, p_qty numeric)
returns uuid
language plpgsql security definer set search_path = ''
as $$
declare
  v public.material_request_items;
  v_req public.material_requests;
  v_id uuid;
begin
  select * into v from public.material_request_items where id = p_item_id for update;
  if not found then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  select * into v_req from public.material_requests where id = v.request_id for update;
  if not private.is_on_case(v_req.case_id) then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  if not exists (select 1 from public.cases c where c.id = v_req.case_id and c.job_type = 'quick_fix')
     or v_req.status <> 'open' or v.approved_qty is null
     or v.status not in ('awaiting_shop', 'reserved', 'ready', 'issued', 'partially_consumed', 'approved_local') then
    raise exception using errcode = 'P0001', message = 'invalid_step';
  end if;
  if p_qty is null or p_qty <= 0 or p_qty > 1000 then
    raise exception using errcode = 'P0001', message = 'invalid_qty';
  end if;
  if exists (select 1 from public.material_request_items x where x.parent_item_id = coalesce(v.parent_item_id, v.id)
                and x.status not in ('cancelled', 'consumed', 'return_verified')) then
    raise exception using errcode = 'P0001', message = 'invalid_items';
  end if;
  insert into public.material_request_items (request_id, part_id, qty_needed, est_unit_price_paise, extra, need_brand, need_model,
                                             need_specs, need_note, parent_item_id)
  values (v.request_id, v.part_id, p_qty, v.est_unit_price_paise, false, v.need_brand, v.need_model, v.need_specs,
          v.need_note, coalesce(v.parent_item_id, v.id))
  returning id into v_id;
  return v_id;
end;
$$;

-- ---------------------------------------------------------------------------
-- Alerts: the customer is asked to approve, the expert hears the decision. One alert per proposal.
-- ---------------------------------------------------------------------------
create function private.trg_notify_material_flow() returns trigger
language plpgsql security definer set search_path = ''
as $$
declare
  v_case uuid;
  v_cust uuid;
  v_pro uuid;
  v_tx text := txid_current()::text;
begin
  select r.case_id, c.customer_id, j.pro_id into v_case, v_cust, v_pro
    from public.material_requests r
    join public.cases c on c.id = r.case_id
    left join public.jobs j on j.id = r.job_id
   where r.id = new.request_id;
  if new.status = 'requested' and new.proposed_at is not null and old.proposed_at is distinct from new.proposed_at then
    perform private.notify(v_cust, 'material_approval', jsonb_build_object('case_id', v_case, 'source', new.source),
                           'ma:' || v_case::text || ':' || v_tx);
  elsif old.status = 'requested' and old.proposed_at is not null and new.status in ('awaiting_shop', 'approved_local') then
    perform private.notify(v_pro, 'material_decision', jsonb_build_object('case_id', v_case, 'result', 'approved', 'source', new.source),
                           'md:' || v_case::text || ':ok:' || v_tx);
  elsif new.declined_at is not null and old.declined_at is distinct from new.declined_at then
    perform private.notify(v_pro, 'material_decision', jsonb_build_object('case_id', v_case, 'result', 'declined', 'source', old.source),
                           'md:' || v_case::text || ':no:' || v_tx);
  end if;
  return null;
end;
$$;
create trigger material_items_flow_notify after update of status, proposed_at, declined_at on public.material_request_items
  for each row execute function private.trg_notify_material_flow();

revoke all on function public.pro_no_material_option(uuid, text), public.staff_material_blocks(text),
  public.staff_resolve_material_block(uuid, text, text), public.pro_request_more(uuid, numeric) from public, anon;
grant execute on function public.pro_no_material_option(uuid, text), public.staff_material_blocks(text),
  public.staff_resolve_material_block(uuid, text, text), public.pro_request_more(uuid, numeric) to authenticated;


-- ---------------------------------------------------------------------------
-- Local non-registered shop fallback ("Local Shop Purchase - Not a Fixzeo Partner")
-- ---------------------------------------------------------------------------
-- Allowed only when no registered shop can supply the line: active, open, serves the customer's address, enough stock.
-- A shop with an exact (or staff-recorded alternative) product blocks it, and so does a shop whose product the expert
-- still has to verify (an unconfirmed match): the expert either confirms and proposes it, or states that the shop cannot
-- supply a suitable product (pro_shop_cannot_supply), which leaves that shop out. Shops that already declined and
-- products the customer already declined are left out. The server decides, not the app.
create function private.local_fallback_ok(p_item uuid) returns boolean
language plpgsql stable security definer set search_path = ''
as $$
declare
  v public.material_request_items;
  v_case public.cases;
  v_home public.homes;
  v_pick jsonb;
begin
  select * into v from public.material_request_items where id = p_item;
  select c.* into v_case from public.cases c join public.material_requests r on r.case_id = c.id where r.id = v.request_id;
  select * into v_home from public.homes where id = v_case.home_id;
  v_pick := private.shop_options(v_case.id, v_home.location, null, v_home.pincode,
                                 jsonb_build_array(jsonb_build_object('part_id', v.part_id, 'qty', v.qty_needed, 'item_id', v.id)),
                                 'best', false, 30, v.excluded_shops);
  return not exists (select 1 from jsonb_array_elements(v_pick) e
                      where (e ->> 'suitable')::boolean
                         or ((e ->> 'needs_confirmation')::boolean and (e ->> 'all_covered')::boolean));
end;
$$;
revoke all on function private.local_fallback_ok(uuid) from public, anon, authenticated;

-- The expert states that a registered shop whose product does not state everything asked for (an unconfirmed match) cannot
-- supply a suitable product after checking with it. That shop is left out for this line; the reason is kept for staff.
alter table public.material_request_items add column unsuitable_notes jsonb not null default '[]'::jsonb;

create function public.pro_shop_cannot_supply(p_item_id uuid, p_shop_id uuid, p_reason text)
returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  v public.material_request_items;
  v_req public.material_requests;
  v_case public.cases;
  v_home public.homes;
  v_reason text := btrim(coalesce(p_reason, ''));
  v_pick jsonb;
begin
  select * into v from public.material_request_items where id = p_item_id for update;
  if not found then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  select * into v_req from public.material_requests where id = v.request_id for update;
  if not private.is_on_case(v_req.case_id) then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  select * into v_case from public.cases where id = v_req.case_id;
  if v_case.job_type <> 'quick_fix' or v_req.status <> 'open' or v.status <> 'requested' or v.proposed_at is not null then
    raise exception using errcode = 'P0001', message = 'invalid_step';
  end if;
  if char_length(v_reason) not between 3 and 200 then
    raise exception using errcode = 'P0001', message = 'invalid_items';
  end if;
  select * into v_home from public.homes where id = v_case.home_id;
  v_pick := private.shop_options(v_case.id, v_home.location, null, v_home.pincode,
                                 jsonb_build_array(jsonb_build_object('part_id', v.part_id, 'qty', v.qty_needed, 'item_id', v.id)),
                                 'best', false, 30, v.excluded_shops);
  -- only a shop that is waiting for the expert's check can be set aside this way; an exact match cannot
  if not exists (select 1 from jsonb_array_elements(v_pick) e
                  where (e ->> 'shop_id')::uuid = p_shop_id and (e ->> 'needs_confirmation')::boolean and not (e ->> 'suitable')::boolean) then
    raise exception using errcode = 'P0001', message = 'invalid_step';
  end if;
  update public.material_request_items
     set excluded_shops = array_append(excluded_shops, p_shop_id),
         unsuitable_notes = unsuitable_notes || jsonb_build_array(jsonb_build_object('shop_id', p_shop_id, 'reason', v_reason, 'at', now(), 'by', auth.uid()))
   where id = p_item_id;
  return jsonb_build_object('item_id', p_item_id, 'local_allowed', private.local_fallback_ok(p_item_id));
end;
$$;
revoke all on function public.pro_shop_cannot_supply(uuid, uuid, text) from public, anon;
grant execute on function public.pro_shop_cannot_supply(uuid, uuid, text) to authenticated;

-- The expert proposes a local purchase. Nothing is bought and nothing is used until the customer approves.
create function public.pro_propose_local(
  p_item_id uuid, p_shop_name text, p_shop_area text, p_product text, p_brand text, p_model text, p_specs jsonb,
  p_unit_price_paise integer, p_reason text default null)
returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  v public.material_request_items;
  v_req public.material_requests;
  v_name text := btrim(coalesce(p_shop_name, ''));
  v_area text := nullif(btrim(coalesce(p_shop_area, '')), '');
  v_prod text := btrim(coalesce(p_product, ''));
  v_brand text := nullif(btrim(coalesce(p_brand, '')), '');
  v_model text := nullif(btrim(coalesce(p_model, '')), '');
  v_specs jsonb := coalesce(p_specs, '{}'::jsonb);
  v_reason text := nullif(btrim(coalesce(p_reason, '')), '');
begin
  select * into v from public.material_request_items where id = p_item_id for update;
  if not found then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  select * into v_req from public.material_requests where id = v.request_id for update;
  if not private.is_on_case(v_req.case_id) then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  if not exists (select 1 from public.cases c where c.id = v_req.case_id and c.job_type = 'quick_fix')
     or v_req.status <> 'open' or v.status <> 'requested' then
    raise exception using errcode = 'P0001', message = 'invalid_step';
  end if;
  if char_length(v_name) not between 2 and 80 or char_length(coalesce(v_area, '')) > 80 or char_length(v_prod) not between 2 and 80
     or char_length(coalesce(v_brand, '')) > 60 or char_length(coalesce(v_model, '')) > 60 or char_length(coalesce(v_reason, '')) > 200
     or jsonb_typeof(v_specs) <> 'object' or not private.valid_need(jsonb_build_object('specs', v_specs)) then
    raise exception using errcode = 'P0001', message = 'invalid_items';
  end if;
  if p_unit_price_paise is null or p_unit_price_paise < 1 or p_unit_price_paise > 10000000 then
    raise exception using errcode = 'P0001', message = 'invalid_price';
  end if;
  if not private.local_fallback_ok(p_item_id) then
    raise exception using errcode = 'P0001', message = 'registered_shop_available';
  end if;
  update public.material_request_items
     set source = 'local', local_shop_name = v_name, local_shop_area = v_area, local_product = v_prod,
         local_brand = v_brand, local_model = v_model, local_specs = v_specs,
         local_reason = coalesce(v_reason, 'no_registered_shop'),
         proposed_shop_id = null, proposed_inventory_id = null, proposed_fulfilment = null,
         proposed_unit_price_paise = p_unit_price_paise, proposed_at = now()
   where id = p_item_id;
  return jsonb_build_object('item_id', p_item_id, 'total_paise', round(p_unit_price_paise * v.qty_needed)::bigint);
end;
$$;

-- The customer approves the local purchase (price and quantity fixed here). Declining uses customer_decide_material.
create function public.customer_approve_local(p_item_id uuid, p_expected_paise bigint default null)
returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  v public.material_request_items;
  v_total bigint;
begin
  select i.* into v
    from public.material_request_items i
    join public.material_requests q on q.id = i.request_id
    join public.cases c on c.id = q.case_id
   where i.id = p_item_id and c.customer_id = auth.uid() and q.status = 'open' for update of i;
  if not found then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  if v.source <> 'local' or v.status <> 'requested' or v.proposed_at is null or v.proposed_unit_price_paise is null then
    raise exception using errcode = 'P0001', message = 'invalid_step';
  end if;
  v_total := round(v.proposed_unit_price_paise * v.qty_needed)::bigint;
  if p_expected_paise is not null and p_expected_paise <> v_total then
    raise exception using errcode = 'P0001', message = 'price_changed';
  end if;
  update public.material_request_items
     set status = 'approved_local', approved_qty = qty_needed, approved_unit_price_paise = proposed_unit_price_paise,
         extra = false, proposed_unit_price_paise = null, proposed_at = null
   where id = p_item_id;
  return jsonb_build_object('item_id', p_item_id, 'total_paise', v_total);
end;
$$;

-- After buying: the receipt file (already uploaded to material-receipts/<case>/<item>/) and what it says was paid.
-- From here the material can be used. The customer pays for what is used at the lower of the approved unit price and the
-- price on the receipt.
create function public.pro_record_local_purchase(p_item_id uuid, p_path text, p_receipt_amount_paise integer, p_qty numeric default null)
returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  v public.material_request_items;
  v_case uuid;
  v_prefix text;
  v_qty numeric;
  v_unit integer;
begin
  select * into v from public.material_request_items where id = p_item_id for update;
  if not found then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  select case_id into v_case from public.material_requests where id = v.request_id;
  if not private.is_on_case(v_case) then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  if v.source <> 'local' or v.status <> 'approved_local' then
    raise exception using errcode = 'P0001', message = 'invalid_step';
  end if;
  v_prefix := v_case::text || '/' || v.id::text || '/';
  if p_path is null or char_length(p_path) > 200 or left(p_path, char_length(v_prefix)) <> v_prefix
     or not exists (select 1 from storage.objects o where o.bucket_id = 'material-receipts' and o.name = p_path) then
    raise exception using errcode = 'P0001', message = 'invalid_receipt';
  end if;
  if p_receipt_amount_paise is null or p_receipt_amount_paise < 1 or p_receipt_amount_paise > 10000000 then
    raise exception using errcode = 'P0001', message = 'invalid_price';
  end if;
  v_qty := coalesce(p_qty, v.approved_qty);
  if v_qty is null or v_qty <= 0 or v_qty > v.approved_qty then
    raise exception using errcode = 'P0001', message = 'invalid_qty';
  end if;
  v_unit := least(v.approved_unit_price_paise, floor(p_receipt_amount_paise / v_qty)::integer);
  if v_unit < 1 then
    raise exception using errcode = 'P0001', message = 'invalid_price';
  end if;
  update public.material_request_items
     set receipt_path = p_path, receipt_amount_paise = p_receipt_amount_paise, qty_purchased = v_qty, purchased_at = now(),
         qty_confirmed = v_qty, qty_handed = v_qty, qty_received = v_qty, qty_issued = v_qty,
         issue_price_paise = v_unit, issued_at = now(), status = 'issued'
   where id = p_item_id;
  return jsonb_build_object('item_id', p_item_id, 'unit_price_paise', v_unit);
end;
$$;

-- The customer disputes a local purchase before it is billed. It goes to the staff dispute list and blocks billing.
create function public.customer_flag_local_purchase(p_item_id uuid, p_detail text)
returns uuid
language plpgsql security definer set search_path = ''
as $$
declare
  v public.material_request_items;
  v_id uuid;
  v_detail text := btrim(coalesce(p_detail, ''));
begin
  select i.* into v
    from public.material_request_items i
    join public.material_requests q on q.id = i.request_id
    join public.cases c on c.id = q.case_id
   where i.id = p_item_id and c.customer_id = auth.uid() for update of i;
  if not found then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  -- Open until the job is finished: a line the expert has already fully used can still be questioned, because nothing
  -- is billed before the work is marked done. Once staff have settled a line it cannot be raised again.
  if v.source <> 'local' or v.status not in ('issued', 'partially_consumed', 'consumed') or char_length(v_detail) not between 3 and 500
     or exists (select 1 from public.procurement_disputes d where d.item_id = p_item_id)
     or exists (select 1 from public.material_requests q2 join public.jobs j on j.id = q2.job_id
                 where q2.id = v.request_id and j.status in ('work_done', 'paid', 'closed', 'cancelled')) then
    raise exception using errcode = 'P0001', message = 'invalid_step';
  end if;
  insert into public.procurement_disputes (item_id, order_id, raised_by, raised_role, reason, detail)
  values (p_item_id, null, auth.uid(), 'customer', 'price_mismatch', v_detail)
  returning id into v_id;
  update public.material_request_items set status = 'disputed' where id = p_item_id;
  return v_id;
end;
$$;

-- Staff: close a local-purchase dispute. charge_as_is keeps what the expert reported as used; charge_none charges nothing.
create function public.staff_resolve_local_dispute(p_dispute_id uuid, p_action text, p_note text)
returns void
language plpgsql security definer set search_path = ''
as $$
declare
  d public.procurement_disputes;
  v public.material_request_items;
  v_note text := btrim(coalesce(p_note, ''));
begin
  if not private.is_staff() then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  select * into d from public.procurement_disputes where id = p_dispute_id for update;
  if not found or d.status <> 'open' or d.order_id is not null or p_action not in ('charge_as_is', 'charge_none')
     or char_length(v_note) not between 3 and 500 then
    raise exception using errcode = 'P0001', message = 'invalid_step';
  end if;
  select * into v from public.material_request_items where id = d.item_id for update;
  if v.source <> 'local' or v.status <> 'disputed' then
    raise exception using errcode = 'P0001', message = 'invalid_step';
  end if;
  update public.material_request_items
     set qty_consumed = case when p_action = 'charge_none' then 0 else qty_consumed end, status = 'consumed'
   where id = v.id;
  update public.procurement_disputes
     set status = 'resolved', resolution = p_action || ': ' || v_note, resolved_by = auth.uid(), resolved_at = now()
   where id = d.id;
end;
$$;

-- Staff: every local purchase, with the approved price against the receipt, to audit.
create function public.staff_local_purchases(p_status text default null)
returns jsonb
language plpgsql stable security definer set search_path = ''
as $$
begin
  if not private.is_staff() then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  return coalesce((
    select jsonb_agg(jsonb_build_object(
             'item_id', i.id, 'case_id', r.case_id, 'status', i.status, 'created_at', i.created_at,
             'part_name', p.name_en, 'generic_part', p.generic, 'product', i.local_product, 'brand', i.local_brand,
             'shop_name', i.local_shop_name, 'shop_area', i.local_shop_area, 'reason', i.local_reason,
             'pro_name', pr.full_name, 'qty', i.qty_needed, 'qty_purchased', i.qty_purchased, 'qty_consumed', i.qty_consumed,
             'approved_unit_price_paise', i.approved_unit_price_paise, 'receipt_amount_paise', i.receipt_amount_paise,
             'charged_unit_price_paise', i.issue_price_paise, 'receipt_path', i.receipt_path,
             'receipt_unit_price_paise', case when i.qty_purchased > 0 then floor(i.receipt_amount_paise / i.qty_purchased) end,
             'typical_unit_price_paise', i.est_unit_price_paise, 'unsuitable_notes', i.unsuitable_notes) order by i.created_at desc)
      from public.material_request_items i
      join public.material_requests r on r.id = i.request_id
      join public.parts p on p.id = i.part_id
      left join public.jobs j on j.id = r.job_id
      left join public.pros pr on pr.id = j.pro_id
     where i.source = 'local' and i.status <> 'cancelled' and (p_status is null or i.status = p_status)
     limit 300), '[]'::jsonb);
end;
$$;

-- Disputes: a local purchase has no shop order, so the shop side is optional.
create or replace function public.staff_disputes(p_status text default 'open')
returns jsonb
language plpgsql stable security definer set search_path = ''
as $$
begin
  if not private.is_staff() then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  return coalesce((
    select jsonb_agg(jsonb_build_object(
             'id', d.id, 'item_id', d.item_id, 'reason', d.reason, 'detail', d.detail, 'raised_role', d.raised_role,
             'status', d.status, 'resolution', d.resolution, 'created_at', d.created_at,
             'part_name', p.name_en, 'shop_name', coalesce(s.name, i.local_shop_name),
             'pro_name', coalesce(pr.full_name, pr2.full_name), 'source', i.source,
             'qty_confirmed', i.qty_confirmed, 'qty_handed', i.qty_handed, 'qty_received', i.qty_received,
             'qty_issued', i.qty_issued, 'qty_return_sent', i.qty_return_sent, 'qty_return_received', i.qty_return_received
           ) order by d.created_at)
      from public.procurement_disputes d
      join public.material_request_items i on i.id = d.item_id
      join public.parts p on p.id = i.part_id
      left join public.procurement_orders o on o.id = d.order_id
      left join public.shops s on s.id = o.shop_id
      left join public.pros pr on pr.id = o.pro_id
      left join public.material_requests rq on rq.id = i.request_id
      left join public.jobs j on j.id = rq.job_id
      left join public.pros pr2 on pr2.id = j.pro_id
     where p_status is null or d.status = p_status), '[]'::jsonb);
end;
$$;

-- ---------------------------------------------------------------------------
-- The bill: partner-shop material and local-shop material are separate lines
-- ---------------------------------------------------------------------------
create or replace function private.mat_billable(p_case uuid) returns bigint
language sql stable security definer set search_path = ''
as $$
  select coalesce(sum(round(i.qty_consumed * i.issue_price_paise)), 0)::bigint
    from public.material_request_items i
    join public.material_requests r on r.id = i.request_id
   where r.case_id = p_case and i.issue_price_paise is not null and i.source = 'partner'
$$;

create function private.mat_billable_local(p_case uuid) returns bigint
language sql stable security definer set search_path = ''
as $$
  select coalesce(sum(round(i.qty_consumed * i.issue_price_paise)), 0)::bigint
    from public.material_request_items i
    join public.material_requests r on r.id = i.request_id
   where r.case_id = p_case and i.issue_price_paise is not null and i.source = 'local'
$$;

-- A local line whose use the expert has reported is closed when the bill is made: what he did not use stays with him.
create function private.mat_finish_local(p_case uuid) returns void
language sql security definer set search_path = ''
as $$
  update public.material_request_items i set status = 'consumed'
    from public.material_requests r
   where r.id = i.request_id and r.case_id = p_case and i.source = 'local' and i.status in ('issued', 'partially_consumed')
$$;
revoke all on function private.mat_billable_local(uuid), private.mat_finish_local(uuid) from public, anon, authenticated;

create or replace function private.mat_open_count(p_case uuid) returns integer
language sql stable security definer set search_path = ''
as $$
  select count(*)::integer
    from public.material_request_items i
    join public.material_requests r on r.id = i.request_id
   where r.case_id = p_case
     and (i.status in ('awaiting_shop', 'reserved', 'ready', 'approved_local', 'return_requested', 'return_received', 'disputed')
          or (i.status in ('issued', 'partially_consumed') and i.source = 'partner'))
$$;

create or replace function private.case_bill(p_case uuid) returns jsonb
language plpgsql stable security definer set search_path = ''
as $$
declare
  v_case public.cases;
  v_total bigint;
  v_parts bigint;
  v_mat bigint;
  v_local bigint;
begin
  select * into v_case from public.cases where id = p_case;
  v_total := coalesce(v_case.estimate_paise, 0);
  v_mat := private.mat_billable(p_case);
  v_local := private.mat_billable_local(p_case);
  -- Parts are billed only when the quote was approved (not for a declined quote or advice only).
  v_parts := case when v_case.status = 'closed' then 0 else least(v_case.parts_total_paise, v_total) end;
  return jsonb_build_object(
    'labour_paise', v_total - v_parts, 'parts_paise', v_parts, 'priority_paise', v_case.priority_paise,
    'materials_paise', v_mat, 'local_materials_paise', v_local,
    'total_paise', v_total + v_case.priority_paise + v_mat + v_local);
end;
$$;

create or replace function public.job_bill(p_case_id uuid) returns jsonb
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
      'priority_paise', v_pay.priority_paise, 'materials_paise', v_pay.materials_paise,
      'local_materials_paise', v_pay.local_materials_paise, 'total_paise', v_pay.total_paise,
      'open_materials', 0, 'pro_paise', case when v_pro then v_pay.pro_paise end);
  end if;
  v_bill := private.case_bill(v_case);
  return v_bill || jsonb_build_object(
    'status', 'due', 'method', null, 'open_materials', private.mat_open_count(v_case),
    'pro_paise', case when v_pro then private.pro_share_of_labour((v_bill ->> 'labour_paise')::bigint)
                                      + (v_bill ->> 'parts_paise')::bigint + (v_bill ->> 'priority_paise')::bigint
                                      + (v_bill ->> 'local_materials_paise')::bigint end);
end;
$$;

revoke all on function
  public.pro_propose_local(uuid, text, text, text, text, text, jsonb, integer, text),
  public.customer_approve_local(uuid, bigint), public.pro_record_local_purchase(uuid, text, integer, numeric),
  public.customer_flag_local_purchase(uuid, text), public.staff_resolve_local_dispute(uuid, text, text),
  public.staff_local_purchases(text)
  from public, anon;
grant execute on function
  public.pro_propose_local(uuid, text, text, text, text, text, jsonb, integer, text),
  public.customer_approve_local(uuid, bigint), public.pro_record_local_purchase(uuid, text, integer, numeric),
  public.customer_flag_local_purchase(uuid, text), public.staff_resolve_local_dispute(uuid, text, text),
  public.staff_local_purchases(text)
  to authenticated;


-- ---------------------------------------------------------------------------
-- Existing functions made product-aware (behaviour for inspection and appliances is unchanged)
-- ---------------------------------------------------------------------------

-- The expert's list now carries what he needs: type, quantity and, optionally, brand, model, specifications and a note.
create or replace function public.pro_request_materials(p_job_id uuid, p_items jsonb, p_origin text default 'service')
returns uuid
language plpgsql security definer set search_path = ''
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
                                    where p.id = (e ->> 'part_id')::uuid and p.status = 'active' and p.is_active)
                    or not private.valid_need(e)) then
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
              where i.request_id = v_req.id and i.part_id = (e ->> 'part_id')::uuid and i.status <> 'cancelled'
                and i.parent_item_id is null)
     or (select count(*) from public.material_request_items where request_id = v_req.id and status <> 'cancelled') + v_count > 50 then
    raise exception using errcode = 'P0001', message = 'invalid_items';
  end if;

  insert into public.material_request_items (request_id, part_id, qty_needed, est_unit_price_paise, extra,
                                             need_brand, need_model, need_specs, need_note)
  select v_req.id, (e ->> 'part_id')::uuid, (e ->> 'qty')::numeric,
         (select rc.price_paise from public.part_rate_card rc
           where rc.part_id = (e ->> 'part_id')::uuid and rc.city_tier = v_case.city_tier),
         v_req.approved_at is not null,
         nullif(btrim(e ->> 'brand'), ''), nullif(btrim(e ->> 'model'), ''),
         case when jsonb_typeof(e -> 'specs') = 'object' then e -> 'specs' else '{}'::jsonb end,
         nullif(btrim(e ->> 'note'), '')
    from jsonb_array_elements(p_items) e;
  return v_req.id;
end;
$$;

-- Direct Service approval: the customer approves the product the expert proposed (or switches to another registered
-- shop's exact product). Local-purchase lines have their own approval.
create or replace function public.customer_approve_materials(
  p_case_id uuid, p_shop_id uuid default null, p_fulfilment text default null, p_expected_paise bigint default null)
returns jsonb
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
  v_inv uuid;
  v_price integer;
  v_free numeric;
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
                     where i.request_id = v_req.id and i.status = 'requested' and i.proposed_shop_id is not null and i.source = 'partner') then
    raise exception using errcode = 'P0001', message = 'invalid_step';
  end if;
  select pro_id into v_pro from public.jobs where id = v_req.job_id;
  if p_fulfilment is not null and p_fulfilment not in ('pickup', 'delivery') then
    raise exception using errcode = 'P0001', message = 'invalid_items';
  end if;

  for g in
    select coalesce(p_shop_id, i.proposed_shop_id) as shop_id, array_agg(i.id) as ids, max(i.proposed_fulfilment) as fulfil
      from public.material_request_items i
     where i.request_id = v_req.id and i.status = 'requested' and i.proposed_shop_id is not null and i.source = 'partner'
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
      select i.id as item_id, i.qty_needed, i.proposed_shop_id, i.proposed_inventory_id
        from public.material_request_items i where i.id = any (g.ids) order by i.created_at, i.id
    loop
      -- The product the expert proposed, if it is at this shop; otherwise the shop's best exact product.
      if r.proposed_shop_id = g.shop_id and r.proposed_inventory_id is not null then
        v_inv := r.proposed_inventory_id;
        if private.product_level(v_inv, r.item_id) is null then
          raise exception using errcode = 'P0001', message = 'out_of_stock';
        end if;
      else
        select b.inventory_id into v_inv from private.best_product(g.shop_id, r.item_id, false) b;
        if v_inv is null then
          raise exception using errcode = 'P0001', message = 'out_of_stock';
        end if;
      end if;
      select x.price_paise, x.stock_qty - x.reserved_qty into v_price, v_free
        from public.shop_inventory x where x.id = v_inv and x.shop_id = g.shop_id;
      if v_price is null or v_free < r.qty_needed then
        raise exception using errcode = 'P0001', message = 'out_of_stock';
      end if;
      update public.material_request_items
         set status = 'awaiting_shop', order_id = v_order, inventory_id = v_inv, routed_at = now(),
             est_unit_price_paise = v_price, approved_qty = r.qty_needed, approved_unit_price_paise = v_price,
             extra = false, proposed_shop_id = null, proposed_inventory_id = null, proposed_unit_price_paise = null,
             proposed_fulfilment = null, proposed_at = null
       where id = r.item_id;
      v_total := v_total + round(v_price * r.qty_needed)::bigint;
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

-- A decline keeps the line open: the job cannot finish until the expert proposes something the customer approves (or
-- staff decide). The declined product (or local proposal) is never offered again for this line.
create or replace function public.customer_decide_material(p_item_id uuid, p_approve boolean)
returns void
language plpgsql security definer set search_path = ''
as $$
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
  if v.status = 'requested' and v.proposed_at is not null then
    if p_approve is not false then
      raise exception using errcode = 'P0001', message = 'invalid_step';
    end if;
    update public.material_request_items
       set declined_at = now(),
           declined_inventory_ids = case when proposed_inventory_id is not null
                                         then array_append(declined_inventory_ids, proposed_inventory_id) else declined_inventory_ids end,
           proposed_shop_id = null, proposed_inventory_id = null, proposed_unit_price_paise = null,
           proposed_fulfilment = null, proposed_at = null,
           source = 'partner', local_shop_name = null, local_shop_area = null, local_product = null, local_brand = null,
           local_model = null, local_specs = '{}'::jsonb, local_reason = null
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
$$;

-- Other registered shops (and their products) the customer could pick instead of the proposed one.
create or replace function public.customer_material_options(p_case_id uuid)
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
  select jsonb_agg(jsonb_build_object('part_id', i.part_id, 'qty', i.qty_needed, 'item_id', i.id)),
         coalesce((select array_agg(distinct x) from public.material_request_items i2
                     join public.material_requests r2 on r2.id = i2.request_id, unnest(i2.excluded_shops) x
                    where r2.case_id = p_case_id and i2.status = 'requested' and i2.proposed_shop_id is not null), '{}'::uuid[])
    into v_items, v_exclude
    from public.material_request_items i
    join public.material_requests r on r.id = i.request_id
   where r.case_id = p_case_id and i.status = 'requested' and i.proposed_shop_id is not null and i.source = 'partner';
  if v_items is null then
    return '[]'::jsonb;
  end if;
  return coalesce((
    select jsonb_agg(e - 'phone' - 'address' order by ord)
      from jsonb_array_elements(private.shop_options(p_case_id, v_home.location, null, v_home.pincode, v_items, 'best', false, 10, v_exclude))
           with ordinality as t(e, ord)
     where (e ->> 'suitable')::boolean
  ), '[]'::jsonb);
end;
$$;

-- Expert: the line may be withdrawn while it is still ahead of the shop. A line the customer declined stays until it is
-- replaced (cancelling it would let the job finish without the material), except an "I need more" extra line, which
-- only adds to what is already approved.
create or replace function public.pro_cancel_item(p_item_id uuid)
returns void
language plpgsql security definer set search_path = ''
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
  if v.status not in ('requested', 'awaiting_shop', 'reserved', 'ready', 'approved_local') then
    raise exception using errcode = 'P0001', message = 'invalid_step';
  end if;
  if v.status = 'requested' and v.declined_at is not null and v.parent_item_id is null
     and exists (select 1 from public.cases c where c.id = v_case and c.job_type = 'quick_fix') then
    raise exception using errcode = 'P0001', message = 'material_declined';
  end if;
  perform private.mat_release(p_item_id, 'cancelled');
end;
$$;

-- Inspection: the shop's cheapest in-stock product of the type is the price (unchanged behaviour for one product).
create or replace function private.mat_shop_covers(p_shop uuid, p_items uuid[])
returns boolean
language sql stable security definer set search_path = ''
as $$
  select not exists (
    select 1 from public.material_request_items i
     where i.id = any (p_items)
       and not exists (select 1 from public.shop_inventory inv
                        where inv.shop_id = p_shop and inv.part_id = i.part_id and inv.deleted_at is null and inv.is_available
                          and inv.stock_qty - inv.reserved_qty >= i.qty_needed))
$$;

-- Legacy per-type stock functions: they work on the shop's oldest product of that type, as before.
create or replace function public.shop_catalogue(p_shop_id uuid, p_query text default null, p_trade text default null)
returns jsonb
language plpgsql stable security definer set search_path = ''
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
          left join lateral (select * from public.shop_inventory x
                              where x.part_id = p.id and x.shop_id = p_shop_id and x.deleted_at is null
                              order by x.created_at, x.id limit 1) i on true
         where p.status = 'active' and p.is_active and not p.generic
           and (p_trade is null or p.trade::text = p_trade)
           and (v_q is null or p.name_en ilike '%' || v_q || '%' or p.name_hi ilike '%' || v_q || '%')
         limit 300
      ) x), '[]'::jsonb);
end;
$$;

create or replace function public.shop_set_stock(
  p_shop_id uuid, p_part_id uuid, p_price_paise integer, p_stock_qty numeric, p_available boolean default true, p_brand text default null)
returns uuid
language plpgsql security definer set search_path = ''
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
  if not exists (select 1 from public.parts where id = p_part_id and status = 'active' and is_active and not generic) then
    raise exception using errcode = 'P0001', message = 'invalid_part';
  end if;
  if p_price_paise is null or p_price_paise < 1 or p_price_paise > 10000000 then
    raise exception using errcode = 'P0001', message = 'invalid_price';
  end if;
  if p_stock_qty is null or p_stock_qty < 0 or p_stock_qty > 100000 or p_available is null
     or (v_brand is not null and char_length(v_brand) > 60) then
    raise exception using errcode = 'P0001', message = 'invalid_stock';
  end if;

  select * into v_inv from public.shop_inventory where shop_id = p_shop_id and part_id = p_part_id
   order by (deleted_at is not null), created_at, id limit 1 for update;
  if not found then
    insert into public.shop_inventory (shop_id, part_id, price_paise, stock_qty, is_available, brand)
    values (p_shop_id, p_part_id, p_price_paise, p_stock_qty, p_available, v_brand)
    returning * into v_inv;
    return v_inv.id;
  end if;
  if v_inv.hidden_by_staff then
    raise exception using errcode = 'P0001', message = 'invalid_step';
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

create or replace function public.shop_remove_stock(p_shop_id uuid, p_part_id uuid)
returns void
language plpgsql security definer set search_path = ''
as $$
declare
  v_inv public.shop_inventory;
begin
  if not private.is_shop_member(p_shop_id) then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  select * into v_inv from public.shop_inventory
   where shop_id = p_shop_id and part_id = p_part_id and deleted_at is null
   order by created_at, id limit 1 for update;
  if not found then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  if v_inv.reserved_qty > 0 then
    raise exception using errcode = 'P0001', message = 'invalid_step';
  end if;
  update public.shop_inventory set deleted_at = now(), is_available = false where id = v_inv.id;
end;
$$;

create or replace function public.shop_stock_history(p_shop_id uuid, p_part_id uuid)
returns jsonb
language plpgsql stable security definer set search_path = ''
as $$
declare
  v_inv uuid;
begin
  if not private.is_shop_member(p_shop_id) then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  select id into v_inv from public.shop_inventory where shop_id = p_shop_id and part_id = p_part_id
   order by (deleted_at is not null), created_at, id limit 1;
  if v_inv is null then
    return jsonb_build_object('prices', '[]'::jsonb, 'moves', '[]'::jsonb);
  end if;
  return public.shop_product_history(p_shop_id, v_inv);
end;
$$;

-- Collecting cash: the same bill the customer and the expert saw. Local-shop material is its own line and the expert keeps
-- all of it (he paid for it); it never touches a shop ledger.
create or replace function public.collect_cash(p_job_id uuid)
returns jsonb
language plpgsql security definer set search_path = ''
as $$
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
  v_local bigint;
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
    -- Direct Service: a proposal still waiting for the customer, or one he declined, blocks the bill.
    if v_case.job_type = 'quick_fix' and private.mat_unresolved_count(v_case.id) > 0 then
      raise exception using errcode = 'P0001', message = 'materials_pending';
    end if;
    -- Local material that was bought and reported is closed here: what was not used stays with the expert.
    perform private.mat_finish_local(v_case.id);
    -- Materials never sent to a shop are dropped, and the list is closed for good.
    update public.material_request_items i set status = 'cancelled'
      from public.material_requests r where r.id = i.request_id and r.case_id = v_case.id and i.status = 'requested';
    update public.material_requests set status = 'closed', closed_at = now() where case_id = v_case.id and status = 'open';
    -- The same bill job_bill() shows the customer and the expert before this point.
    v_bill := private.case_bill(v_case.id);
    v_mat := (v_bill ->> 'materials_paise')::bigint;
    v_local := (v_bill ->> 'local_materials_paise')::bigint;
    v_parts := (v_bill ->> 'parts_paise')::bigint;
    v_labour := (v_bill ->> 'labour_paise')::bigint;
    v_priority := (v_bill ->> 'priority_paise')::bigint;
    v_pro := private.pro_share_of_labour(v_labour) + v_parts + v_priority + v_local;
    v_total := (v_bill ->> 'total_paise')::bigint;
    insert into public.job_payments
      (case_id, job_id, customer_id, pro_id, method, status, total_paise, labour_paise, parts_paise,
       pro_paise, fixzeo_paise, gateway_paise, priority_paise, materials_paise, local_materials_paise, collected_at)
    values
      (v_case.id, v_job.id, v_case.customer_id, v_job.pro_id, 'cash', 'captured', v_total, v_labour, v_parts,
       v_pro, v_total - v_pro, 0, v_priority, v_mat, v_local, now())
    returning * into v_pay;
    perform private.mat_post_ledger(v_case.id);
  end if;

  return jsonb_build_object(
    'payment_id', v_pay.id, 'status', v_pay.status, 'method', v_pay.method,
    'total_paise', v_pay.total_paise, 'labour_paise', v_pay.labour_paise, 'parts_paise', v_pay.parts_paise,
    'pro_paise', v_pay.pro_paise, 'fixzeo_paise', v_pay.fixzeo_paise, 'priority_paise', v_pay.priority_paise,
    'materials_paise', v_pay.materials_paise, 'local_materials_paise', v_pay.local_materials_paise);
end;
$$;

create or replace function public.pro_earnings()
returns jsonb
language sql stable security definer set search_path = ''
as $$
  select jsonb_build_object(
    'week_paise', coalesce((select sum(p.pro_paise) from public.job_payments p
                             where p.pro_id = auth.uid() and p.status = 'captured'
                               and p.collected_at > now() - interval '7 days'), 0),
    'total_paise', coalesce((select sum(p.pro_paise) from public.job_payments p
                              where p.pro_id = auth.uid() and p.status = 'captured'), 0),
    'jobs_paid', (select count(*) from public.job_payments p where p.pro_id = auth.uid() and p.status = 'captured'),
    'cash_to_settle_paise', coalesce((select sum(p.fixzeo_paise) from public.job_payments p
                                       where p.pro_id = auth.uid() and p.status = 'captured'
                                         and p.method = 'cash' and p.settled_at is null), 0),
    'rating_avg', (select pr.rating_avg from public.pros pr where pr.id = auth.uid()),
    'rating_count', (select pr.rating_count from public.pros pr where pr.id = auth.uid()),
    'unpaid', (select coalesce(jsonb_agg(jsonb_build_object(
                  'job_id', j.id, 'title', c.title, 'trade', c.trade,
                  'total_paise', c.estimate_paise + c.priority_paise + private.mat_billable(c.id) + private.mat_billable_local(c.id),
                  'done_at', j.work_done_at) order by j.work_done_at desc), '[]'::jsonb)
                 from public.jobs j join public.cases c on c.id = j.case_id
                where j.pro_id = auth.uid() and j.status = 'work_done' and coalesce(c.estimate_paise, 0) > 0
                  and not exists (select 1 from public.job_payments p where p.case_id = c.id)),
    'recent', (select coalesce(jsonb_agg(r.j order by r.at desc), '[]'::jsonb)
                 from (select jsonb_build_object(
                              'job_id', p.job_id, 'title', c.title, 'trade', c.trade, 'method', p.method,
                              'total_paise', p.total_paise, 'pro_paise', p.pro_paise,
                              'parts_paise', p.parts_paise, 'materials_paise', p.materials_paise,
                              'local_materials_paise', p.local_materials_paise,
                              'at', p.collected_at) as j,
                              p.collected_at as at
                         from public.job_payments p join public.cases c on c.id = p.case_id
                        where p.pro_id = auth.uid() and p.status = 'captured'
                        order by p.collected_at desc limit 20) r)
  );
$$;

-- Inspection: with several products of a type the cheapest one in stock is used (one product behaves as before).
create or replace function public.pro_choose_shop(p_request_id uuid, p_shop_id uuid, p_item_ids uuid[] DEFAULT NULL::uuid[])
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $fn$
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
      left join lateral (select x.* from public.shop_inventory x
                          where x.shop_id = p_shop_id and x.part_id = i.part_id and x.deleted_at is null and x.is_available
                          order by (x.stock_qty - x.reserved_qty >= i.qty_needed) desc, x.price_paise, x.id limit 1) inv on true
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
$fn$;


-- What the apps read: the booking's materials (with the local line and the block state) and the shop's orders (with the product)
create or replace function public.case_materials(p_case_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $fn$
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
                                 where i.request_id = v_req.id and i.issue_price_paise is not null and i.source = 'partner'), 0)::bigint,
    'local_billable_paise', coalesce((select sum(round(i.qty_consumed * i.issue_price_paise))
                                        from public.material_request_items i
                                       where i.request_id = v_req.id and i.issue_price_paise is not null and i.source = 'local'), 0)::bigint,
    'unresolved', private.mat_unresolved_count(p_case_id),
    'blocked_by_staff', exists (select 1 from public.material_blocks b where b.case_id = p_case_id and b.status = 'open'),
    'local_allowed', exists (select 1 from public.material_request_items i
                              where i.request_id = v_req.id and i.status = 'requested' and i.proposed_at is null and v_pro
                                and private.local_fallback_ok(i.id)),
    'items', private.mat_items_json(v_req.id, v_pro or v_staff));
end;
$fn$;

create or replace function public.shop_orders(p_shop_id uuid, p_open boolean DEFAULT true)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $fn$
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
                         'product_name', pr.name, 'brand', pr.brand, 'model', pr.model, 'photo', pr.photo_paths[1],
                         'need_note', i.need_note,
                         'respond_by', case when i.status = 'awaiting_shop' and i.routed_at is not null and v_mins > 0
                                            then i.routed_at + make_interval(mins => v_mins) end
                       ) order by i.created_at, i.id), '[]'::jsonb)
                       from public.material_request_items i join public.parts p on p.id = i.part_id
                      left join public.shop_inventory pr on pr.id = i.inventory_id
                      where i.order_id = o.id)
           ) order by o.created_at desc)
      from (select * from public.procurement_orders o0
             where o0.shop_id = p_shop_id
               and (o0.status not in ('closed', 'cancelled')) = p_open
             order by o0.created_at desc limit 100) o
      join public.pros pr on pr.id = o.pro_id), '[]'::jsonb);
end;
$fn$;
