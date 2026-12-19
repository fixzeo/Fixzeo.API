-- Materials engine, slice 1: the data model, the state rules and the audit trail.
--
-- One engine for every booking that needs material (a direct service, an inspection quote, an appliance repair).
--   catalogue   parts (extended): the platform-wide material list. Shops list a part in their own inventory.
--   shops       shops (extended) + shop_members (owner login), shop_documents, shop_hours, shop_pincodes.
--   inventory   shop_inventory: each shop's own price and stock for a part. Every change is logged
--               (inventory_transactions, material_price_history) by trigger, so no caller can skip the log.
--   engine      material_requests -> material_request_items (the lifecycle row) grouped into procurement_orders
--               per shop. An item can only move along the pairs in private.material_transitions.
--   proof       quantities are confirmed by BOTH sides: the shop says what it handed over, the expert says what he
--               got; the same for returns. Only equal numbers make an item "issued". A mismatch is a dispute.
--   money       shop_ledger (append only, idempotent) and shop_settlements (+ lines, one ledger row in one settlement).
--
-- Nothing here is callable yet by the apps: functions come in the next slices. Tables have no direct write grants.
-- Money is in whole paise. Quantities are numeric(10,2) so metres and kilograms work.

-- ---------------------------------------------------------------------------
-- Settings (values the business has not decided stay unset / zero)
-- ---------------------------------------------------------------------------
insert into private.settings (key, value) values
  ('shop_settlement_frequency', 'unset'),     -- unset | daily | weekly | manual: decided later, never assumed
  ('shop_commission_bps', '0'),               -- platform fee on material sold, in basis points
  ('material_price_tolerance_bps', '1000'),   -- a price rise above this needs the customer's approval again
  ('material_reserve_minutes', '60')          -- how long a shop holds reserved stock
on conflict (key) do nothing;

-- ---------------------------------------------------------------------------
-- Shops: owner-submitted details, members, documents, hours, coverage
-- ---------------------------------------------------------------------------
alter table public.shops
  add column email text check (email is null or email ~ '^[^@\s]+@[^@\s]+\.[^@\s]+$'),
  add column gst_no text check (gst_no is null or gst_no ~ '^[0-9]{2}[0-9A-Z]{10}[0-9A-Z]{3}$'),
  add column categories text[] not null default '{}' check (categories <@ array['electrical', 'plumbing', 'carpentry', 'appliances', 'hardware', 'other']),
  add column service_radius_m integer not null default 5000 check (service_radius_m between 500 and 50000),
  add column delivers boolean not null default false,
  add column payout_holder text check (char_length(payout_holder) <= 80),
  add column payout_ifsc text check (payout_ifsc is null or payout_ifsc ~ '^[A-Z]{4}0[A-Z0-9]{6}$'),
  add column payout_upi text check (char_length(payout_upi) <= 80),
  add column payout_account_last4 text check (payout_account_last4 is null or payout_account_last4 ~ '^[0-9]{4}$'),
  add column self_registered boolean not null default false,
  add column submitted_at timestamptz;
comment on column public.shops.payout_account_last4 is 'Only the last 4 digits are kept. The full account goes to the payout provider when one is connected.';

-- The people who log in for a shop. The owner is a normal Fixzeo user (he may also be an expert).
create table public.shop_members (
  shop_id uuid not null references public.shops (id) on delete cascade,
  user_id uuid not null references public.profiles (id) on delete cascade,
  role text not null check (role in ('owner', 'staff')),
  status text not null default 'active' check (status in ('active', 'removed')),
  created_at timestamptz not null default now(),
  primary key (shop_id, user_id)
);
create unique index shop_members_one_owner on public.shop_members (shop_id) where role = 'owner' and status = 'active';
create index shop_members_user_idx on public.shop_members (user_id) where status = 'active';

create table public.shop_documents (
  id uuid primary key default gen_random_uuid(),
  shop_id uuid not null references public.shops (id) on delete cascade,
  kind text not null check (kind in ('licence', 'gst', 'id_proof', 'address_proof', 'shopfront', 'bank_proof', 'other')),
  path text not null check (char_length(path) <= 200),
  status text not null default 'pending' check (status in ('pending', 'accepted', 'rejected')),
  note text check (char_length(note) <= 300),
  reviewed_by uuid references public.profiles (id),
  reviewed_at timestamptz,
  created_at timestamptz not null default now()
);
create index shop_documents_shop_idx on public.shop_documents (shop_id, created_at);

create table public.shop_hours (
  shop_id uuid not null references public.shops (id) on delete cascade,
  weekday smallint not null check (weekday between 0 and 6),       -- 0 = Sunday
  opens time not null,
  closes time not null,
  primary key (shop_id, weekday),
  check (closes > opens)
);

create table public.shop_pincodes (
  shop_id uuid not null references public.shops (id) on delete cascade,
  pincode text not null check (pincode ~ '^[1-9][0-9]{5}$'),
  primary key (shop_id, pincode)
);

-- Documents live in a private bucket: <shop id>/<name>.
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('shop-docs', 'shop-docs', false, 5242880, array['image/jpeg', 'image/png', 'image/webp', 'application/pdf'])
on conflict (id) do nothing;

create function private.is_shop_member(p_shop uuid, p_owner_only boolean default false) returns boolean
language sql stable security definer set search_path = ''
as $$
  select exists (
    select 1 from public.shop_members m
     where m.shop_id = p_shop and m.user_id = auth.uid() and m.status = 'active'
       and (not p_owner_only or m.role = 'owner'))
$$;
revoke all on function private.is_shop_member(uuid, boolean) from public, anon;
grant execute on function private.is_shop_member(uuid, boolean) to authenticated;

-- Expert-shop link: the shop owner now also decides. Links that exist today were staff-approved: owner_status approved.
alter table public.shop_links
  add column owner_status text not null default 'approved' check (owner_status in ('pending', 'approved', 'rejected')),
  add column owner_decided_at timestamptz;
alter table public.shop_links alter column owner_status set default 'pending';

-- ---------------------------------------------------------------------------
-- Catalogue: parts is the platform catalogue. Add unit and a review state for shop-proposed items.
-- ---------------------------------------------------------------------------
alter table public.parts
  add column unit text not null default 'piece' check (unit in ('piece', 'metre', 'kg', 'litre', 'set', 'pair', 'box')),
  add column status text not null default 'active' check (status in ('active', 'pending_review', 'rejected', 'merged')),
  add column proposed_by_shop uuid references public.shops (id) on delete set null,
  add column merged_into uuid references public.parts (id) on delete restrict,
  add constraint parts_merged_has_target check ((status = 'merged') = (merged_into is not null));
create index parts_status_idx on public.parts (status) where status <> 'active';
comment on column public.parts.status is 'active = in the catalogue. A part a shop proposes waits as pending_review (and is_active = false) until staff approve it or merge it into an existing part.';

-- Materials a service normally needs (shown at booking as "material: Fan regulator").
create table public.service_materials (
  service_id uuid not null references public.services (id) on delete cascade,
  part_id uuid not null references public.parts (id) on delete restrict,
  quantity numeric(10, 2) not null default 1 check (quantity > 0 and quantity <= 100),
  primary key (service_id, part_id)
);

-- ---------------------------------------------------------------------------
-- Shop inventory (a shop's own price and stock for a catalogue part)
-- ---------------------------------------------------------------------------
create table public.shop_inventory (
  id uuid primary key default gen_random_uuid(),
  shop_id uuid not null references public.shops (id) on delete cascade,
  part_id uuid not null references public.parts (id) on delete restrict,
  price_paise integer not null check (price_paise >= 0),
  stock_qty numeric(10, 2) not null default 0 check (stock_qty >= 0),
  reserved_qty numeric(10, 2) not null default 0 check (reserved_qty >= 0),
  is_available boolean not null default true,
  brand text check (char_length(brand) <= 60),
  deleted_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  constraint shop_inventory_reserved_within_stock check (reserved_qty <= stock_qty),
  unique (shop_id, part_id)
);
create index shop_inventory_part_idx on public.shop_inventory (part_id) where deleted_at is null and is_available;
create trigger shop_inventory_updated_at before update on public.shop_inventory
  for each row execute function private.set_updated_at();

-- Append-only: what changed, by whom, and why. Written by trigger on every price or stock change.
create table public.inventory_transactions (
  id bigint generated always as identity primary key,
  inventory_id uuid not null references public.shop_inventory (id) on delete restrict,
  kind text not null check (kind in ('create', 'stock_in', 'adjust', 'reserve', 'release', 'issue', 'return_in')),
  stock_delta numeric(10, 2) not null default 0,
  reserved_delta numeric(10, 2) not null default 0,
  stock_after numeric(10, 2) not null,
  reserved_after numeric(10, 2) not null,
  ref_item uuid,                                   -- the material_request_items row, when the change belongs to one
  actor uuid references public.profiles (id),
  created_at timestamptz not null default now()
);
create index inventory_transactions_inv_idx on public.inventory_transactions (inventory_id, id);

create table public.material_price_history (
  id bigint generated always as identity primary key,
  inventory_id uuid not null references public.shop_inventory (id) on delete restrict,
  old_price_paise integer,
  new_price_paise integer not null,
  actor uuid references public.profiles (id),
  created_at timestamptz not null default now()
);

create function private.forbid_change() returns trigger
language plpgsql set search_path = ''
as $$
begin
  raise exception using errcode = 'P0001', message = 'record_is_final';
end;
$$;

create trigger inventory_transactions_final before update or delete on public.inventory_transactions
  for each row execute function private.forbid_change();
create trigger material_price_history_final before update or delete on public.material_price_history
  for each row execute function private.forbid_change();

-- Every insert / price change / stock change is logged here. A caller may name the reason with
-- set_config('app.inv_kind', 'reserve', true) before the update; the default is 'adjust' / 'create'.
create function private.log_inventory() returns trigger
language plpgsql security definer set search_path = ''
as $$
declare
  v_kind text := coalesce(nullif(current_setting('app.inv_kind', true), ''), case when tg_op = 'INSERT' then 'create' else 'adjust' end);
  v_item uuid := nullif(current_setting('app.inv_item', true), '')::uuid;
begin
  if tg_op = 'INSERT' then
    insert into public.material_price_history (inventory_id, old_price_paise, new_price_paise, actor)
    values (new.id, null, new.price_paise, auth.uid());
    insert into public.inventory_transactions (inventory_id, kind, stock_delta, reserved_delta, stock_after, reserved_after, ref_item, actor)
    values (new.id, 'create', new.stock_qty, new.reserved_qty, new.stock_qty, new.reserved_qty, v_item, auth.uid());
    return new;
  end if;
  if new.price_paise <> old.price_paise then
    insert into public.material_price_history (inventory_id, old_price_paise, new_price_paise, actor)
    values (new.id, old.price_paise, new.price_paise, auth.uid());
  end if;
  if new.stock_qty <> old.stock_qty or new.reserved_qty <> old.reserved_qty then
    insert into public.inventory_transactions (inventory_id, kind, stock_delta, reserved_delta, stock_after, reserved_after, ref_item, actor)
    values (new.id, v_kind, new.stock_qty - old.stock_qty, new.reserved_qty - old.reserved_qty,
            new.stock_qty, new.reserved_qty, v_item, auth.uid());
  end if;
  return new;
end;
$$;
revoke all on function private.log_inventory() from public, anon, authenticated;
create trigger shop_inventory_log after insert or update on public.shop_inventory
  for each row execute function private.log_inventory();

-- ---------------------------------------------------------------------------
-- The engine: request -> items -> per-shop orders
-- ---------------------------------------------------------------------------
create table public.material_requests (
  id uuid primary key default gen_random_uuid(),
  case_id uuid not null unique references public.cases (id) on delete restrict,   -- one request per booking
  job_id uuid references public.jobs (id) on delete restrict,
  origin text not null check (origin in ('service', 'quote')),                    -- how the need arose
  status text not null default 'open' check (status in ('open', 'closed', 'cancelled')),
  requested_by uuid references public.profiles (id),
  approved_at timestamptz,                                                        -- the customer's approval of the priced list
  closed_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create trigger material_requests_updated_at before update on public.material_requests
  for each row execute function private.set_updated_at();

create table public.procurement_orders (
  id uuid primary key default gen_random_uuid(),
  request_id uuid not null references public.material_requests (id) on delete restrict,
  shop_id uuid not null references public.shops (id) on delete restrict,
  pro_id uuid not null references public.pros (id) on delete restrict,
  status text not null default 'awaiting_shop'
    check (status in ('awaiting_shop', 'confirmed', 'ready', 'collected', 'closed', 'cancelled', 'disputed')),
  reserve_until timestamptz,
  created_at timestamptz not null default now(),
  collected_at timestamptz,
  closed_at timestamptz,
  updated_at timestamptz not null default now()
);
create unique index procurement_orders_one_live on public.procurement_orders (request_id, shop_id)
  where status not in ('cancelled', 'closed');
create index procurement_orders_shop_idx on public.procurement_orders (shop_id, status);
create index procurement_orders_pro_idx on public.procurement_orders (pro_id, status);
create trigger procurement_orders_updated_at before update on public.procurement_orders
  for each row execute function private.set_updated_at();

create table public.material_request_items (
  id uuid primary key default gen_random_uuid(),
  request_id uuid not null references public.material_requests (id) on delete restrict,
  part_id uuid not null references public.parts (id) on delete restrict,
  order_id uuid references public.procurement_orders (id) on delete restrict,
  inventory_id uuid references public.shop_inventory (id) on delete restrict,
  status text not null default 'requested' check (status in (
    'requested', 'awaiting_shop', 'reserved', 'ready', 'issued', 'partially_consumed', 'consumed',
    'return_requested', 'return_received', 'return_verified', 'cancelled', 'disputed')),
  qty_needed numeric(10, 2) not null check (qty_needed > 0 and qty_needed <= 1000),
  est_unit_price_paise integer check (est_unit_price_paise >= 0),        -- shown before a shop is chosen
  approved_unit_price_paise integer check (approved_unit_price_paise >= 0), -- the customer's approved price snapshot
  approved_qty numeric(10, 2) check (approved_qty > 0),                  -- the customer's approved quantity
  extra boolean not null default false,                                  -- added after the customer's approval
  qty_confirmed numeric(10, 2) not null default 0,                       -- the shop confirmed it can supply
  qty_handed numeric(10, 2),                                             -- the shop says it handed over
  qty_received numeric(10, 2),                                           -- the expert says he received
  qty_issued numeric(10, 2) not null default 0,                          -- set only when handed = received
  issue_price_paise integer check (issue_price_paise >= 0),              -- the shop's price at the moment of issue
  qty_consumed numeric(10, 2) not null default 0,                        -- the expert says he used
  qty_return_sent numeric(10, 2) not null default 0,                     -- the expert says he brought back
  qty_return_received numeric(10, 2) not null default 0,                 -- the shop says it got back
  reserved_at timestamptz,
  issued_at timestamptz,
  returned_at timestamptz,
  note text check (char_length(note) <= 300),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  constraint mri_confirmed_within_need check (qty_confirmed >= 0 and qty_confirmed <= qty_needed),
  constraint mri_issued_within_confirmed check (qty_issued >= 0 and qty_issued <= qty_confirmed),
  constraint mri_use_within_issue check (qty_consumed >= 0 and qty_return_sent >= 0 and qty_consumed + qty_return_sent <= qty_issued),
  constraint mri_return_within_sent check (qty_return_received >= 0 and qty_return_received <= qty_return_sent),
  constraint mri_shop_items_have_order check (status in ('requested', 'cancelled') or (order_id is not null and inventory_id is not null))
);
create index mri_request_idx on public.material_request_items (request_id);
create index mri_order_idx on public.material_request_items (order_id) where order_id is not null;
create index mri_inventory_idx on public.material_request_items (inventory_id) where inventory_id is not null;
create trigger material_request_items_updated_at before update on public.material_request_items
  for each row execute function private.set_updated_at();

-- ---------------------------------------------------------------------------
-- State rules: only these moves are possible. Terminal items cannot change at all.
-- ---------------------------------------------------------------------------
create table private.material_transitions (
  from_status text not null,
  to_status text not null,
  primary key (from_status, to_status)
);
insert into private.material_transitions (from_status, to_status) values
  ('requested', 'awaiting_shop'), ('requested', 'cancelled'),
  ('awaiting_shop', 'reserved'), ('awaiting_shop', 'requested'), ('awaiting_shop', 'cancelled'),
  ('reserved', 'ready'), ('reserved', 'requested'), ('reserved', 'cancelled'),
  ('ready', 'issued'), ('ready', 'requested'), ('ready', 'cancelled'), ('ready', 'disputed'),
  ('issued', 'partially_consumed'), ('issued', 'consumed'), ('issued', 'return_requested'), ('issued', 'disputed'),
  ('partially_consumed', 'consumed'), ('partially_consumed', 'return_requested'), ('partially_consumed', 'disputed'),
  ('return_requested', 'return_received'), ('return_requested', 'disputed'),
  ('return_received', 'return_verified'), ('return_received', 'disputed'),
  ('disputed', 'consumed'), ('disputed', 'return_verified'), ('disputed', 'cancelled');

create function private.material_item_guard() returns trigger
language plpgsql set search_path = ''
as $$
begin
  if old.status in ('consumed', 'return_verified', 'cancelled') then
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
create trigger material_request_items_guard before update on public.material_request_items
  for each row execute function private.material_item_guard();

-- Every status the item passes through, and who moved it, is kept for good.
create table public.material_events (
  id bigint generated always as identity primary key,
  item_id uuid not null references public.material_request_items (id) on delete restrict,
  order_id uuid references public.procurement_orders (id) on delete restrict,
  from_status text,
  to_status text not null,
  detail jsonb not null default '{}'::jsonb,         -- quantities at that moment, a reason, an evidence path
  actor uuid references public.profiles (id),
  created_at timestamptz not null default now()
);
create index material_events_item_idx on public.material_events (item_id, id);
create trigger material_events_final before update or delete on public.material_events
  for each row execute function private.forbid_change();

create function private.log_material_item() returns trigger
language plpgsql security definer set search_path = ''
as $$
begin
  if tg_op = 'INSERT' or new.status <> old.status then
    insert into public.material_events (item_id, order_id, from_status, to_status, detail, actor)
    values (new.id, new.order_id, case when tg_op = 'UPDATE' then old.status end, new.status,
            jsonb_build_object('needed', new.qty_needed, 'confirmed', new.qty_confirmed, 'handed', new.qty_handed,
                               'received', new.qty_received, 'issued', new.qty_issued, 'consumed', new.qty_consumed,
                               'return_sent', new.qty_return_sent, 'return_received', new.qty_return_received),
            auth.uid());
  end if;
  return new;
end;
$$;
revoke all on function private.log_material_item() from public, anon, authenticated;
create trigger material_request_items_log after insert or update on public.material_request_items
  for each row execute function private.log_material_item();

create table public.procurement_disputes (
  id uuid primary key default gen_random_uuid(),
  item_id uuid not null references public.material_request_items (id) on delete restrict,
  order_id uuid references public.procurement_orders (id) on delete restrict,
  raised_by uuid references public.profiles (id),
  raised_role text not null check (raised_role in ('shop', 'pro', 'customer', 'system', 'staff')),
  reason text not null check (reason in ('count_mismatch', 'return_mismatch', 'price_mismatch', 'not_returned', 'damaged', 'other')),
  detail text check (char_length(detail) <= 500),
  status text not null default 'open' check (status in ('open', 'resolved')),
  resolution text check (char_length(resolution) <= 500),
  resolved_by uuid references public.profiles (id),
  resolved_at timestamptz,
  created_at timestamptz not null default now(),
  check ((status = 'resolved') = (resolved_at is not null))
);
create index procurement_disputes_open_idx on public.procurement_disputes (status, created_at) where status = 'open';

-- ---------------------------------------------------------------------------
-- Money: a shop ledger that is only ever added to, and settlement records
-- ---------------------------------------------------------------------------
create table public.shop_ledger (
  id bigint generated always as identity primary key,
  shop_id uuid not null references public.shops (id) on delete restrict,
  order_id uuid references public.procurement_orders (id) on delete restrict,
  item_id uuid references public.material_request_items (id) on delete restrict,
  kind text not null check (kind in ('sale', 'return', 'commission', 'adjustment')),
  amount_paise bigint not null check (amount_paise <> 0),     -- positive: Fixzeo owes the shop. negative: it reduces what is owed.
  idempotency_key text not null unique check (char_length(idempotency_key) between 8 and 120),
  note text check (char_length(note) <= 300),
  created_by uuid references public.profiles (id),
  created_at timestamptz not null default now()
);
create index shop_ledger_shop_idx on public.shop_ledger (shop_id, id);
create trigger shop_ledger_final before update or delete on public.shop_ledger
  for each row execute function private.forbid_change();

create table public.shop_settlements (
  id uuid primary key default gen_random_uuid(),
  shop_id uuid not null references public.shops (id) on delete restrict,
  amount_paise bigint not null check (amount_paise > 0),
  status text not null default 'pending' check (status in ('pending', 'processing', 'paid', 'failed', 'cancelled')),
  reference text check (char_length(reference) <= 120),       -- the payout reference once a real payout exists
  created_by uuid references public.profiles (id),
  created_at timestamptz not null default now(),
  paid_at timestamptz,
  check ((status = 'paid') = (paid_at is not null))
);
create index shop_settlements_shop_idx on public.shop_settlements (shop_id, created_at desc);

-- A ledger row can sit in at most one settlement, so nothing is paid twice.
-- (A cancelled or failed settlement is removed from here by staff before the rows are used again.)
create table public.shop_settlement_lines (
  settlement_id uuid not null references public.shop_settlements (id) on delete restrict,
  ledger_id bigint not null unique references public.shop_ledger (id) on delete restrict,
  primary key (settlement_id, ledger_id)
);

-- ---------------------------------------------------------------------------
-- Access: no direct writes. Reads by the people who own the data; the apps read through functions as well.
-- ---------------------------------------------------------------------------
revoke all on public.shop_members, public.shop_documents, public.shop_hours, public.shop_pincodes,
  public.service_materials, public.shop_inventory, public.inventory_transactions, public.material_price_history,
  public.material_requests, public.procurement_orders, public.material_request_items, public.material_events,
  public.procurement_disputes, public.shop_ledger, public.shop_settlements, public.shop_settlement_lines
  from anon, authenticated;
revoke all on private.material_transitions from anon, authenticated;

alter table public.shop_members enable row level security;
alter table public.shop_documents enable row level security;
alter table public.shop_hours enable row level security;
alter table public.shop_pincodes enable row level security;
alter table public.service_materials enable row level security;
alter table public.shop_inventory enable row level security;
alter table public.inventory_transactions enable row level security;
alter table public.material_price_history enable row level security;
alter table public.material_requests enable row level security;
alter table public.procurement_orders enable row level security;
alter table public.material_request_items enable row level security;
alter table public.material_events enable row level security;
alter table public.procurement_disputes enable row level security;
alter table public.shop_ledger enable row level security;
alter table public.shop_settlements enable row level security;
alter table public.shop_settlement_lines enable row level security;

grant select on public.shop_members, public.shop_documents, public.shop_hours, public.shop_pincodes,
  public.service_materials, public.shop_inventory, public.inventory_transactions, public.material_price_history,
  public.material_requests, public.procurement_orders, public.material_request_items, public.material_events,
  public.procurement_disputes, public.shop_ledger, public.shop_settlements, public.shop_settlement_lines
  to authenticated;

-- A shop's own people (and staff) see the shop's own records.
create policy "Shop members and staff read members" on public.shop_members for select to authenticated
  using ((select private.is_staff()) or user_id = (select auth.uid()) or (select private.is_shop_member(shop_id, true)));
create policy "Shop members and staff read documents" on public.shop_documents for select to authenticated
  using ((select private.is_staff()) or (select private.is_shop_member(shop_id)));
create policy "Shop members and staff read hours" on public.shop_hours for select to authenticated
  using ((select private.is_staff()) or (select private.is_shop_member(shop_id)));
create policy "Shop members and staff read pincodes" on public.shop_pincodes for select to authenticated
  using ((select private.is_staff()) or (select private.is_shop_member(shop_id)));
create policy "Shop members and staff read inventory" on public.shop_inventory for select to authenticated
  using ((select private.is_staff()) or (select private.is_shop_member(shop_id)));
create policy "Shop members and staff read stock history" on public.inventory_transactions for select to authenticated
  using ((select private.is_staff()) or exists (select 1 from public.shop_inventory i
          where i.id = inventory_id and (select private.is_shop_member(i.shop_id))));
create policy "Shop members and staff read price history" on public.material_price_history for select to authenticated
  using ((select private.is_staff()) or exists (select 1 from public.shop_inventory i
          where i.id = inventory_id and (select private.is_shop_member(i.shop_id))));
create policy "Shop members and staff read ledger" on public.shop_ledger for select to authenticated
  using ((select private.is_staff()) or (select private.is_shop_member(shop_id, true)));
create policy "Shop members and staff read settlements" on public.shop_settlements for select to authenticated
  using ((select private.is_staff()) or (select private.is_shop_member(shop_id, true)));
create policy "Shop members and staff read settlement lines" on public.shop_settlement_lines for select to authenticated
  using ((select private.is_staff()) or exists (select 1 from public.shop_settlements s
          where s.id = settlement_id and (select private.is_shop_member(s.shop_id, true))));
create policy "Signed-in users read service materials" on public.service_materials for select to authenticated using (true);

-- Shops read the orders sent to them; the expert reads his own; the customer reads the booking's list.
create policy "Parties read material requests" on public.material_requests for select to authenticated
  using ((select private.is_staff())
         or exists (select 1 from public.cases c where c.id = case_id and c.customer_id = (select auth.uid()))
         or (select private.is_on_case(case_id)));
create policy "Parties read procurement orders" on public.procurement_orders for select to authenticated
  using ((select private.is_staff()) or pro_id = (select auth.uid()) or (select private.is_shop_member(shop_id)));
create policy "Parties read material items" on public.material_request_items for select to authenticated
  using ((select private.is_staff())
         or exists (select 1 from public.material_requests r
                     where r.id = request_id
                       and (exists (select 1 from public.cases c where c.id = r.case_id and c.customer_id = (select auth.uid()))
                            or (select private.is_on_case(r.case_id))))
         or exists (select 1 from public.procurement_orders o where o.id = order_id and (select private.is_shop_member(o.shop_id))));
create policy "Parties read material events" on public.material_events for select to authenticated
  using ((select private.is_staff())
         or exists (select 1 from public.material_request_items i where i.id = item_id
                     and exists (select 1 from public.material_requests r where r.id = i.request_id
                                  and ((select private.is_on_case(r.case_id))
                                       or exists (select 1 from public.cases c where c.id = r.case_id and c.customer_id = (select auth.uid()))))));
create policy "Staff and the order's parties read disputes" on public.procurement_disputes for select to authenticated
  using ((select private.is_staff())
         or exists (select 1 from public.procurement_orders o where o.id = order_id
                     and (o.pro_id = (select auth.uid()) or (select private.is_shop_member(o.shop_id)))));

-- A shop's own row (the owner reads it while it is still applying).
create policy "Shop members read their shop" on public.shops for select to authenticated
  using ((select private.is_shop_member(id)));

-- Shop document files: the owner uploads into <shop id>/, members and staff read.
create policy "Shop owners upload their documents" on storage.objects
  for insert to authenticated
  with check (bucket_id = 'shop-docs' and (select private.is_shop_member(((storage.foldername(name))[1])::uuid, true)));
create policy "Shop members and staff read documents" on storage.objects
  for select to authenticated
  using (bucket_id = 'shop-docs'
         and ((select private.is_staff()) or (select private.is_shop_member(((storage.foldername(name))[1])::uuid))));
