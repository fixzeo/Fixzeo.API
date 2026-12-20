-- The eight acceptance scenarios of the material procurement feature, end to end, through the public functions.
-- Users: e0 customer, e1 expert (regular), e2 shop A owner (registers in the app), e3 staff, e4 appliance expert
-- (owns a workshop), e5 shop B owner, e6 shop C owner, e7 stranger.
-- Dispatch (matching and offers) has its own tests: here the booked case is handed to the expert by inserting the job.
-- Run with: npx supabase test db
begin;
create extension if not exists pgtap with schema extensions;
select plan(96);
update private.settings set value = '1' where key = 'direct_slot_days_ahead';
update private.settings set value = 'false' where key = 'slot_coverage_required';

insert into auth.users (id, phone, aud, role) select ('00000000-0000-0000-0000-0000000000e' || n)::uuid, '91912340050' || n, 'authenticated', 'authenticated'
  from generate_series(0, 7) n;
update public.pros set is_online = false;
insert into public.pros (id, full_name, trades, status, level, is_online, last_seen_at) values
  ('00000000-0000-0000-0000-0000000000e1', 'Regular Expert', '{electrical}', 'active', 3, false, now()),
  ('00000000-0000-0000-0000-0000000000e4', 'Appliance Expert', '{appliances}', 'active', 3, false, now());
insert into public.homes (id, owner_id, address_line, pincode, location) values
  ('20000000-0000-0000-0000-0000000000e0', '00000000-0000-0000-0000-0000000000e0', 'Flat 7, Scenario Test', '500001',
   extensions.st_setsrid(extensions.st_makepoint(78.4800, 17.3800), 4326)::extensions.geography);
delete from public.shops;
update private.settings set value = '500' where key = 'shop_commission_bps';

create function pg_temp.act_as(who text, roles text default '') returns void language sql as $$
  select set_config('request.jwt.claims',
    format('{"sub":"00000000-0000-0000-0000-0000000000%s","role":"authenticated","app_metadata":{"roles":[%s]}}', who, roles), true);
$$;
create function pg_temp.q(s text) returns text language plpgsql security definer as $$
declare r text;
begin execute s into r; return r; end $$;
create function pg_temp.pid(c text) returns uuid language sql security definer as $$ select id from public.parts where code = c $$;
create function pg_temp.sid(n text) returns uuid language sql security definer as $$ select id from public.shops where name = n $$;
create function pg_temp.cs(k text) returns uuid language sql as $$ select ('30000000-0000-0000-0000-0000000000' || k)::uuid $$;
create function pg_temp.jb(k text) returns uuid language sql as $$ select ('40000000-0000-0000-0000-0000000000' || k)::uuid $$;
create function pg_temp.it(k text, c text) returns uuid language sql security definer as $$
  select i.id from public.material_request_items i join public.material_requests r on r.id = i.request_id
   where r.case_id = pg_temp.cs(k) and i.part_id = pg_temp.pid(c) and i.status <> 'cancelled' order by i.created_at desc limit 1 $$;
create function pg_temp.f(k text, c text, col text) returns text language plpgsql security definer as $$
declare r text;
begin
  execute format('select %I::text from public.material_request_items where id = $1', col) into r using pg_temp.it(k, c);
  return r;
end $$;
create function pg_temp.req(k text) returns uuid language sql security definer as $$
  select id from public.material_requests where case_id = pg_temp.cs(k) $$;
create function pg_temp.ordid(k text) returns uuid language sql security definer as $$
  select o.id from public.procurement_orders o join public.material_requests r on r.id = o.request_id where r.case_id = pg_temp.cs(k) $$;
create function pg_temp.stock(s text, c text) returns text language sql security definer as $$
  select stock_qty::text || '/' || reserved_qty::text from public.shop_inventory where shop_id = pg_temp.sid(s) and part_id = pg_temp.pid(c) $$;
create function pg_temp.items(variadic q text[]) returns jsonb language sql security definer as $$
  select jsonb_agg(jsonb_build_object('part_id', pg_temp.pid(split_part(x, ':', 1)), 'qty', split_part(x, ':', 2)::numeric)) from unnest(q) x $$;
create function pg_temp.svc(code text, qty int, price int) returns jsonb language sql as $$
  select jsonb_build_object('service_id', (select id from public.services where services.code = $1), 'quantity', qty, 'unit_price_paise', price) $$;
create function pg_temp.slot() returns timestamptz language sql as $$
  select (((now() at time zone 'Asia/Kolkata')::date + 1) + '10:00'::time) at time zone 'Asia/Kolkata' $$;
create function pg_temp.reg() returns jsonb language sql as $$
  select jsonb_build_array(jsonb_build_object('service_id', (select id from public.services where code = 'el_fan_regulator'), 'quantity', 1)) $$;
-- a quick fix has a minimum order, so the regulator is booked together with another small service
create function pg_temp.booking() returns jsonb language sql as $$
  select pg_temp.reg() || jsonb_build_array(jsonb_build_object(
    'service_id', (select id from public.services where code = 'el_light_not_working'), 'quantity', 2)) $$;
create function pg_temp.paid(k text, col text) returns text language plpgsql security definer as $$
declare r text;
begin execute format('select %I::text from public.job_payments where case_id = $1', col) into r using pg_temp.cs(k); return r; end $$;
create function pg_temp.ledger(s text) returns integer language sql security definer as $$
  select coalesce(sum(amount_paise), 0)::int from public.shop_ledger where shop_id = pg_temp.sid(s) $$;
create function pg_temp.service_total(k text) returns integer language sql security definer as $$
  select sum(unit_price_paise * quantity)::int from public.case_items where case_id = pg_temp.cs(k) $$;
create function pg_temp.sold(k text, c text) returns integer language sql security definer as $$
  select sum(amount_paise)::int from public.shop_ledger where kind = 'sale' and item_id = pg_temp.it(k, c) $$;
create function pg_temp.events(k text, c text) returns integer language sql security definer as $$
  select count(*)::int from public.material_events where item_id = pg_temp.it(k, c) $$;
create function pg_temp.open_dispute() returns uuid language sql security definer as $$
  select id from public.procurement_disputes where status = 'open' order by created_at limit 1 $$;
create function pg_temp.the_settlement() returns uuid language sql security definer as $$
  select id from public.shop_settlements limit 1 $$;
-- one full hand-over: the shop reserves, readies and hands over; the expert counts
create function pg_temp.fetch(k text, shop_owner text, pro text, c text, q numeric) returns void language plpgsql as $$
begin
  -- a shop price far above the approved list price waits for the customer (asserted in scenario 2)
  perform pg_temp.act_as('e0');
  begin
    perform public.customer_decide_material(pg_temp.it(k, c), true);
  exception when others then null;
  end;
  perform pg_temp.act_as(shop_owner);
  perform public.shop_confirm_item(pg_temp.it(k, c), q);
  perform public.shop_mark_ready(pg_temp.ordid(k));
  perform public.shop_hand_over(pg_temp.it(k, c), q);
  perform pg_temp.act_as(pro);
  perform public.pro_receive_item(pg_temp.it(k, c), q);
end $$;

set local role authenticated;

-- =============================================================== Scenario 7: a new shop registers, is approved, lists stock
select pg_temp.act_as('e2');
select lives_ok($$select public.shop_register(jsonb_build_object('name', 'Shop A', 'phone', '9123400502', 'address', 'Main Road, Test Town',
  'pincode', '500001', 'lat', 17.381, 'lng', 78.481, 'abilities', jsonb_build_array('parts'), 'owner_name', 'Asha Rao',
  'service_radius_m', 6000, 'payout_upi', 'a@upi',
  'schedule', (select jsonb_agg(jsonb_build_object('weekday', d, 'opens', '00:00', 'closes', '23:59')) from generate_series(0, 6) d)))$$,
  'S7: a new shop registers inside the app');
select throws_ok($$select public.shop_set_stock(pg_temp.sid('Shop A'), pg_temp.pid('el_p_fan_regulator'), 16900, 20)$$, 'P0001', 'invalid_step',
  'S7: it cannot list stock before it is approved');
select lives_ok($$select public.shop_add_document(pg_temp.sid('Shop A'), k, pg_temp.sid('Shop A')::text || '/' || k || '.jpg')
  from unnest(array['id_proof', 'address_proof', 'shopfront']) k$$, 'S7: it uploads its verification papers');
select lives_ok($$select public.shop_submit(pg_temp.sid('Shop A'))$$, 'S7: and submits for verification');
select pg_temp.act_as('e3', '"ops"');
select lives_ok($$select public.staff_review_document(id, 'accepted') from public.shop_documents where shop_id = pg_temp.sid('Shop A')$$,
  'S7: staff approve the papers');
reset role;
-- the in-person visit details are recorded by staff
update public.shops set visited_at = now(), licence_note = 'GST 36AAAAA0000A1Z5', owner_id_last4 = '1234', deposit_paise = 500000,
  address_proof_kind = 'licence' where name = 'Shop A';
set local role authenticated;
select pg_temp.act_as('e3', '"ops"');
select lives_ok($$select public.staff_set_shop_status(pg_temp.sid('Shop A'), 'active')$$, 'S7: staff activate the shop');
select pg_temp.act_as('e2');
select lives_ok($$select public.shop_set_stock(pg_temp.sid('Shop A'), pg_temp.pid('el_p_fan_regulator'), 16900, 20)$$,
  'S7: the approved shop lists a catalogue material with its own price and stock');
select lives_ok($$select public.shop_set_stock(pg_temp.sid('Shop A'), pg_temp.pid('el_p_fan_capacitor'), 6800, 20)$$, 'S7: and a second one');
select is(jsonb_array_length(public.shop_stock_history(pg_temp.sid('Shop A'), pg_temp.pid('el_p_fan_regulator')) -> 'moves'), 1,
  'S7: the stock change is in its history');
select pg_temp.act_as('e7');
select throws_ok($$select public.shop_set_stock(pg_temp.sid('Shop A'), pg_temp.pid('el_p_fan_regulator'), 1, 1)$$, 'P0001', 'not_found',
  'S7: a stranger cannot change its stock');

-- =============================================================== Scenario 4: three shops, same material, different price and stock
reset role;
insert into public.shops (id, name, address, pincode, location, phone, abilities, status, owner_name, service_radius_m, delivers) values
  ('50000000-0000-0000-0000-0000000000e5', 'Shop B', 'Far Road', '500001',
   extensions.st_setsrid(extensions.st_makepoint(78.50, 17.40), 4326)::extensions.geography, '9123400505', '{parts}', 'active', 'B', 9000, false),
  ('50000000-0000-0000-0000-0000000000e6', 'Shop C', 'Mid Road', '500001',
   extensions.st_setsrid(extensions.st_makepoint(78.49, 17.39), 4326)::extensions.geography, '9123400506', '{parts}', 'active', 'C', 9000, false);
insert into public.shop_members (shop_id, user_id, role) values
  ('50000000-0000-0000-0000-0000000000e5', '00000000-0000-0000-0000-0000000000e5', 'owner'),
  ('50000000-0000-0000-0000-0000000000e6', '00000000-0000-0000-0000-0000000000e6', 'owner');
insert into public.shop_inventory (shop_id, part_id, price_paise, stock_qty) values
  (pg_temp.sid('Shop B'), pg_temp.pid('el_p_fan_regulator'), 18500, 35),
  (pg_temp.sid('Shop C'), pg_temp.pid('el_p_fan_regulator'), 15500, 10),
  (pg_temp.sid('Shop B'), pg_temp.pid('el_p_fan_capacitor'), 7200, 35),
  (pg_temp.sid('Shop C'), pg_temp.pid('el_p_fan_capacitor'), 6500, 10);
set local role authenticated;
select pg_temp.act_as('e1');
select is((select string_agg(e ->> 'name', ',' order by ord) from jsonb_array_elements(
  public.shops_for_materials(17.38, 78.48, pg_temp.items('el_p_fan_regulator:1'), '500001', 'nearest')) with ordinality t(e, ord)),
  'Shop A,Shop C,Shop B', 'S4: three shops are found, nearest first');
select is((select string_agg(e ->> 'name', ',' order by ord) from jsonb_array_elements(
  public.shops_for_materials(17.38, 78.48, pg_temp.items('el_p_fan_regulator:1'), '500001', 'cheapest')) with ordinality t(e, ord)),
  'Shop C,Shop A,Shop B', 'S4: or cheapest first');
select is((select string_agg((e ->> 'name') || ':' || (e ->> 'total_paise'), ',' order by ord) from jsonb_array_elements(
  public.shops_for_materials(17.38, 78.48, pg_temp.items('el_p_fan_regulator:12'), '500001', 'cheapest')) with ordinality t(e, ord)
  where (e ->> 'all_covered')::boolean), 'Shop A:202800,Shop B:222000',
  'S4: for 12 units only the shops with enough stock are eligible, at their own prices');
select is((select count(*)::int from jsonb_array_elements(
  public.shops_for_materials(17.38, 78.48, pg_temp.items('el_p_fan_regulator:12'), '500001')) e where e ->> 'name' = 'Shop C'), 0,
  'S4: the shop with too little stock is not offered for that quantity');
select pg_temp.act_as('e0');
select throws_ok($$select public.shops_for_materials(17.38, 78.48, pg_temp.items('el_p_fan_regulator:1'))$$, 'P0001', 'not_found',
  'S4: a customer cannot browse shops');

-- =============================================================== Scenario 1: direct booking, fan regulator
select pg_temp.act_as('e0');
select is(public.material_estimate('20000000-0000-0000-0000-0000000000e0', pg_temp.reg()) ->> 'estimated_paise',
  '15500', 'S1: the customer sees the estimated material price from real listings (the cheapest eligible shop)');
select is(public.material_estimate('20000000-0000-0000-0000-0000000000e0', pg_temp.reg()) ->> 'basis',
  'estimated', 'S1: and it is labelled an estimate');
select is(public.material_estimate('20000000-0000-0000-0000-0000000000e0', pg_temp.reg()) -> 'materials' -> 0 ->> 'name_en',
  'Fan regulator', 'S1: with the material named');
select is((public.material_estimate('20000000-0000-0000-0000-0000000000e0',
  jsonb_build_array(jsonb_build_object('service_id', (select id from public.services where code = 'el_fan_regulator'), 'quantity', 2)))
  -> 'materials' -> 0 ->> 'qty')::numeric, 2.0, 'S1: two services need two');
select is(public.material_estimate('20000000-0000-0000-0000-0000000000e0', pg_temp.reg())::text like '%Shop%', false,
  'S1: no shop name reaches the customer');
select pg_temp.act_as('e7');
select throws_ok($$select public.material_estimate('20000000-0000-0000-0000-0000000000e0', '[]'::jsonb)$$, 'P0001', 'not_found',
  'S1: nobody else can estimate for his home');
select pg_temp.act_as('e0');
select lives_ok($$select public.book_case(pg_temp.cs('01'), '20000000-0000-0000-0000-0000000000e0', 'electrical',
  pg_temp.booking(), pg_temp.slot(), null)$$, 'S1: the customer books the fan regulator service');
reset role;
-- booking created the job; the expert accepts and starts it (dispatch is tested elsewhere)
update public.jobs set pro_id = '00000000-0000-0000-0000-0000000000e1', status = 'started', accepted_at = now(), started_at = now()
 where case_id = pg_temp.cs('01');
set local role authenticated;
select pg_temp.act_as('e1');
select is(public.pro_suggested_materials((select id from public.jobs where case_id = pg_temp.cs('01'))) -> 0 ->> 'name_en', 'Fan regulator',
  'S1: the expert is told which material the service needs');
select pg_temp.act_as('e7');
select throws_ok($$select public.pro_suggested_materials((select id from public.jobs where case_id = pg_temp.cs('01')))$$, 'P0001', 'not_found', 'S1: only the job''s expert is told');
select pg_temp.act_as('e1');
select lives_ok($$select public.pro_request_materials((select id from public.jobs where case_id = pg_temp.cs('01')), pg_temp.items('el_p_fan_regulator:1'))$$, 'S1: he requests it');
select is(jsonb_array_length(public.pro_suggested_materials((select id from public.jobs where case_id = pg_temp.cs('01')))), 0, 'S1: and it is no longer suggested');
select throws_ok($$select public.pro_choose_shop(pg_temp.req('01'), pg_temp.sid('Shop C'))$$, 'P0001', 'approval_needed', 'S1: a Direct Service order cannot be sent to a shop without the customer');
select lives_ok($$select public.pro_propose_shop(pg_temp.req('01'), pg_temp.sid('Shop C'))$$, 'S1: he proposes an eligible shop');
select is(pg_temp.f('01', 'el_p_fan_regulator', 'status'), 'requested', 'S1: nothing reaches the shop yet');
select pg_temp.act_as('e0');
select lives_ok($$select public.customer_approve_materials(pg_temp.cs('01'), null, 'pickup', 15500)$$, 'S1: the customer approves the shop, the price and pickup');
select pg_temp.act_as('e1');
select is(pg_temp.f('01', 'el_p_fan_regulator', 'est_unit_price_paise'), '15500', 'S1: its price is locked');
select pg_temp.fetch('01', 'e6', 'e1', 'el_p_fan_regulator', 1);
select is(pg_temp.f('01', 'el_p_fan_regulator', 'status'), 'issued', 'S1: the shop hands it over and the expert collects it');
select lives_ok($$select public.pro_report_use(pg_temp.it('01', 'el_p_fan_regulator'), 1)$$, 'S1: he uses it');
select lives_ok($$select public.collect_cash((select id from public.jobs where case_id = pg_temp.cs('01')))$$, 'S1: and bills the job');
select is(pg_temp.paid('01', 'materials_paise'), '15500', 'S1: the invoice carries the material at the locked price');
select is(pg_temp.paid('01', 'total_paise')::int,
  pg_temp.service_total('01') + 15500,
  'S1: service charge and material charge are separate parts of the total');

-- =============================================================== Scenario 2: inspection, quote with several materials, return
reset role;
insert into public.cases (id, customer_id, home_id, trade, job_type, status, title, description, city_tier, estimate_paise) values
  (pg_temp.cs('02'), '00000000-0000-0000-0000-0000000000e0', '20000000-0000-0000-0000-0000000000e0', 'electrical', 'diagnose_and_fix',
   'inspected', 'Sparks from a socket', 'Sparks from the kitchen socket when the mixer runs', 2, 9900);
insert into public.jobs (id, case_id, pro_id, status, accepted_at, started_at)
  values (pg_temp.jb('02'), pg_temp.cs('02'), '00000000-0000-0000-0000-0000000000e1', 'started', now(), now());
set local role authenticated;
select pg_temp.act_as('e1');
select lives_ok($$select public.submit_quote(pg_temp.jb('02'), jsonb_build_array(pg_temp.svc('el_short_circuit', 1, 22900)), 'Burnt socket')$$,
  'S2: after inspecting, the expert sends a quote');
select lives_ok($$select public.pro_request_materials(pg_temp.jb('02'),
  pg_temp.items('el_p_fan_capacitor:3', 'el_p_fan_regulator:1'), 'quote')$$, 'S2: and adds several materials to it');
select is(public.case_materials(pg_temp.cs('02')) ->> 'origin', 'quote', 'S2: the same engine tracks them, marked as from a quote');
select pg_temp.act_as('e0');
select is(jsonb_array_length(public.case_materials(pg_temp.cs('02')) -> 'items'), 2, 'S2: the customer sees each material as its own line');
select lives_ok($$select public.respond_quote(pg_temp.cs('02'), true)$$, 'S2: the customer approves the quote');
select is(pg_temp.f('02', 'el_p_fan_capacitor', 'approved_qty'), '3.00', 'S2: the approved quantity is fixed');
select pg_temp.act_as('e1');
select lives_ok($$select public.pro_choose_shop(pg_temp.req('02'), pg_temp.sid('Shop A'))$$, 'S2: he sources them from an eligible nearby shop');
select is(public.case_materials(pg_temp.cs('02')) -> 'items' @> jsonb_build_array(jsonb_build_object('approval_needed', true)), true,
  'S2: a shop price far above the approved one waits for the customer');
select pg_temp.act_as('e2');
select throws_ok($$select public.shop_confirm_item(pg_temp.it('02', 'el_p_fan_capacitor'), 3)$$, 'P0001', 'approval_needed',
  'S2: the shop cannot reserve it until he agrees');
select pg_temp.act_as('e0');
select lives_ok($$select public.customer_decide_material(pg_temp.it('02', 'el_p_fan_capacitor'), true)$$, 'S2: the customer agrees to the shop''s price');
select pg_temp.fetch('02', 'e2', 'e1', 'el_p_fan_capacitor', 3);
select pg_temp.fetch('02', 'e2', 'e1', 'el_p_fan_regulator', 1);
select pg_temp.act_as('e1');
select lives_ok($$select public.pro_report_use(pg_temp.it('02', 'el_p_fan_capacitor'), 2)$$, 'S2: he uses 2 of the 3 capacitors');
select lives_ok($$select public.pro_report_use(pg_temp.it('02', 'el_p_fan_regulator'), 1)$$, 'S2: and the regulator');
select lives_ok($$select public.pro_return_items(pg_temp.it('02', 'el_p_fan_capacitor'))$$, 'S2: the unused capacitor goes back');
select pg_temp.act_as('e2');
select lives_ok($$select public.shop_receive_return(pg_temp.it('02', 'el_p_fan_capacitor'), 1, true)$$, 'S2: the shop verifies the return');
select is(pg_temp.f('02', 'el_p_fan_capacitor', 'status'), 'return_verified', 'S2: it is verified');
select pg_temp.act_as('e1');
select lives_ok($$select public.collect_cash(pg_temp.jb('02'))$$, 'S2: the job is billed');
select is(pg_temp.paid('02', 'materials_paise')::int, 2 * 6800 + 16900, 'S2: only what was used is charged');

-- =============================================================== Scenario 3: appliance service on the same engine
reset role;
insert into public.shops (id, name, address, pincode, location, phone, abilities, appliances, status, owner_name, licence_note,
  owner_id_last4, deposit_paise, visited_at, address_proof_kind) values
  ('50000000-0000-0000-0000-0000000000e4', 'Appliance Works', 'Lake Road', '500001',
   extensions.st_setsrid(extensions.st_makepoint(78.47, 17.37), 4326)::extensions.geography, '9123400504', '{workshop}', '{grinder}',
   'active', 'Owner', 'GST 36DDDDD0000D1Z5', '4321', 1000000, now(), 'licence');
insert into public.shop_members (shop_id, user_id, role) values
  ('50000000-0000-0000-0000-0000000000e4', '00000000-0000-0000-0000-0000000000e4', 'owner');
insert into public.cases (id, customer_id, home_id, trade, job_type, status, title, city_tier, estimate_paise, quote_total_paise, parts_total_paise) values
  (pg_temp.cs('03'), '00000000-0000-0000-0000-0000000000e0', '20000000-0000-0000-0000-0000000000e0', 'appliances', 'diagnose_and_fix',
   'quoted', 'Grinder not starting', 1, 9900, 40000, 0);
insert into public.jobs (id, case_id, pro_id, status, accepted_at, started_at)
  values (pg_temp.jb('03'), pg_temp.cs('03'), '00000000-0000-0000-0000-0000000000e4', 'started', now(), now());
set local role authenticated;
select pg_temp.act_as('e4');
select is(jsonb_array_length(public.pro_appliance_setup() -> 'shops'), 1, 'S3: the appliance expert owns a verified workshop');
select lives_ok($$select public.pro_request_materials(pg_temp.jb('03'), pg_temp.items('el_p_fan_capacitor:1'), 'quote')$$,
  'S3: he identifies the spare part and adds it to the quotation');
select pg_temp.act_as('e0');
select lives_ok($$select public.respond_quote(pg_temp.cs('03'), true)$$, 'S3: the customer approves the quotation');
select pg_temp.act_as('e4');
select lives_ok($$select public.pro_choose_shop(pg_temp.req('03'), pg_temp.sid('Shop A'))$$, 'S3: he sources the part from an eligible shop');
select pg_temp.fetch('03', 'e2', 'e4', 'el_p_fan_capacitor', 1);
select pg_temp.act_as('e4');
select lives_ok($$select public.pro_report_use(pg_temp.it('03', 'el_p_fan_capacitor'), 1)$$, 'S3: uses it');
select lives_ok($$select public.collect_cash(pg_temp.jb('03'))$$, 'S3: and the repair is billed by the same billing code');
select is(pg_temp.paid('03', 'materials_paise'), '6800', 'S3: with the part on the invoice');

-- =============================================================== Scenario 5: collect 3, consume 2, return 1
reset role;
insert into public.cases (id, customer_id, home_id, trade, job_type, status, title, city_tier, estimate_paise, quote_total_paise, parts_total_paise) values
  (pg_temp.cs('05'), '00000000-0000-0000-0000-0000000000e0', '20000000-0000-0000-0000-0000000000e0', 'electrical', 'diagnose_and_fix',
   'quoted', 'Fan repair', 1, 9900, 30000, 0);
insert into public.jobs (id, case_id, pro_id, status, accepted_at, started_at)
  values (pg_temp.jb('05'), pg_temp.cs('05'), '00000000-0000-0000-0000-0000000000e1', 'started', now(), now());
set local role authenticated;
select pg_temp.act_as('e1');
select public.pro_request_materials(pg_temp.jb('05'), pg_temp.items('el_p_fan_capacitor:3'), 'quote');
select pg_temp.act_as('e0');
select public.respond_quote(pg_temp.cs('05'), true);
select pg_temp.act_as('e1');
select public.pro_choose_shop(pg_temp.req('05'), pg_temp.sid('Shop A'));
select is(pg_temp.stock('Shop A', 'el_p_fan_capacitor'), '17.00/0.00',
  'S5: before: 20 capacitors, 3 sold earlier and 1 came back');
select pg_temp.fetch('05', 'e2', 'e1', 'el_p_fan_capacitor', 3);
select is(pg_temp.stock('Shop A', 'el_p_fan_capacitor'), '14.00/0.00', 'S5: collecting 3 takes 3 out of the shop''s stock');
select pg_temp.act_as('e1');
select public.pro_report_use(pg_temp.it('05', 'el_p_fan_capacitor'), 2);
select public.pro_return_items(pg_temp.it('05', 'el_p_fan_capacitor'));
select pg_temp.act_as('e2');
select public.shop_receive_return(pg_temp.it('05', 'el_p_fan_capacitor'), 1, true);
select is(pg_temp.stock('Shop A', 'el_p_fan_capacitor'), '15.00/0.00', 'S5: the verified return puts one back');
select pg_temp.act_as('e1');
select public.collect_cash(pg_temp.jb('05'));
select is(pg_temp.paid('05', 'materials_paise')::int, 2 * 6800, 'S5: the customer is charged for 2');
select is(pg_temp.sold('05', 'el_p_fan_capacitor'),
  2 * 6800, 'S5: the shop is owed for 2');
select is(pg_temp.events('05', 'el_p_fan_capacitor') >= 6, true,
  'S5: every step is in the audit trail');

-- =============================================================== Scenario 6: fraud and discrepancies
reset role;
insert into public.cases (id, customer_id, home_id, trade, job_type, status, title, city_tier, estimate_paise, quote_total_paise, parts_total_paise) values
  (pg_temp.cs('06'), '00000000-0000-0000-0000-0000000000e0', '20000000-0000-0000-0000-0000000000e0', 'electrical', 'diagnose_and_fix',
   'quoted', 'Hall fan', 1, 9900, 30000, 0);
insert into public.jobs (id, case_id, pro_id, status, accepted_at, started_at)
  values (pg_temp.jb('06'), pg_temp.cs('06'), '00000000-0000-0000-0000-0000000000e1', 'started', now(), now());
set local role authenticated;
select pg_temp.act_as('e1');
select public.pro_request_materials(pg_temp.jb('06'), pg_temp.items('el_p_fan_capacitor:3', 'el_p_fan_regulator:1'), 'quote');
select pg_temp.act_as('e0');
select public.respond_quote(pg_temp.cs('06'), true);
select pg_temp.act_as('e1');
select public.pro_choose_shop(pg_temp.req('06'), pg_temp.sid('Shop A'));
select pg_temp.act_as('e2');
select public.shop_confirm_item(pg_temp.it('06', 'el_p_fan_capacitor'), 3);
select public.shop_confirm_item(pg_temp.it('06', 'el_p_fan_regulator'), 1);
select public.shop_mark_ready(pg_temp.ordid('06'));
select public.shop_hand_over(pg_temp.it('06', 'el_p_fan_capacitor'), 3);
select public.shop_hand_over(pg_temp.it('06', 'el_p_fan_regulator'), 1);
select pg_temp.act_as('e1');
select lives_ok($$select public.pro_receive_item(pg_temp.it('06', 'el_p_fan_capacitor'), 2)$$,
  'S6: the expert says he got 2 where the shop handed over 3: this is recorded, not accepted');
select is(pg_temp.f('06', 'el_p_fan_capacitor', 'status'), 'disputed', 'S6: the mismatch is a dispute, not a silent change');
select is(pg_temp.q($$select reason || '/' || status from public.procurement_disputes limit 1$$),
  'count_mismatch/open', 'S6: recorded with its reason');
select throws_ok($$select public.collect_cash(pg_temp.jb('06'))$$, 'P0001', 'materials_open', 'S6: the job cannot be billed over an open dispute');
select lives_ok($$select public.pro_receive_item(pg_temp.it('06', 'el_p_fan_regulator'), 1)$$, 'S6: the regulator is collected normally');
select throws_ok($$select public.pro_report_use(pg_temp.it('06', 'el_p_fan_regulator'), 2)$$, 'P0001', 'invalid_qty',
  'S6: he cannot report using more than he collected');
select throws_ok($$select public.pro_cancel_item(pg_temp.it('06', 'el_p_fan_regulator'))$$, 'P0001', 'invalid_step',
  'S6: a collected material cannot be cancelled away');
select lives_ok($$select public.pro_report_use(pg_temp.it('06', 'el_p_fan_regulator'), 1)$$, 'S6: uses the regulator');
select pg_temp.act_as('e3', '"ops"');
select lives_ok($$select public.staff_resolve_dispute(pg_temp.open_dispute(), 'issue', 3, 'Checked with both: 3 were handed over')$$,
  'S6: staff settle it from the evidence');
select pg_temp.act_as('e1');
select public.pro_report_use(pg_temp.it('06', 'el_p_fan_capacitor'), 1);
select throws_ok($$select public.collect_cash(pg_temp.jb('06'))$$, 'P0001', 'materials_open',
  'S6: two capacitors are still with him: he cannot avoid returning them and still bill');
select lives_ok($$select public.pro_return_items(pg_temp.it('06', 'el_p_fan_capacitor'))$$, 'S6: he sends the 2 back');
select pg_temp.act_as('e2');
select public.shop_receive_return(pg_temp.it('06', 'el_p_fan_capacitor'), 1, true);
select is(pg_temp.f('06', 'el_p_fan_capacitor', 'status'), 'disputed', 'S6: the shop got 1 of 2: that short return is a dispute too');
select pg_temp.act_as('e3', '"ops"');
select lives_ok($$select public.staff_resolve_dispute(pg_temp.open_dispute(), 'close_return', 1, 'One capacitor was lost on the way')$$,
  'S6: staff record the loss');
select pg_temp.act_as('e1');
select lives_ok($$select public.collect_cash(pg_temp.jb('06'))$$, 'S6: only then can the job be billed');
select is(pg_temp.paid('06', 'materials_paise')::int, 6800 + 16900, 'S6: the customer pays for what was used, not for the lost part');
select is(pg_temp.q($$select count(*)::text from public.procurement_disputes$$), '2', 'S6: both discrepancies stay on record');
reset role;
select throws_ok($$update public.shop_ledger set amount_paise = 1$$, null, null, 'S6: the ledger cannot be edited');
select throws_ok($$delete from public.shop_ledger$$, null, null, 'S6: or deleted');
set local role authenticated;

-- =============================================================== Scenario 8: ledger and settlement
select pg_temp.act_as('e3', '"ops"');
select is((select count(*)::int from public.shop_ledger where kind = 'sale' and shop_id = pg_temp.sid('Shop A')), 6,
  'S8: one sale line per used item: 2 (S2) + 1 (S3) + 1 (S5) + 2 (S6)');
select is((select (count(*) - count(distinct idempotency_key))::int from public.shop_ledger), 0, 'S8: no entry exists twice');
select is(pg_temp.ledger('Shop C'), 15500 - 775, 'S8: Shop C is owed its sale less the 5% commission');
select is(pg_temp.ledger('Shop A'),
  (2 * 6800 + 16900 + 6800 + 2 * 6800 + 6800 + 16900) - ((2 * 6800 + 16900 + 6800 + 2 * 6800 + 6800 + 16900) * 5 / 100),
  'S8: Shop A is owed everything used from it, less commission');
select is(public.shop_ledger_summary(pg_temp.sid('Shop A')) ->> 'frequency', 'unset', 'S8: the payout frequency is not hardcoded');
select lives_ok($$select public.staff_create_settlement(pg_temp.sid('Shop A'))$$, 'S8: staff prepare a settlement');
select throws_ok($$select public.staff_create_settlement(pg_temp.sid('Shop A'))$$, 'P0001', 'invalid_step', 'S8: not a second one on the same rows');
select lives_ok($$select public.staff_update_settlement(pg_temp.the_settlement(), 'paid', 'UTR-0001')$$,
  'S8: and record the transfer reference once paid outside Fixzeo');
select throws_ok($$select public.staff_create_settlement(pg_temp.sid('Shop A'))$$, 'P0001', 'invalid_step',
  'S8: paid rows are never paid again');
select is(public.shop_ledger_summary(pg_temp.sid('Shop A')) ->> 'unsettled_paise', '0', 'S8: nothing is owed after it');
select is(jsonb_array_length(public.staff_shop_balances() -> 'shops'), 1, 'S8: only Shop C still has a balance');
select pg_temp.act_as('e5');
select throws_ok($$select public.shop_ledger_summary(pg_temp.sid('Shop A'))$$, 'P0001', 'not_found', 'S8: shops never see each other''s ledger');

select * from finish();
rollback;
