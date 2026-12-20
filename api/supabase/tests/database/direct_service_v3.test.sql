-- Proves Direct Service V3:
--   * shops list their own products (brand, model, specifications); staff can hide one and record equivalents
--   * a need is matched exactly: a stated mismatch is never offered, a missing specification needs the expert's confirmation,
--     another type is offered only when staff recorded it as an equivalent
--   * a material the customer declines keeps the line open and blocks "work done" and the bill until it is replaced
--     or staff resolve it; nothing is charged or cancelled by the system
--   * more of an approved material goes through the same proposal and approval
--   * the local-shop fallback: only when no registered shop can supply, customer approves first, receipt is required,
--     billed as its own line at the lower of the approved and the receipt price, never touches a shop ledger
--   * Direct Service only: the inspection flow is unchanged
-- Run with: npx supabase test db
begin;
create extension if not exists pgtap with schema extensions;
select plan(150);

-- ---------------------------------------------------------------- setup (as postgres)
delete from public.shops;
update public.pros set is_online = false;
update private.settings set value = '0' where key = 'shop_commission_bps';
insert into auth.users (id, phone, aud, role) select ('00000000-0000-0000-0000-0000000000a' || n)::uuid, '9191234009' || n || '0', 'authenticated', 'authenticated'
  from generate_series(0, 5) n;
-- a0 customer, a1 expert, a2 owner of Alpha, a3 owner of Beta, a4 stranger, a5 staff (by role claim)
insert into public.homes (id, owner_id, address_line, pincode, location) values
  ('20000000-0000-0000-0000-0000000000a0', '00000000-0000-0000-0000-0000000000a0', 'Flat 9, V3 Test', '500001',
   extensions.st_setsrid(extensions.st_makepoint(78.4800, 17.3800), 4326)::extensions.geography);
insert into public.pros (id, full_name, trades, status, level, is_online, last_seen_at, last_location, last_location_at) values
  ('00000000-0000-0000-0000-0000000000a1', 'V3 Expert', '{electrical}', 'active', 3, true, now(),
   extensions.st_setsrid(extensions.st_makepoint(78.4820, 17.3820), 4326)::extensions.geography, now());
insert into public.shops (id, name, address, pincode, location, phone, abilities, status, owner_name, service_radius_m, delivers) values
  ('50000000-0000-0000-0000-0000000000a2', 'Alpha Shop', 'Main Road', '500001',
   extensions.st_setsrid(extensions.st_makepoint(78.4810, 17.3810), 4326)::extensions.geography, '9123400902', '{parts}', 'active', 'A', 6000, false),
  ('50000000-0000-0000-0000-0000000000a3', 'Beta Shop', 'Mid Road', '500001',
   extensions.st_setsrid(extensions.st_makepoint(78.4900, 17.3900), 4326)::extensions.geography, '9123400903', '{parts}', 'active', 'B', 6000, false);
insert into public.shop_members (shop_id, user_id, role) values
  ('50000000-0000-0000-0000-0000000000a2', '00000000-0000-0000-0000-0000000000a2', 'owner'),
  ('50000000-0000-0000-0000-0000000000a3', '00000000-0000-0000-0000-0000000000a3', 'owner');

-- c1: the main Direct Service; c2: local purchase; c3: decline + staff; c4: an inspection
insert into public.cases (id, customer_id, home_id, trade, job_type, status, title, city_tier, estimate_paise) values
  ('30000000-0000-0000-0000-0000000000a1', '00000000-0000-0000-0000-0000000000a0', '20000000-0000-0000-0000-0000000000a0', 'electrical', 'quick_fix', 'in_progress', 'Fan not running', 1, 17800),
  ('30000000-0000-0000-0000-0000000000a2', '00000000-0000-0000-0000-0000000000a0', '20000000-0000-0000-0000-0000000000a0', 'electrical', 'quick_fix', 'in_progress', 'Clamp a pipe', 1, 17800),
  ('30000000-0000-0000-0000-0000000000a3', '00000000-0000-0000-0000-0000000000a0', '20000000-0000-0000-0000-0000000000a0', 'electrical', 'quick_fix', 'in_progress', 'Rewire a socket', 1, 17800);
insert into public.cases (id, customer_id, home_id, trade, job_type, status, title, description, city_tier, estimate_paise) values
  ('30000000-0000-0000-0000-0000000000a4', '00000000-0000-0000-0000-0000000000a0', '20000000-0000-0000-0000-0000000000a0', 'electrical', 'diagnose_and_fix', 'inspected',
   'Sparks from a socket', 'Sparks from the kitchen socket when the mixer runs', 2, 9900);
insert into public.case_items (case_id, service_id, quantity, unit_price_paise)
select '30000000-0000-0000-0000-0000000000a4', s.id, 1, 9900
  from public.services s where s.trade = 'electrical' and s.job_type = 'diagnose_and_fix' and s.is_active limit 1;
insert into public.jobs (id, case_id, pro_id, status, accepted_at, started_at) values
  ('40000000-0000-0000-0000-0000000000a1', '30000000-0000-0000-0000-0000000000a1', '00000000-0000-0000-0000-0000000000a1', 'started', now(), now()),
  ('40000000-0000-0000-0000-0000000000a2', '30000000-0000-0000-0000-0000000000a2', '00000000-0000-0000-0000-0000000000a1', 'started', now(), now()),
  ('40000000-0000-0000-0000-0000000000a3', '30000000-0000-0000-0000-0000000000a3', '00000000-0000-0000-0000-0000000000a1', 'started', now(), now()),
  ('40000000-0000-0000-0000-0000000000a4', '30000000-0000-0000-0000-0000000000a4', '00000000-0000-0000-0000-0000000000a1', 'started', now(), now());

insert into public.cases (id, customer_id, home_id, trade, job_type, status, title, city_tier, estimate_paise) values
  ('30000000-0000-0000-0000-0000000000a5', '00000000-0000-0000-0000-0000000000a0', '20000000-0000-0000-0000-0000000000a0', 'electrical', 'quick_fix', 'in_progress', 'Fit a switch', 1, 17800);
insert into public.jobs (id, case_id, pro_id, status, accepted_at, started_at) values
  ('40000000-0000-0000-0000-0000000000a5', '30000000-0000-0000-0000-0000000000a5', '00000000-0000-0000-0000-0000000000a1', 'started', now(), now());

create function pg_temp.act_as(who text, roles text default '') returns void language sql as $$
  select set_config('request.jwt.claims',
    format('{"sub":"00000000-0000-0000-0000-0000000000%s","role":"authenticated","app_metadata":{"roles":[%s]}}', who, roles), true);
$$;
create function pg_temp.pid(c text) returns uuid language sql security definer as $$ select id from public.parts where code = c $$;
create function pg_temp.sid(n text) returns uuid language sql security definer as $$ select id from public.shops where name = n $$;
create function pg_temp.prod(s text, n text) returns uuid language sql security definer as $$
  select i.id from public.shop_inventory i where i.shop_id = pg_temp.sid(s) and i.name = n and i.deleted_at is null $$;
create function pg_temp.case_of(n int) returns uuid language sql as $$ select ('30000000-0000-0000-0000-0000000000a' || n)::uuid $$;
create function pg_temp.job_of(n int) returns uuid language sql as $$ select ('40000000-0000-0000-0000-0000000000a' || n)::uuid $$;
-- the item of a case for a part code: the original line, or with p_newest the "I need more" line added to it
create function pg_temp.it(n int, c text, p_newest boolean default false) returns uuid language sql security definer as $$
  select i.id from public.material_request_items i join public.material_requests r on r.id = i.request_id
   where r.case_id = pg_temp.case_of(n) and i.part_id = pg_temp.pid(c) and i.status <> 'cancelled'
     and (i.parent_item_id is not null) = p_newest
   order by i.id limit 1 $$;
create function pg_temp.fld(i uuid, col text) returns text language plpgsql security definer as $$
declare r text;
begin execute format('select %I::text from public.material_request_items where id = $1', col) into r using i; return r; end $$;
create function pg_temp.req(n int) returns uuid language sql security definer as $$
  select id from public.material_requests where case_id = pg_temp.case_of(n) $$;
create function pg_temp.need(c text, q numeric, brand text default null, specs jsonb default null, note text default null) returns jsonb language sql as $$
  select jsonb_build_object('part_id', pg_temp.pid(c), 'qty', q, 'brand', brand, 'specs', specs, 'note', note) $$;
create function pg_temp.notes(who text, k text) returns int language sql security definer as $$
  select count(*)::int from public.notifications where user_id = ('00000000-0000-0000-0000-0000000000' || who)::uuid and kind = k $$;
create function pg_temp.search1() returns jsonb language sql security definer as $$
  select public.shops_for_materials(17.38, 78.48,
    jsonb_build_array(jsonb_build_object('part_id', pg_temp.pid('el_p_fan_regulator'), 'qty', 2, 'item_id', pg_temp.it(1, 'el_p_fan_regulator'))),
    null, 'best', 10, false, pg_temp.case_of(1)) $$;
create function pg_temp.shop_row(s jsonb, n text) returns jsonb language sql as $$
  select e from jsonb_array_elements(s) e where e ->> 'name' = n $$;

-- ================================================================ 1. Shop products
set local role authenticated;
select pg_temp.act_as('a2');
select lives_ok($$select public.shop_save_product(pg_temp.sid('Alpha Shop'), null, pg_temp.pid('el_p_fan_regulator'), 'Havells 5-step regulator',
  'Havells', 'R5', '{"steps":"5"}', 'White, 5 step', 17000, 10)$$, 'A shop lists a product with brand, model and specifications');
select lives_ok($$select public.shop_save_product(pg_temp.sid('Alpha Shop'), null, pg_temp.pid('el_p_fan_regulator'), 'Anchor 5-step regulator',
  'Anchor', 'A5', '{"steps":"5"}', null, 15000, 10)$$, 'and a second brand of the same type');
select is(jsonb_array_length(public.shop_products(pg_temp.sid('Alpha Shop'))), 2, 'Both products are on the shop''s list');
select throws_ok($$select public.shop_save_product(pg_temp.sid('Alpha Shop'), null, pg_temp.pid('el_p_fan_regulator'), 'havells 5-step regulator',
  'HAVELLS', 'r5', '{}', null, 17000, 10)$$, 'P0001', 'product_exists', 'The same brand and model cannot be listed twice');
select throws_ok($$select public.shop_save_product(pg_temp.sid('Alpha Shop'), null, pg_temp.pid('el_p_fan_regulator'), 'Free regulator',
  null, null, '{}', null, 0, 10)$$, 'P0001', 'invalid_price', 'A zero price is refused');
select throws_ok($$select public.shop_save_product(pg_temp.sid('Alpha Shop'), null, pg_temp.pid('el_p_fan_regulator'), 'Odd regulator',
  null, null, '{"steps":5}', null, 100, 10)$$, 'P0001', 'invalid_product', 'A specification must be text');
select throws_ok($$select public.shop_save_product(pg_temp.sid('Alpha Shop'), null, pg_temp.pid('other_electrical'), 'Anything',
  null, null, '{}', null, 100, 10)$$, 'P0001', 'invalid_part', 'The generic "Other material" type cannot be stocked');
select throws_ok($$select public.shop_set_product_photos(pg_temp.sid('Alpha Shop'), pg_temp.prod('Alpha Shop', 'Havells 5-step regulator'),
  array['50000000-0000-0000-0000-0000000000a3/x.jpg'])$$, 'P0001', 'invalid_photos', 'Photos must be in the shop''s own folder');
select lives_ok($$select public.shop_set_product_photos(pg_temp.sid('Alpha Shop'), pg_temp.prod('Alpha Shop', 'Havells 5-step regulator'),
  array['50000000-0000-0000-0000-0000000000a2/r5.jpg'])$$, 'and a photo in it is accepted');
select pg_temp.act_as('a4');
select throws_ok($$select public.shop_save_product(pg_temp.sid('Alpha Shop'), null, pg_temp.pid('el_p_fan_regulator'), 'Sneaky',
  null, null, '{}', null, 100, 10)$$, 'P0001', 'not_found', 'A stranger cannot list a product for the shop');
select pg_temp.act_as('a3');
select lives_ok($$select public.shop_save_product(pg_temp.sid('Beta Shop'), null, pg_temp.pid('el_p_fan_regulator'), 'Havells 5-step regulator',
  'Havells', 'R5', '{"steps":"5","colour":"white"}', null, 18000, 10)$$, 'Another shop lists the same brand, with a colour');
select lives_ok($$select public.shop_save_product(pg_temp.sid('Beta Shop'), null, pg_temp.pid('el_p_fan_capacitor'), 'Fan capacitor 2.5uF',
  null, null, '{}', null, 6000, 10)$$, 'and a fan capacitor');
select is(jsonb_array_length(public.shop_catalogue(pg_temp.sid('Beta Shop'))) > 20, true, 'The older per-type catalogue still works');
-- staff hide a product
select pg_temp.act_as('a4');
select throws_ok($$select public.staff_hide_product(pg_temp.prod('Alpha Shop', 'Anchor 5-step regulator'), true)$$, 'P0001', 'not_found', 'Only staff can hide a product');
select pg_temp.act_as('a5', '"ops"');
select lives_ok($$select public.staff_hide_product(pg_temp.prod('Alpha Shop', 'Anchor 5-step regulator'), true)$$, 'Staff hide a product');
select pg_temp.act_as('a2');
select throws_ok($$select public.shop_save_product(pg_temp.sid('Alpha Shop'), pg_temp.prod('Alpha Shop', 'Anchor 5-step regulator'),
  pg_temp.pid('el_p_fan_regulator'), 'Anchor 5-step regulator', 'Anchor', 'A5', '{"steps":"5"}', null, 15000, 10, true)$$, 'P0001', 'invalid_step',
  'and the shop cannot show it again');
select pg_temp.act_as('a5', '"ops"');
select lives_ok($$select public.staff_hide_product(pg_temp.prod('Alpha Shop', 'Anchor 5-step regulator'), false)$$, 'Staff release it');
select pg_temp.act_as('a2');
select lives_ok($$select public.shop_save_product(pg_temp.sid('Alpha Shop'), pg_temp.prod('Alpha Shop', 'Anchor 5-step regulator'),
  pg_temp.pid('el_p_fan_regulator'), 'Anchor 5-step regulator', 'Anchor', 'A5', '{"steps":"5"}', null, 15000, 10, true)$$, 'and the shop lists it again');

-- ================================================================ 2. Exact matching
select pg_temp.act_as('a1');
select throws_ok($$select public.pro_request_materials(pg_temp.job_of(1), jsonb_build_array(jsonb_build_object('part_id', pg_temp.pid('el_p_fan_regulator'), 'qty', 2,
  'specs', (select jsonb_object_agg('k' || g, 'v') from generate_series(1, 11) g))))$$, 'P0001', 'invalid_items', 'A need with more than ten specifications is refused');
select lives_ok($$select public.pro_request_materials(pg_temp.job_of(1), jsonb_build_array(
  pg_temp.need('el_p_fan_regulator', 2, 'Havells', '{"steps":"5","colour":"white"}', 'Hall fan')))$$, 'The expert states the need: type, quantity, brand and specifications');
select is(pg_temp.fld(pg_temp.it(1, 'el_p_fan_regulator'), 'need_brand'), 'Havells', 'The need is kept on the line');
select is(jsonb_array_length((select e -> 'lines' -> 0 -> 'products' from jsonb_array_elements(pg_temp.search1()) e where e ->> 'name' = 'Alpha Shop')), 1,
  'A product of another brand is never offered (only the Havells one)');
select is((pg_temp.shop_row(pg_temp.search1(), 'Alpha Shop') -> 'lines' -> 0 ->> 'match'), 'unconfirmed',
  'A product that does not state the colour is "unconfirmed"');
select is((pg_temp.shop_row(pg_temp.search1(), 'Beta Shop') -> 'lines' -> 0 ->> 'match'), 'exact', 'one that states everything is "exact"');
select is((pg_temp.shop_row(pg_temp.search1(), 'Alpha Shop') ->> 'suitable'), 'false', 'An unconfirmed shop is not suitable on its own');
select is((pg_temp.shop_row(pg_temp.search1(), 'Beta Shop') ->> 'suitable'), 'true', 'an exact one is');
select is(jsonb_array_length(public.shops_for_materials(17.38, 78.48,
  jsonb_build_array(jsonb_build_object('part_id', pg_temp.pid('el_p_fan_regulator'), 'qty', 1, 'brand', 'Polycab')), null, 'best', 10, false)), 0,
  'Nothing is offered when no product has the requested brand');
select is(jsonb_array_length(public.shops_for_materials(17.38, 78.48,
  jsonb_build_array(jsonb_build_object('part_id', pg_temp.pid('el_p_switch_6a'), 'qty', 1)), null, 'best', 10, false)), 0,
  'and no other type stands in for a type nobody stocks');
select pg_temp.act_as('a5', '"ops"');
select lives_ok($$select public.staff_set_equivalent(pg_temp.pid('el_p_switch_6a'), pg_temp.pid('el_p_fan_capacitor'), true, 'test pair')$$, 'Staff record two types as equivalent');
select pg_temp.act_as('a4');
select throws_ok($$select public.staff_set_equivalent(pg_temp.pid('el_p_switch_6a'), pg_temp.pid('el_p_fan_regulator'), true)$$, 'P0001', 'not_found', 'only staff can');
select pg_temp.act_as('a1');
select is((public.shops_for_materials(17.38, 78.48,
  jsonb_build_array(jsonb_build_object('part_id', pg_temp.pid('el_p_switch_6a'), 'qty', 1)), null, 'best', 10, false) -> 0 -> 'lines' -> 0 ->> 'match'), 'alternative',
  'Then the other type is offered, marked as an alternative');
select pg_temp.act_as('a5', '"ops"');
select is(jsonb_array_length(public.staff_equivalents()), 1, 'Staff can list the recorded equivalents');
select lives_ok($$select public.staff_set_equivalent(pg_temp.pid('el_p_switch_6a'), pg_temp.pid('el_p_fan_capacitor'), false)$$, 'and remove one');

-- ================================================================ 3. Propose, decline, replace, approve
select pg_temp.act_as('a1');
select throws_ok($$select public.pro_propose_shop(pg_temp.req(1), pg_temp.sid('Alpha Shop'))$$, 'P0001', 'confirm_product',
  'An unconfirmed product needs the expert''s confirmation');
select throws_ok($$select public.pro_propose_shop(pg_temp.req(1), pg_temp.sid('Alpha Shop'), null, 'pickup',
  jsonb_build_array(jsonb_build_object('item_id', pg_temp.it(1, 'el_p_fan_regulator'), 'inventory_id', pg_temp.prod('Alpha Shop', 'Anchor 5-step regulator'))), true)$$,
  'P0001', 'product_not_suitable', 'A product of another brand cannot be proposed even when confirmed');
select lives_ok($$select public.pro_propose_shop(pg_temp.req(1), pg_temp.sid('Alpha Shop'), null, 'pickup', null, true)$$, 'Confirmed, the product is proposed');
select is(pg_temp.fld(pg_temp.it(1, 'el_p_fan_regulator'), 'proposed_inventory_id'), pg_temp.prod('Alpha Shop', 'Havells 5-step regulator')::text,
  'the exact product is pinned on the line');
select is(pg_temp.notes('a0', 'material_approval') >= 1, true, 'The customer gets an alert to approve');
select pg_temp.act_as('a0');
select lives_ok($$select public.customer_decide_material(pg_temp.it(1, 'el_p_fan_regulator'), false)$$, 'The customer declines it');
select is(pg_temp.fld(pg_temp.it(1, 'el_p_fan_regulator'), 'status'), 'requested', 'The line stays open (it is not cancelled)');
select is((pg_temp.fld(pg_temp.it(1, 'el_p_fan_regulator'), 'declined_at') is not null)
          and pg_temp.fld(pg_temp.it(1, 'el_p_fan_regulator'), 'proposed_at') is null, true, 'marked declined, with the proposal cleared');
select is(pg_temp.fld(pg_temp.it(1, 'el_p_fan_regulator'), 'declined_inventory_ids'),
          '{' || pg_temp.prod('Alpha Shop', 'Havells 5-step regulator') || '}', 'and the declined product is remembered');
select pg_temp.act_as('a1');
select is(pg_temp.notes('a1', 'material_decision') >= 1, true, 'The expert is told');
select throws_ok($$select public.advance_job(pg_temp.job_of(1), 'work_done')$$, 'P0001', 'materials_pending', 'Work cannot be marked done while a declined material is open');
select throws_ok($$select public.pro_cancel_item(pg_temp.it(1, 'el_p_fan_regulator'))$$, 'P0001', 'material_declined', 'and he cannot cancel the declined line to get round it');
select is(pg_temp.shop_row(pg_temp.search1(), 'Alpha Shop') is null, true, 'The declined product is not offered again');
select lives_ok($$select public.pro_propose_shop(pg_temp.req(1), pg_temp.sid('Beta Shop'))$$, 'He proposes an exact product at another shop');
select pg_temp.act_as('a0');
select is(exists (select 1 from jsonb_array_elements(public.customer_material_options(pg_temp.case_of(1))) e where e ? 'phone' or e ? 'address'), false,
  'The customer''s options never show a shop phone or address');
select throws_ok($$select public.customer_approve_materials(pg_temp.case_of(1), null, null, 1)$$, 'P0001', 'price_changed', 'A changed price is refused');
select lives_ok($$select public.customer_approve_materials(pg_temp.case_of(1), null, 'pickup', 36000)$$, 'The customer approves the replacement');
select is(pg_temp.fld(pg_temp.it(1, 'el_p_fan_regulator'), 'inventory_id'), pg_temp.prod('Beta Shop', 'Havells 5-step regulator')::text,
  'and the order is for that exact product');
select pg_temp.act_as('a1');
select throws_ok($$select public.advance_job(pg_temp.job_of(1), 'work_done')$$, 'P0001', 'materials_pending', 'Work is still blocked until the material is supplied');
-- more quantity
select lives_ok($$select public.pro_request_more(pg_temp.it(1, 'el_p_fan_regulator'), 1)$$, 'The expert asks for one more');
select throws_ok($$select public.pro_request_more(pg_temp.it(1, 'el_p_fan_regulator'), 1)$$, 'P0001', 'invalid_items', 'but only one extra line is open at a time');
select is(pg_temp.fld(pg_temp.it(1, 'el_p_fan_regulator', true), 'need_brand'), 'Havells', 'The extra line keeps the need');
select lives_ok($$select public.pro_propose_shop(pg_temp.req(1), pg_temp.sid('Beta Shop'), array[pg_temp.it(1, 'el_p_fan_regulator', true)])$$, 'and goes through the same proposal');
select pg_temp.act_as('a0');
select lives_ok($$select public.customer_approve_materials(pg_temp.case_of(1), null, 'pickup', 18000)$$, 'and approval');
select pg_temp.act_as('a3');
select lives_ok($$select public.shop_accept_order((select order_id from public.material_request_items where id = pg_temp.it(1, 'el_p_fan_regulator')))$$,
  'The shop accepts the whole order in one step');
select lives_ok($$select public.shop_mark_ready((select order_id from public.material_request_items where id = pg_temp.it(1, 'el_p_fan_regulator')))$$, 'readies it');
select lives_ok($$select public.shop_hand_over(pg_temp.it(1, 'el_p_fan_regulator'), 2)$$, 'hands over the first line');
select lives_ok($$select public.shop_hand_over(pg_temp.it(1, 'el_p_fan_regulator', true), 1)$$, 'and the extra one');
select pg_temp.act_as('a1');
select lives_ok($$select public.pro_receive_item(pg_temp.it(1, 'el_p_fan_regulator'), 2)$$, 'The expert counts both');
select lives_ok($$select public.pro_receive_item(pg_temp.it(1, 'el_p_fan_regulator', true), 1)$$, '..');
select lives_ok($$select public.pro_report_use(pg_temp.it(1, 'el_p_fan_regulator'), 2)$$, 'and reports the use');
select lives_ok($$select public.pro_report_use(pg_temp.it(1, 'el_p_fan_regulator', true), 1)$$, '...');
select lives_ok($$select public.advance_job(pg_temp.job_of(1), 'work_done')$$, 'With everything supplied the work can be marked done');
select is(public.job_bill(pg_temp.case_of(1)) ->> 'total_paise', '71800', 'The bill is the labour plus the 3 regulators used');
select lives_ok($$select public.collect_cash(pg_temp.job_of(1))$$, 'and cash is collected');

-- ================================================================ 4. Local-shop fallback (case 2)
select lives_ok($$select public.pro_request_materials(pg_temp.job_of(2), jsonb_build_array(
  pg_temp.need('el_p_fan_regulator', 1, 'Anchor'), pg_temp.need('other_electrical', 2, null, null, 'Brass clamp 20mm')))$$, 'Case 2: a regulator a shop has and a clamp nobody stocks');
select is(public.case_materials(pg_temp.case_of(2)) ->> 'local_allowed', 'true', 'The expert is told a local purchase may be allowed (a line nobody supplies)');
select is((select e ->> 'need_note' from jsonb_array_elements(public.case_materials(pg_temp.case_of(2)) -> 'items') e where e ->> 'name_en' like 'Other material%'), 'Brass clamp 20mm',
  'and sees the need note on the line');
select throws_ok($$select public.pro_propose_local(pg_temp.it(2, 'el_p_fan_regulator'), 'Gupta Hardware', 'Ameerpet', 'Anchor regulator', 'Anchor', null, null, 14000)$$,
  'P0001', 'registered_shop_available', 'A local purchase is refused while a registered shop can supply the line');
select pg_temp.act_as('a4');
select throws_ok($$select public.pro_propose_local(pg_temp.it(2, 'other_electrical'), 'Gupta Hardware', 'Ameerpet', 'Brass clamp 20mm', null, null, null, 5000)$$,
  'P0001', 'not_found', 'A stranger cannot propose one');
select pg_temp.act_as('a0');
select throws_ok($$select public.pro_propose_local(pg_temp.it(2, 'other_electrical'), 'Gupta Hardware', 'Ameerpet', 'Brass clamp 20mm', null, null, null, 5000)$$,
  'P0001', 'not_found', 'nor can the customer');
select pg_temp.act_as('a1');
select throws_ok($$select public.pro_propose_local(pg_temp.it(2, 'other_electrical'), 'Gupta Hardware', 'Ameerpet', 'Brass clamp 20mm', null, null, null, 0)$$,
  'P0001', 'invalid_price', 'A zero price is refused');
select lives_ok($$select public.pro_propose_local(pg_temp.it(2, 'other_electrical'), 'Gupta Hardware', 'Ameerpet', 'Brass clamp 20mm', null, null, '{"size":"20mm"}', 5000, 'Nobody near stocks it')$$,
  'When nobody registered can supply, the expert proposes a local shop');
select pg_temp.act_as('a0');
select throws_ok($$select public.customer_approve_local(pg_temp.it(2, 'other_electrical'), 1)$$, 'P0001', 'price_changed', 'The customer must see the right total');
select pg_temp.act_as('a4');
select throws_ok($$select public.customer_approve_local(pg_temp.it(2, 'other_electrical'), 10000)$$, 'P0001', 'not_found', 'A stranger cannot approve');
select pg_temp.act_as('a1');
select throws_ok($$select public.pro_record_local_purchase(pg_temp.it(2, 'other_electrical'), 'x/y.jpg', 8400, 2)$$, 'P0001', 'invalid_step',
  'Nothing is bought or used before the customer approves');
select pg_temp.act_as('a0');
select lives_ok($$select public.customer_approve_local(pg_temp.it(2, 'other_electrical'), 10000)$$, 'The customer approves the local purchase first');
select is(pg_temp.fld(pg_temp.it(2, 'other_electrical'), 'status'), 'approved_local', 'it waits for the purchase');
select pg_temp.act_as('a1');
select throws_ok($$select public.advance_job(pg_temp.job_of(2), 'work_done')$$, 'P0001', 'materials_pending', 'Work cannot finish before the material is bought');
select throws_ok($$select public.pro_record_local_purchase(pg_temp.it(2, 'other_electrical'), '30000000-0000-0000-0000-0000000000a2/none/r.jpg', 8400, 2)$$,
  'P0001', 'invalid_receipt', 'A receipt that was never uploaded is refused');
reset role;
insert into storage.objects (bucket_id, name) values
  ('material-receipts', '30000000-0000-0000-0000-0000000000a2/' || pg_temp.it(2, 'other_electrical') || '/r.jpg'),
  ('material-receipts', '30000000-0000-0000-0000-0000000000a3/other/r.jpg');
set local role authenticated;
select pg_temp.act_as('a1');
select throws_ok($$select public.pro_record_local_purchase(pg_temp.it(2, 'other_electrical'), '30000000-0000-0000-0000-0000000000a3/other/r.jpg', 8400, 2)$$,
  'P0001', 'invalid_receipt', 'A receipt filed under another booking is refused');
select throws_ok($$select public.pro_record_local_purchase(pg_temp.it(2, 'other_electrical'),
  '30000000-0000-0000-0000-0000000000a2/' || pg_temp.it(2, 'other_electrical') || '/r.jpg', 0, 2)$$, 'P0001', 'invalid_price', 'A receipt amount is required');
select throws_ok($$select public.pro_record_local_purchase(pg_temp.it(2, 'other_electrical'),
  '30000000-0000-0000-0000-0000000000a2/' || pg_temp.it(2, 'other_electrical') || '/r.jpg', 8400, 3)$$, 'P0001', 'invalid_qty', 'and he cannot buy more than approved');
select lives_ok($$select public.pro_record_local_purchase(pg_temp.it(2, 'other_electrical'),
  '30000000-0000-0000-0000-0000000000a2/' || pg_temp.it(2, 'other_electrical') || '/r.jpg', 8400, 2)$$, 'With the receipt and its amount the purchase is recorded');
select is(pg_temp.fld(pg_temp.it(2, 'other_electrical'), 'issue_price_paise'), '4200', 'The charge per unit is the lower of the approved (5000) and the receipt (4200) price');
select is((pg_temp.fld(pg_temp.it(2, 'other_electrical'), 'order_id') is null) and (pg_temp.fld(pg_temp.it(2, 'other_electrical'), 'inventory_id') is null), true,
  'There is no shop order and no stock involved');
select lives_ok($$select public.pro_report_use(pg_temp.it(2, 'other_electrical'), 1)$$, 'He reports using one of the two');
select is(public.job_bill(pg_temp.case_of(2)) ->> 'local_materials_paise', '4200', 'The bill has a separate local-material line for what was used');
select is(public.job_bill(pg_temp.case_of(2)) ->> 'materials_paise', '0', 'and nothing in the partner-material line');
select is(public.job_bill(pg_temp.case_of(2)) ->> 'total_paise', '22000', 'The total is labour plus the used local material');
select pg_temp.act_as('a0');
select is(public.job_bill(pg_temp.case_of(2)) ->> 'local_materials_paise', '4200', 'The customer sees the same bill');
select is(public.case_materials(pg_temp.case_of(2)) ->> 'local_allowed', 'false', 'The customer is never offered the expert''s local-purchase control');
select is(public.case_materials(pg_temp.case_of(2)) ->> 'local_billable_paise', '4200', 'and sees the local material as its own total');
select lives_ok($$select public.customer_flag_local_purchase(pg_temp.it(2, 'other_electrical'), 'The price looks too high')$$, 'The customer disputes the purchase');
select pg_temp.act_as('a1');
select throws_ok($$select public.collect_cash(pg_temp.job_of(2))$$, 'P0001', 'materials_open', 'Cash cannot be collected while it is disputed');
select pg_temp.act_as('a5', '"ops"');
select is((select e ->> 'shop_name' from jsonb_array_elements(public.staff_disputes()) e where e ->> 'source' = 'local' limit 1), 'Gupta Hardware',
  'Staff see the local dispute, with the local shop''s name');
select is(jsonb_array_length(public.staff_local_purchases()) >= 1, true, 'and the list of local purchases, to audit against receipts');
select lives_ok($$select public.staff_resolve_local_dispute(
  (select (e ->> 'id')::uuid from jsonb_array_elements(public.staff_disputes()) e where e ->> 'source' = 'local' limit 1), 'charge_as_is', 'Receipt checked')$$,
  'Staff settle it');
select pg_temp.act_as('a0');
select throws_ok($$select public.customer_flag_local_purchase(pg_temp.it(2, 'other_electrical'), 'Raising it again')$$, 'P0001', 'invalid_step',
  'A purchase staff have already settled cannot be disputed a second time');
select pg_temp.act_as('a1');
select lives_ok($$select public.advance_job(pg_temp.job_of(2), 'work_done')$$, 'The job can then be finished');
select lives_ok($$select public.collect_cash(pg_temp.job_of(2))$$, 'and cash collected');
select pg_temp.act_as('a0');
select throws_ok($$select public.customer_flag_local_purchase(pg_temp.it(2, 'other_electrical'), 'Too late now')$$, 'P0001', 'invalid_step',
  'Nothing can be disputed once the job is finished and billed');
reset role;
select is((select local_materials_paise from public.job_payments where case_id = pg_temp.case_of(2)), 4200, 'The local material is recorded on the payment');
select is((select pro_paise::int from public.job_payments where case_id = pg_temp.case_of(2)),
          (select (private.pro_share_of_labour(labour_paise) + parts_paise + priority_paise + local_materials_paise)::int from public.job_payments where case_id = pg_temp.case_of(2)),
          'The expert keeps all of the local material (he paid for it); Fixzeo takes no share of it');
select is((select count(*)::int from public.shop_ledger where item_id = pg_temp.it(2, 'other_electrical')), 0, 'No shop ledger row exists for it');
select is(pg_temp.fld(pg_temp.it(2, 'other_electrical'), 'status'), 'consumed', 'The line is closed; the unused one stays with the expert and is not charged');
select lives_ok($$update public.material_request_items set status = 'disputed' where id = pg_temp.it(2, 'other_electrical')$$,
  'A fully used LOCAL line may still be moved to disputed (the customer can question it until billing)');
select lives_ok($$update public.material_request_items set status = 'consumed' where id = pg_temp.it(2, 'other_electrical')$$,
  'and staff can settle it back to used');
set local role authenticated;

-- ================================================================ 5. Declined local proposal, no acceptable option, staff (case 3)
select pg_temp.act_as('a1');
select lives_ok($$select public.pro_request_materials(pg_temp.job_of(3), jsonb_build_array(
  pg_temp.need('other_electrical', 1, null, null, 'Odd connector'), pg_temp.need('el_p_fan_regulator', 1)))$$, 'Case 3: an odd connector and a regulator');
select lives_ok($$select public.pro_propose_local(pg_temp.it(3, 'other_electrical'), 'Raju Electricals', null, 'Odd connector', null, null, null, 3000)$$, 'A local purchase is proposed for the connector');
select pg_temp.act_as('a0');
select lives_ok($$select public.customer_decide_material(pg_temp.it(3, 'other_electrical'), false)$$, 'The customer declines the local purchase');
select is((pg_temp.fld(pg_temp.it(3, 'other_electrical'), 'local_shop_name') is null) and pg_temp.fld(pg_temp.it(3, 'other_electrical'), 'source') = 'partner'
          and pg_temp.fld(pg_temp.it(3, 'other_electrical'), 'declined_at') is not null, true, 'It is cleared and the line stays open');
select pg_temp.act_as('a1');
select lives_ok($$select public.pro_propose_shop(pg_temp.req(3), pg_temp.sid('Alpha Shop'), array[pg_temp.it(3, 'el_p_fan_regulator')])$$, 'The regulator goes to Alpha');
select pg_temp.act_as('a0');
select lives_ok($$select public.customer_approve_materials(pg_temp.case_of(3))$$, 'the customer approves');
select pg_temp.act_as('a2');
select lives_ok($$select public.shop_reject_order((select order_id from public.material_request_items where id = pg_temp.it(3, 'el_p_fan_regulator')))$$,
  'Alpha rejects the whole order in one step');
select is(pg_temp.fld(pg_temp.it(3, 'el_p_fan_regulator'), 'status'), 'requested', 'The line goes back to be sourced elsewhere');
select pg_temp.act_as('a1');
select throws_ok($$select public.advance_job(pg_temp.job_of(3), 'work_done')$$, 'P0001', 'materials_pending', 'and work stays blocked');
select throws_ok($$select public.collect_cash(pg_temp.job_of(3))$$, 'P0001', 'materials_pending', 'and so does the bill');
select pg_temp.act_as('a4');
select throws_ok($$select public.pro_no_material_option(pg_temp.job_of(3), 'Nobody supplies it')$$, 'P0001', 'not_found', 'A stranger cannot raise a block');
select pg_temp.act_as('a1');
select lives_ok($$select public.pro_no_material_option(pg_temp.job_of(3), 'Nobody supplies the connector')$$, 'The expert reports that there is no acceptable option');
select is(public.pro_no_material_option(pg_temp.job_of(3), 'Again') = (select id from public.material_blocks where case_id = pg_temp.case_of(3)), true,
  'Reporting twice keeps one open block');
select throws_ok($$select public.staff_material_blocks()$$, 'P0001', 'not_found', 'Only staff see the queue');
select pg_temp.act_as('a5', '"ops"');
select is(jsonb_array_length(public.staff_material_blocks()), 1, 'Staff see the blocked booking');
select lives_ok($$select public.staff_resolve_material_block((select id from public.material_blocks where case_id = pg_temp.case_of(3)), 'cancel_lines', 'Customer will buy it himself')$$,
  'and resolve it by hand');
select pg_temp.act_as('a1');
select lives_ok($$select public.advance_job(pg_temp.job_of(3), 'work_done')$$, 'After that the job can finish');
reset role;
select is((select count(*)::int from public.job_payments where case_id = pg_temp.case_of(3)), 0, 'No fee or charge was created by any of this');
set local role authenticated;

-- ================================================================ 5b. An unconfirmed registered product is never silently bypassed (case 5)
select pg_temp.act_as('a2');
select lives_ok($$select public.shop_save_product(pg_temp.sid('Alpha Shop'), null, pg_temp.pid('el_p_switch_6a'), 'Anchor modular switch', 'Anchor', null, '{}', null, 4000, 20, true)$$,
  'A shop lists a switch that does not state its colour');
select pg_temp.act_as('a1');
select lives_ok($$select public.pro_request_materials(pg_temp.job_of(5), jsonb_build_array(pg_temp.need('el_p_switch_6a', 1, 'Anchor', '{"colour":"white"}')))$$,
  'The expert asks for a white Anchor switch');
select is((select e ->> 'needs_confirmation' from jsonb_array_elements(public.shops_for_materials(17.38, 78.48,
  jsonb_build_array(jsonb_build_object('part_id', pg_temp.pid('el_p_switch_6a'), 'qty', 1, 'item_id', pg_temp.it(5, 'el_p_switch_6a'))), null, 'best', 10, false, pg_temp.case_of(5))) e
  where e ->> 'name' = 'Alpha Shop'), 'true', 'The registered shop is waiting for the expert to check it');
select throws_ok($$select public.pro_propose_local(pg_temp.it(5, 'el_p_switch_6a'), 'Gupta Hardware', null, 'Anchor switch', null, null, null, 3500)$$, 'P0001', 'registered_shop_available',
  'A local purchase is refused while a registered product only needs checking');
select is(public.case_materials(pg_temp.case_of(5)) ->> 'local_allowed', 'false', 'and the app is told the fallback is not available');
select pg_temp.act_as('a4');
select throws_ok($$select public.pro_shop_cannot_supply(pg_temp.it(5, 'el_p_switch_6a'), pg_temp.sid('Alpha Shop'), 'Colour not available')$$, 'P0001', 'not_found',
  'Only the expert on the booking can say a shop cannot supply');
select pg_temp.act_as('a1');
select throws_ok($$select public.pro_shop_cannot_supply(pg_temp.it(5, 'el_p_switch_6a'), pg_temp.sid('Alpha Shop'), 'x')$$, 'P0001', 'invalid_items', 'and must give a reason');
select throws_ok($$select public.pro_shop_cannot_supply(pg_temp.it(5, 'el_p_switch_6a'), pg_temp.sid('Beta Shop'), 'Colour not available')$$, 'P0001', 'invalid_step',
  'and only for a shop that is waiting for that check');
select is(public.pro_shop_cannot_supply(pg_temp.it(5, 'el_p_switch_6a'), pg_temp.sid('Alpha Shop'), 'Called the shop: only black') ->> 'local_allowed', 'true',
  'After checking and saying the shop cannot supply a white one, the fallback opens');
select is(jsonb_array_length((select unsuitable_notes from public.material_request_items where id = pg_temp.it(5, 'el_p_switch_6a'))), 1, 'The reason is kept for staff');
select lives_ok($$select public.pro_propose_local(pg_temp.it(5, 'el_p_switch_6a'), 'Gupta Hardware', null, 'Anchor white switch', null, null, null, 3500)$$, 'Now the local purchase can be proposed');
select pg_temp.act_as('a0');
select lives_ok($$select public.customer_approve_local(pg_temp.it(5, 'el_p_switch_6a'), 3500)$$, 'and the customer still has to approve it');

-- ================================================================ 6. Inspection is unchanged
select pg_temp.act_as('a1');
select lives_ok($$select public.pro_request_materials(pg_temp.job_of(4), jsonb_build_array(pg_temp.need('other_electrical', 1)), 'quote')$$, 'An inspection can still list materials');
select throws_ok($$select public.pro_propose_local(pg_temp.it(4, 'other_electrical'), 'Gupta Hardware', null, 'Clamp', null, null, null, 100)$$, 'P0001', 'invalid_step',
  'but a local purchase is not offered for an inspection job');

-- ================================================================ 7. Access
reset role;
select is(has_function_privilege('anon', 'public.pro_propose_local(uuid, text, text, text, text, text, jsonb, integer, text)', 'execute'), false, 'Signed-out visitors cannot propose a local purchase');
select is(has_function_privilege('anon', 'public.shop_save_product(uuid, uuid, uuid, text, text, text, jsonb, text, integer, numeric, boolean)', 'execute'), false, 'or list products');
select is(has_function_privilege('authenticated', 'private.match_level(uuid, text, text, jsonb, uuid, text, text, jsonb)', 'execute'), false, 'The matching helper is not callable from outside');
select is(has_table_privilege('anon', 'public.material_blocks', 'select'), false, 'Blocks are not readable by visitors');
select is((select public from storage.buckets where id = 'material-receipts'), false, 'Receipts are stored in a private bucket');
select is((select public from storage.buckets where id = 'shop-products'), true, 'and product photos in a public one');
select is((select count(*)::int from pg_policies where schemaname = 'storage' and tablename = 'objects' and policyname ilike '%receipts%'), 2,
  'Only the expert on the case may add a receipt, and only its parties and staff may read it');

select * from finish();
rollback;
