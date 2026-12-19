-- Proves the materials engine data model: the state rules, count checks, the append-only records and access.
-- Run with: npx supabase test db
begin;
create extension if not exists pgtap with schema extensions;
select plan(22);

insert into auth.users (id, phone, aud, role) values
  ('00000000-0000-0000-0000-0000000000d0', '919123400080', 'authenticated', 'authenticated'),
  ('00000000-0000-0000-0000-0000000000d1', '919123400081', 'authenticated', 'authenticated'),
  ('00000000-0000-0000-0000-0000000000d2', '919123400082', 'authenticated', 'authenticated');
insert into public.pros (id, full_name, trades, status, level) values
  ('00000000-0000-0000-0000-0000000000d1', 'Material Pro', '{electrical}', 'active', 3);
insert into public.homes (id, owner_id, address_line, pincode) values
  ('20000000-0000-0000-0000-0000000000d0', '00000000-0000-0000-0000-0000000000d0', 'Flat 9, Material Test', '500001');

insert into public.shops (id, name, address, pincode, location, phone, abilities) values
  ('50000000-0000-0000-0000-0000000000d1', 'ABC Hardware', 'Main Road, Test Town', '500001',
   extensions.st_setsrid(extensions.st_makepoint(78.48, 17.38), 4326)::extensions.geography, '9123400081', '{parts}'),
  ('50000000-0000-0000-0000-0000000000d2', 'Other Hardware', 'Side Road, Test Town', '500001',
   extensions.st_setsrid(extensions.st_makepoint(78.49, 17.39), 4326)::extensions.geography, '9123400082', '{parts}');
insert into public.shop_members (shop_id, user_id, role) values
  ('50000000-0000-0000-0000-0000000000d1', '00000000-0000-0000-0000-0000000000d1', 'owner'),
  ('50000000-0000-0000-0000-0000000000d2', '00000000-0000-0000-0000-0000000000d2', 'owner');

-- a booking to hang a request on
insert into public.cases (id, customer_id, home_id, trade, job_type, status, title, city_tier)
values ('30000000-0000-0000-0000-0000000000d1', '00000000-0000-0000-0000-0000000000d0',
        '20000000-0000-0000-0000-0000000000d0', 'electrical', 'quick_fix', 'new', 'Fan regulator', 1);
insert into public.material_requests (id, case_id, origin)
values ('60000000-0000-0000-0000-0000000000d1', '30000000-0000-0000-0000-0000000000d1', 'service');

-- Fan regulator is in the catalogue
create temp table t_part as select id from public.parts where code = 'el_p_fan_regulator';

insert into public.shop_inventory (id, shop_id, part_id, price_paise, stock_qty)
select '70000000-0000-0000-0000-0000000000d1', '50000000-0000-0000-0000-0000000000d1', id, 16900, 20 from t_part;
insert into public.shop_inventory (id, shop_id, part_id, price_paise, stock_qty)
select '70000000-0000-0000-0000-0000000000d2', '50000000-0000-0000-0000-0000000000d2', id, 18500, 35 from t_part;

select is((select count(*)::int from public.shop_inventory where part_id = (select id from t_part)), 2,
  'Two shops list the same catalogue part with their own price and stock');
select throws_ok(
  $$insert into public.shop_inventory (shop_id, part_id, price_paise, stock_qty)
    select '50000000-0000-0000-0000-0000000000d1', id, 100, 1 from t_part$$,
  '23505', null, 'A shop lists a part only once');
select throws_ok(
  $$update public.shop_inventory set reserved_qty = 21 where id = '70000000-0000-0000-0000-0000000000d1'$$,
  '23514', null, 'Reserved stock can never exceed stock');

-- price and stock changes are logged by trigger
update public.shop_inventory set price_paise = 15500 where id = '70000000-0000-0000-0000-0000000000d1';
select is((select count(*)::int from public.material_price_history where inventory_id = '70000000-0000-0000-0000-0000000000d1'),
  2, 'The first price and the change are both in the price history');
select set_config('app.inv_kind', 'reserve', true);
update public.shop_inventory set reserved_qty = 3 where id = '70000000-0000-0000-0000-0000000000d1';
select is((select kind || ':' || reserved_delta::text from public.inventory_transactions
            where inventory_id = '70000000-0000-0000-0000-0000000000d1' order by id desc limit 1),
  'reserve:3.00', 'A reservation is logged with its reason');
select throws_ok(
  $$update public.inventory_transactions set stock_delta = 0$$, 'P0001', 'record_is_final',
  'Stock history cannot be edited');
select throws_ok(
  $$delete from public.material_price_history$$, 'P0001', 'record_is_final',
  'Price history cannot be deleted');

-- an item walks the allowed path
insert into public.material_request_items (id, request_id, part_id, qty_needed, est_unit_price_paise)
select '80000000-0000-0000-0000-0000000000d1', '60000000-0000-0000-0000-0000000000d1', id, 3, 15500 from t_part;
select is((select count(*)::int from public.material_events where item_id = '80000000-0000-0000-0000-0000000000d1'),
  1, 'Creating an item writes its first event');

select throws_ok(
  $$update public.material_request_items set status = 'issued' where id = '80000000-0000-0000-0000-0000000000d1'$$,
  'P0001', 'invalid_transition', 'An item cannot jump from requested to issued');

insert into public.procurement_orders (id, request_id, shop_id, pro_id)
values ('90000000-0000-0000-0000-0000000000d1', '60000000-0000-0000-0000-0000000000d1',
        '50000000-0000-0000-0000-0000000000d1', '00000000-0000-0000-0000-0000000000d1');
select throws_ok(
  $$insert into public.procurement_orders (request_id, shop_id, pro_id)
    values ('60000000-0000-0000-0000-0000000000d1', '50000000-0000-0000-0000-0000000000d1', '00000000-0000-0000-0000-0000000000d1')$$,
  '23505', null, 'A request has only one live order per shop');

update public.material_request_items
   set status = 'awaiting_shop', order_id = '90000000-0000-0000-0000-0000000000d1',
       inventory_id = '70000000-0000-0000-0000-0000000000d1'
 where id = '80000000-0000-0000-0000-0000000000d1';
update public.material_request_items set status = 'reserved', qty_confirmed = 3
 where id = '80000000-0000-0000-0000-0000000000d1';
update public.material_request_items set status = 'ready' where id = '80000000-0000-0000-0000-0000000000d1';

-- the two sides count differently: not issued
select throws_ok(
  $$update public.material_request_items set status = 'issued', qty_handed = 3, qty_received = 2, qty_issued = 3
     where id = '80000000-0000-0000-0000-0000000000d1'$$,
  'P0001', 'count_mismatch', 'Shop says 3, expert says 2: the item cannot be issued');
select throws_ok(
  $$update public.material_request_items set status = 'issued', qty_handed = 4, qty_received = 4, qty_issued = 4
     where id = '80000000-0000-0000-0000-0000000000d1'$$,
  '23514', null, 'More cannot be issued than the shop confirmed');
select lives_ok(
  $$update public.material_request_items
       set status = 'issued', qty_handed = 3, qty_received = 3, qty_issued = 3, issue_price_paise = 15500
     where id = '80000000-0000-0000-0000-0000000000d1'$$,
  'Equal counts issue the item');

select throws_ok(
  $$update public.material_request_items set qty_consumed = 3, qty_return_sent = 1
     where id = '80000000-0000-0000-0000-0000000000d1'$$,
  '23514', null, 'Used plus returned cannot exceed what was issued');
update public.material_request_items set status = 'partially_consumed', qty_consumed = 2
 where id = '80000000-0000-0000-0000-0000000000d1';
update public.material_request_items set status = 'return_requested', qty_return_sent = 1
 where id = '80000000-0000-0000-0000-0000000000d1';
select throws_ok(
  $$update public.material_request_items set qty_return_received = 2
     where id = '80000000-0000-0000-0000-0000000000d1'$$,
  '23514', null, 'The shop cannot receive more than the expert sent back');
update public.material_request_items set status = 'return_received', qty_return_received = 1
 where id = '80000000-0000-0000-0000-0000000000d1';
update public.material_request_items set status = 'return_verified'
 where id = '80000000-0000-0000-0000-0000000000d1';
select throws_ok(
  $$update public.material_request_items set qty_consumed = 3 where id = '80000000-0000-0000-0000-0000000000d1'$$,
  'P0001', 'record_is_final', 'A finished item cannot be changed');
select is((select count(*)::int from public.material_events where item_id = '80000000-0000-0000-0000-0000000000d1'),
  9, 'Every step of the item is in its event trail');

-- ledger: append only and idempotent
insert into public.shop_ledger (shop_id, order_id, item_id, kind, amount_paise, idempotency_key)
values ('50000000-0000-0000-0000-0000000000d1', '90000000-0000-0000-0000-0000000000d1',
        '80000000-0000-0000-0000-0000000000d1', 'sale', 46500, 'sale:80000000-d1');
select throws_ok(
  $$insert into public.shop_ledger (shop_id, kind, amount_paise, idempotency_key)
    values ('50000000-0000-0000-0000-0000000000d1', 'sale', 46500, 'sale:80000000-d1')$$,
  '23505', null, 'The same sale cannot be booked twice');
select throws_ok(
  $$update public.shop_ledger set amount_paise = 1$$, 'P0001', 'record_is_final', 'Ledger rows cannot be edited');

-- a ledger row sits in at most one settlement
insert into public.shop_settlements (id, shop_id, amount_paise)
values ('a0000000-0000-0000-0000-0000000000d1', '50000000-0000-0000-0000-0000000000d1', 46500),
       ('a0000000-0000-0000-0000-0000000000d2', '50000000-0000-0000-0000-0000000000d1', 46500);
insert into public.shop_settlement_lines (settlement_id, ledger_id)
select 'a0000000-0000-0000-0000-0000000000d1', id from public.shop_ledger where idempotency_key = 'sale:80000000-d1';
select throws_ok(
  $$insert into public.shop_settlement_lines (settlement_id, ledger_id)
    select 'a0000000-0000-0000-0000-0000000000d2', id from public.shop_ledger where idempotency_key = 'sale:80000000-d1'$$,
  '23505', null, 'A ledger row cannot be paid in two settlements');

-- access: another shop owner sees none of this shop's money or stock
set local role authenticated;
select set_config('request.jwt.claims',
  '{"sub":"00000000-0000-0000-0000-0000000000d2","role":"authenticated","app_metadata":{}}', true);
select is((select count(*)::int from public.shop_ledger), 0, 'Another shop owner cannot read this shop''s ledger');
select is((select count(*)::int from public.shop_inventory), 1, 'A shop owner reads only his own inventory');

select * from finish();
rollback;
