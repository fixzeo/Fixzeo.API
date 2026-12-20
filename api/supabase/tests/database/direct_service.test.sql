-- Proves the Direct Service (quick_fix) rules:
--   * slots are today only and only where experts realistically cover them; a slot job is offered shortly before its time
--   * no extension (extra day / second visit), by the function, by the table and for a request that already exists
--   * materials: shops are found around the CUSTOMER'S address, the customer approves before anything is ordered or reserved
--   * the bill: only used material is charged, once; the amount shown to the expert equals what is recorded
--   * a part cannot be billed twice (quote part and shop material)
-- Inspection (diagnose_and_fix) keeps its own rules, proved in the other test files. Run with: npx supabase test db
begin;
create extension if not exists pgtap with schema extensions;
select plan(77);

-- ---------------------------------------------------------------- setup (as postgres)
delete from public.shops;
update public.pros set is_online = false;
update private.settings set value = '0' where key = 'shop_commission_bps';
insert into auth.users (id, phone, aud, role) select ('00000000-0000-0000-0000-0000000000d' || n)::uuid, '91912340070' || n, 'authenticated', 'authenticated'
  from generate_series(0, 5) n;
-- d0 customer, d1 expert, d3 owner of the near shop, d4 owner of the middle shop, d5 stranger
insert into public.homes (id, owner_id, address_line, pincode, location) values
  ('20000000-0000-0000-0000-0000000000d0', '00000000-0000-0000-0000-0000000000d0', 'Flat 3, Direct Test', '500001',
   extensions.st_setsrid(extensions.st_makepoint(78.4800, 17.3800), 4326)::extensions.geography);
insert into public.pros (id, full_name, trades, status, level, is_online, last_seen_at, last_location, last_location_at) values
  ('00000000-0000-0000-0000-0000000000d1', 'Direct Expert', '{electrical}', 'active', 3, true, now(),
   extensions.st_setsrid(extensions.st_makepoint(78.4820, 17.3820), 4326)::extensions.geography, now());
-- Shop N: very near the home, delivers. Shop M: a little further, cheaper, no delivery.
-- Shop P: far from the home but right where the expert stands in the last scenarios (and it lists another pincode).
insert into public.shops (id, name, address, pincode, location, phone, abilities, status, owner_name, service_radius_m, delivers) values
  ('50000000-0000-0000-0000-0000000000d3', 'Near Shop', 'Main Road', '500001',
   extensions.st_setsrid(extensions.st_makepoint(78.4810, 17.3810), 4326)::extensions.geography, '9123400703', '{parts}', 'active', 'N', 6000, true),
  ('50000000-0000-0000-0000-0000000000d4', 'Middle Shop', 'Mid Road', '500001',
   extensions.st_setsrid(extensions.st_makepoint(78.4900, 17.3900), 4326)::extensions.geography, '9123400704', '{parts}', 'active', 'M', 6000, false),
  ('50000000-0000-0000-0000-0000000000d5', 'Far Shop', 'Far Road', '500099',
   extensions.st_setsrid(extensions.st_makepoint(78.6000, 17.5000), 4326)::extensions.geography, '9123400705', '{parts}', 'active', 'P', 3000, true);
insert into public.shop_members (shop_id, user_id, role) values
  ('50000000-0000-0000-0000-0000000000d3', '00000000-0000-0000-0000-0000000000d3', 'owner'),
  ('50000000-0000-0000-0000-0000000000d4', '00000000-0000-0000-0000-0000000000d4', 'owner');
insert into public.shop_inventory (shop_id, part_id, price_paise, stock_qty)
select s.id, p.id, v.price, 20
  from (values ('Near Shop', 'el_p_fan_regulator', 16900), ('Near Shop', 'el_p_fan_capacitor', 6800),
               ('Middle Shop', 'el_p_fan_regulator', 15500), ('Middle Shop', 'el_p_fan_capacitor', 6500),
               ('Far Shop', 'el_p_fan_regulator', 14000), ('Far Shop', 'el_p_fan_capacitor', 6000)) v(shop, part, price)
  join public.shops s on s.name = v.shop join public.parts p on p.code = v.part;

-- an instant booking that is still searching
insert into public.cases (id, customer_id, home_id, trade, job_type, status, title, city_tier, estimate_paise, requested_now) values
  ('30000000-0000-0000-0000-0000000000d6', '00000000-0000-0000-0000-0000000000d0', '20000000-0000-0000-0000-0000000000d0',
   'electrical', 'quick_fix', 'new', 'Tap light', 1, 17800, true);
insert into public.jobs (id, case_id, status) values ('40000000-0000-0000-0000-0000000000d6', '30000000-0000-0000-0000-0000000000d6', 'requested');
-- a Direct Service that is under way, and a quote-part case, and an inspection that is under way
insert into public.cases (id, customer_id, home_id, trade, job_type, status, title, city_tier, estimate_paise) values
  ('30000000-0000-0000-0000-0000000000d1', '00000000-0000-0000-0000-0000000000d0', '20000000-0000-0000-0000-0000000000d0',
   'electrical', 'quick_fix', 'in_progress', 'Fan not running', 1, 17800);
insert into public.jobs (id, case_id, pro_id, status, accepted_at, started_at) values
  ('40000000-0000-0000-0000-0000000000d1', '30000000-0000-0000-0000-0000000000d1', '00000000-0000-0000-0000-0000000000d1', 'started', now(), now());
insert into public.cases (id, customer_id, home_id, trade, job_type, status, title, city_tier, estimate_paise, parts_total_paise) values
  ('30000000-0000-0000-0000-0000000000d2', '00000000-0000-0000-0000-0000000000d0', '20000000-0000-0000-0000-0000000000d0',
   'electrical', 'quick_fix', 'in_progress', 'Switch repair', 1, 9900, 0);
insert into public.jobs (id, case_id, pro_id, status, accepted_at, started_at) values
  ('40000000-0000-0000-0000-0000000000d2', '30000000-0000-0000-0000-0000000000d2', '00000000-0000-0000-0000-0000000000d1', 'started', now(), now());
insert into public.cases (id, customer_id, home_id, trade, job_type, status, title, description, city_tier, estimate_paise) values
  ('30000000-0000-0000-0000-0000000000d3', '00000000-0000-0000-0000-0000000000d0', '20000000-0000-0000-0000-0000000000d0',
   'electrical', 'diagnose_and_fix', 'inspected', 'Sparks from a socket', 'Sparks from the kitchen socket when the mixer runs', 2, 9900);
insert into public.case_items (case_id, service_id, quantity, unit_price_paise)
select '30000000-0000-0000-0000-0000000000d3', s.id, 1, 9900
  from public.services s where s.trade = 'electrical' and s.job_type = 'diagnose_and_fix' and s.is_active limit 1;
insert into public.jobs (id, case_id, pro_id, status, accepted_at, started_at) values
  ('40000000-0000-0000-0000-0000000000d3', '30000000-0000-0000-0000-0000000000d3', '00000000-0000-0000-0000-0000000000d1', 'started', now(), now());

create function pg_temp.act_as(who text) returns void language sql as $$
  select set_config('request.jwt.claims',
    format('{"sub":"00000000-0000-0000-0000-0000000000%s","role":"authenticated","app_metadata":{}}', who), true);
$$;
create function pg_temp.q(s text) returns text language plpgsql security definer as $$
declare r text;
begin execute s into r; return r; end $$;
create function pg_temp.pid(c text) returns uuid language sql security definer as $$ select id from public.parts where code = c $$;
create function pg_temp.sid(n text) returns uuid language sql security definer as $$ select id from public.shops where name = n $$;
create function pg_temp.items(variadic q text[]) returns jsonb language sql security definer as $$
  select jsonb_agg(jsonb_build_object('part_id', pg_temp.pid(split_part(x, ':', 1)), 'qty', split_part(x, ':', 2)::numeric)) from unnest(q) x $$;
create function pg_temp.it(c text) returns uuid language sql security definer as $$
  select i.id from public.material_request_items i join public.material_requests r on r.id = i.request_id
   where r.case_id = '30000000-0000-0000-0000-0000000000d1' and i.part_id = pg_temp.pid(c) and i.status <> 'cancelled' order by i.created_at desc limit 1 $$;
create function pg_temp.f(c text, col text) returns text language plpgsql security definer as $$
declare r text;
begin execute format('select %I::text from public.material_request_items where id = $1', col) into r using pg_temp.it(c); return r; end $$;
create function pg_temp.req() returns uuid language sql security definer as $$
  select id from public.material_requests where case_id = '30000000-0000-0000-0000-0000000000d1' $$;
create function pg_temp.today_at(h int) returns timestamptz language sql as $$
  select (((now() at time zone 'Asia/Kolkata')::date + '00:00'::time + make_interval(hours => h))) at time zone 'Asia/Kolkata' $$;
create function pg_temp.tomorrow_at(h int) returns timestamptz language sql as $$
  select ((((now() at time zone 'Asia/Kolkata')::date + 1) + '00:00'::time + make_interval(hours => h))) at time zone 'Asia/Kolkata' $$;
create function pg_temp.booking() returns jsonb language sql as $$
  select jsonb_build_array(
    jsonb_build_object('service_id', (select id from public.services where code = 'el_fan_regulator'), 'quantity', 1),
    jsonb_build_object('service_id', (select id from public.services where code = 'el_light_not_working'), 'quantity', 2)) $$;

-- ================================================================ 1. Slots: today only, real coverage
set local role authenticated;
select pg_temp.act_as('d0');
select is((select count(*)::int from jsonb_array_elements(public.slot_availability('20000000-0000-0000-0000-0000000000d0', 'electrical')) e
            where (e ->> 'date')::date <> (now() at time zone 'Asia/Kolkata')::date), 0,
  'Direct Service slots offered to the customer are all today');
select throws_ok($$select public.book_case(gen_random_uuid(), '20000000-0000-0000-0000-0000000000d0', 'electrical',
  pg_temp.booking(), pg_temp.tomorrow_at(10), null)$$, 'P0001', 'slot_unavailable', 'A Direct Service cannot be booked for tomorrow');
select throws_ok($$select public.move_now_to_slot('30000000-0000-0000-0000-0000000000d6', pg_temp.tomorrow_at(10))$$, 'P0001', 'slot_unavailable',
  'nor moved to tomorrow');
reset role;
select throws_ok($$select private.check_direct_slot(pg_temp.today_at(18), '20000000-0000-0000-0000-0000000000d0', 'plumbing',
  '00000000-0000-0000-0000-0000000000d0')$$, 'P0001', 'slot_full', 'A slot with no expert who could take it is refused');
select lives_ok($$select private.check_direct_slot(pg_temp.today_at(18), '20000000-0000-0000-0000-0000000000d0', 'electrical',
  '00000000-0000-0000-0000-0000000000d0')$$, 'A slot an expert can take is accepted');
select is(private.slot_capacity('20000000-0000-0000-0000-0000000000d0', 'electrical', pg_temp.tomorrow_at(18), '00000000-0000-0000-0000-0000000000d0'), 1,
  'One expert covers the slot');
update public.pros set last_location = extensions.st_setsrid(extensions.st_makepoint(78.90, 17.90), 4326)::extensions.geography, last_location_at = now()
 where id = '00000000-0000-0000-0000-0000000000d1';
select is(private.slot_capacity('20000000-0000-0000-0000-0000000000d0', 'electrical', pg_temp.tomorrow_at(18), '00000000-0000-0000-0000-0000000000d0'), 0,
  'An expert who is far from the home does not count');
update public.pros set last_location = extensions.st_setsrid(extensions.st_makepoint(78.4820, 17.3820), 4326)::extensions.geography
 where id = '00000000-0000-0000-0000-0000000000d1';

-- a slot job is not offered at booking time; it is offered shortly before its time
insert into public.cases (id, customer_id, home_id, trade, job_type, status, title, city_tier, estimate_paise, requested_now, slot_start, slot_end) values
  ('30000000-0000-0000-0000-0000000000d4', '00000000-0000-0000-0000-0000000000d0', '20000000-0000-0000-0000-0000000000d0',
   'electrical', 'quick_fix', 'new', 'Light fitting', 1, 17800, false, pg_temp.tomorrow_at(18), pg_temp.tomorrow_at(20));
select is((select count(*)::int from public.jobs where case_id = '30000000-0000-0000-0000-0000000000d4'), 1, 'The slot booking has its job');
select is((select count(*)::int from public.job_offers o join public.jobs j on j.id = o.job_id where j.case_id = '30000000-0000-0000-0000-0000000000d4'), 0,
  'but no expert is alerted at booking time, even one who is online');
select is(private.slot_capacity('20000000-0000-0000-0000-0000000000d0', 'electrical', pg_temp.tomorrow_at(18), '00000000-0000-0000-0000-0000000000d0'), 0,
  'and the waiting booking uses up the slot''s capacity');
update private.settings set value = '100000' where key = 'slot_dispatch_lead_minutes';
select lives_ok($$select private.match_job((select id from public.jobs where case_id = '30000000-0000-0000-0000-0000000000d4'))$$, 'When the slot is close');
select is((select count(*)::int from public.job_offers o join public.jobs j on j.id = o.job_id where j.case_id = '30000000-0000-0000-0000-0000000000d4'), 1,
  'the expert is alerted');
update private.settings set value = '30' where key = 'slot_dispatch_lead_minutes';

-- ================================================================ 2. No extension for a Direct Service
set local role authenticated;
select pg_temp.act_as('d1');
select throws_ok($$select public.request_extension('40000000-0000-0000-0000-0000000000d1', 'waiting_for_material', 'Checked the fan', 'Fit the new part',
  pg_temp.tomorrow_at(10))$$, 'P0001', 'not_allowed_for_quick_fix', 'The backend refuses an extension for a part');
select throws_ok($$select public.request_extension('40000000-0000-0000-0000-0000000000d1', 'more_work_found', 'Checked the fan', 'Replace the motor',
  pg_temp.tomorrow_at(10))$$, 'P0001', 'not_allowed_for_quick_fix', 'and for any other reason');
select is((select count(*)::int from public.job_extensions where case_id = '30000000-0000-0000-0000-0000000000d1'), 0, 'and nothing is recorded');
reset role;
select throws_ok($$update public.jobs set visit_no = 2 where id = '40000000-0000-0000-0000-0000000000d1'$$, 'P0001', 'not_allowed_for_quick_fix',
  'A second visit cannot be created even by writing to the job directly');
-- a request that somehow already exists cannot be approved
insert into public.job_extensions (job_id, case_id, pro_id, for_visit, reason, done_note, left_note, slot_start, slot_end)
values ('40000000-0000-0000-0000-0000000000d1', '30000000-0000-0000-0000-0000000000d1', '00000000-0000-0000-0000-0000000000d1', 2,
  'waiting_for_material', 'Checked the fan', 'Fit the new part', pg_temp.tomorrow_at(10), pg_temp.tomorrow_at(12));
set local role authenticated;
select pg_temp.act_as('d0');
select throws_ok($$select public.respond_extension((select id from public.job_extensions where case_id = '30000000-0000-0000-0000-0000000000d1'), true)$$,
  'P0001', 'not_allowed_for_quick_fix', 'An existing request for a Direct Service cannot be approved');

-- ================================================================ 3. Materials: the customer's address decides, the customer approves
select pg_temp.act_as('d1');
select lives_ok($$select public.pro_request_materials('40000000-0000-0000-0000-0000000000d1', pg_temp.items('el_p_fan_regulator:2', 'el_p_fan_capacitor:3'))$$,
  'The expert lists the materials after looking at the problem');
-- he stands near the far shop, 18 km from the customer
select is((select string_agg(e ->> 'name', ',' order by e ->> 'name') from jsonb_array_elements(
  public.shops_for_materials(17.50, 78.60, pg_temp.items('el_p_fan_regulator:2'), null, 'best', 10, false, '30000000-0000-0000-0000-0000000000d1')) e),
  'Middle Shop,Near Shop', 'With the case, shops come from the customer''s address, not from where the expert stands');
select is((select string_agg(e ->> 'name', ',' order by e ->> 'name') from jsonb_array_elements(
  public.shops_for_materials(17.50, 78.60, pg_temp.items('el_p_fan_regulator:2'), null, 'nearest', 10, false)) e),
  'Far Shop', 'Without the case the old behaviour (around the expert) is unchanged');
select pg_temp.act_as('d1');
select is((select e ->> 'name' from jsonb_array_elements(
  public.shops_for_materials(17.382, 78.482, pg_temp.items('el_p_fan_regulator:2', 'el_p_fan_capacitor:3'), null, 'best', 10, false, '30000000-0000-0000-0000-0000000000d1')) e
  where (e ->> 'recommended')::boolean), 'Near Shop', 'The recommended shop is the best mix of price and distance, not the cheapest');
select is((select e ->> 'name' from jsonb_array_elements(
  public.shops_for_materials(17.382, 78.482, pg_temp.items('el_p_fan_regulator:2', 'el_p_fan_capacitor:3'), null, 'cheapest', 10, false, '30000000-0000-0000-0000-0000000000d1')) e
  order by (e ->> 'total_paise')::bigint limit 1), 'Middle Shop', 'while the cheapest is still available to choose');
select throws_ok($$select public.pro_propose_shop(pg_temp.req(), pg_temp.sid('Far Shop'))$$, 'P0001', 'shop_not_eligible',
  'A shop that does not serve the customer''s address cannot be proposed, whatever the expert''s position');
select throws_ok($$select public.pro_propose_shop(pg_temp.req(), pg_temp.sid('Middle Shop'), null, 'delivery')$$, 'P0001', 'invalid_items',
  'Delivery is only possible from a shop that delivers');
select throws_ok($$select public.pro_choose_shop(pg_temp.req(), pg_temp.sid('Near Shop'))$$, 'P0001', 'approval_needed',
  'The old direct order to a shop is closed for a Direct Service');
select throws_ok($$select public.pro_propose_shop(pg_temp.req(), pg_temp.sid('Near Shop'), null, 'delivery')$$, 'P0001', 'invalid_items',
  'Delivery stays off until the business sets a delivery charge (setting), even from a shop that delivers');
reset role;
update private.settings set value = 'true' where key = 'material_delivery_enabled';
set local role authenticated;
select pg_temp.act_as('d1');
select lives_ok($$select public.pro_propose_shop(pg_temp.req(), pg_temp.sid('Near Shop'), null, 'delivery')$$, 'With delivery switched on, a shop that delivers can be proposed for it');
reset role;
update private.settings set value = 'false' where key = 'material_delivery_enabled';
set local role authenticated;
select pg_temp.act_as('d1');
select lives_ok($$select public.pro_propose_shop(pg_temp.req(), pg_temp.sid('Near Shop'))$$, 'He proposes the shop (pickup by default)');
reset role;
select is((select count(*)::int from public.procurement_orders where request_id = pg_temp.req()), 0, 'No order exists before the customer approves');
select is((select reserved_qty from public.shop_inventory where shop_id = pg_temp.sid('Near Shop') and part_id = pg_temp.pid('el_p_fan_regulator')), 0::numeric,
  'No stock is reserved');
select is(pg_temp.f('el_p_fan_regulator', 'status'), 'requested', 'and the material still waits');
set local role authenticated;
select pg_temp.act_as('d3');
select is(jsonb_array_length(public.shop_orders(pg_temp.sid('Near Shop'))), 0, 'The shop sees nothing yet');
select pg_temp.act_as('d0');
select is((select e ->> 'name' from jsonb_array_elements(public.customer_material_options('30000000-0000-0000-0000-0000000000d1')) e
            where (e ->> 'recommended')::boolean), 'Near Shop', 'The customer is offered the options, with the recommendation');
select is((select count(*)::int from jsonb_array_elements(public.customer_material_options('30000000-0000-0000-0000-0000000000d1')) e
            where e ? 'phone' or e ? 'address'), 0, 'without any shop phone or street address');
select is((select string_agg(e ->> 'name', ',' order by e ->> 'name') from jsonb_array_elements(public.customer_material_options('30000000-0000-0000-0000-0000000000d1')) e),
  'Middle Shop,Near Shop', 'and no shop that cannot serve his address');
select is((public.case_materials('30000000-0000-0000-0000-0000000000d1') -> 'items' -> 0 ->> 'proposal_pending')::boolean, true,
  'The booking page shows the proposal as waiting for him');
select pg_temp.act_as('d5');
select throws_ok($$select public.customer_approve_materials('30000000-0000-0000-0000-0000000000d1')$$, 'P0001', 'not_found', 'A stranger cannot approve');
select pg_temp.act_as('d0');
select throws_ok($$select public.customer_approve_materials('30000000-0000-0000-0000-0000000000d1', null, null, 1)$$, 'P0001', 'price_changed',
  'A total that is not what he saw is refused');
select is(pg_temp.f('el_p_fan_regulator', 'status'), 'requested', 'and nothing was ordered');
select lives_ok($$select public.customer_approve_materials('30000000-0000-0000-0000-0000000000d1', null, 'pickup', 54200)$$,
  'He approves the shop, the price (Rs 542.00) and pickup');
select is(pg_temp.f('el_p_fan_regulator', 'status'), 'awaiting_shop', 'Now the order reaches the shop');
select is(pg_temp.f('el_p_fan_regulator', 'approved_unit_price_paise'), '16900', 'at the price he approved');
select is(pg_temp.q($$select fulfilment from public.procurement_orders where request_id = (select id from public.material_requests where case_id = '30000000-0000-0000-0000-0000000000d1')$$), 'pickup', 'for pickup by the expert');
select pg_temp.act_as('d3');
select is(jsonb_array_length(public.shop_orders(pg_temp.sid('Near Shop'))), 1, 'and the shop sees it');

-- ================================================================ 4. Hand-over, use, return, bill
select lives_ok($$select public.shop_confirm_item(pg_temp.it('el_p_fan_regulator'), 2)$$, 'The shop reserves the regulators');
select lives_ok($$select public.shop_confirm_item(pg_temp.it('el_p_fan_capacitor'), 3)$$, 'and the capacitors');
select lives_ok($$select public.shop_mark_ready((select id from public.procurement_orders where request_id = pg_temp.req()))$$, 'It readies the order');
select lives_ok($$select public.shop_hand_over(pg_temp.it('el_p_fan_regulator'), 2)$$, 'and hands over the regulators');
select lives_ok($$select public.shop_hand_over(pg_temp.it('el_p_fan_capacitor'), 3)$$, 'and the capacitors');
select pg_temp.act_as('d1');
select lives_ok($$select public.pro_receive_item(pg_temp.it('el_p_fan_regulator'), 2)$$, 'The expert counts the regulators');
select lives_ok($$select public.pro_receive_item(pg_temp.it('el_p_fan_capacitor'), 3)$$, 'and the capacitors');
select lives_ok($$select public.pro_report_use(pg_temp.it('el_p_fan_regulator'), 2)$$, 'He used both regulators');
select lives_ok($$select public.pro_report_use(pg_temp.it('el_p_fan_capacitor'), 2)$$, 'and 2 of 3 capacitors');
select is((public.job_bill('30000000-0000-0000-0000-0000000000d1') ->> 'open_materials')::int > 0, true, 'The bill says material is still open');
select throws_ok($$select public.collect_cash('40000000-0000-0000-0000-0000000000d1')$$, 'P0001', 'materials_open', 'so cash cannot be collected yet');
select lives_ok($$select public.pro_return_items(pg_temp.it('el_p_fan_capacitor'))$$, 'He sends the spare capacitor back');
select pg_temp.act_as('d3');
select lives_ok($$select public.shop_receive_return(pg_temp.it('el_p_fan_capacitor'), 1, true)$$, 'and the shop takes it back');
select pg_temp.act_as('d1');
select is(public.job_bill('30000000-0000-0000-0000-0000000000d1') ->> 'total_paise', '65200',
  'The bill is labour Rs 178.00 + used material Rs 474.00 (the returned capacitor is not charged)');
select is(public.job_bill('30000000-0000-0000-0000-0000000000d1') ->> 'materials_paise', '47400', 'materials shown separately');
select is(public.job_bill('30000000-0000-0000-0000-0000000000d1') ->> 'labour_paise', '17800', 'from labour');
select lives_ok($$select public.collect_cash('40000000-0000-0000-0000-0000000000d1')$$, 'The expert collects');
select is(pg_temp.q($$select total_paise::text from public.job_payments where case_id = '30000000-0000-0000-0000-0000000000d1'$$), '65200',
  'The amount recorded is exactly the amount the Collect card showed');
select is(pg_temp.q($$select materials_paise::text from public.job_payments where case_id = '30000000-0000-0000-0000-0000000000d1'$$), '47400',
  'Used material is billed once and the unused one not at all');
select is(pg_temp.q($$select count(*)::text from public.shop_ledger where kind = 'sale'$$), '2', 'and the shop is credited once per item used');
select is(public.job_bill('40000000-0000-0000-0000-0000000000d1') ->> 'total_paise', '65200', 'The expert''s app can ask by the job''s id too');
select pg_temp.act_as('d0');
select is(public.job_bill('30000000-0000-0000-0000-0000000000d1') ->> 'status', 'paid', 'The customer sees it as paid');
select is(public.job_bill('30000000-0000-0000-0000-0000000000d1') ->> 'total_paise', '65200', 'with the same total');
select pg_temp.act_as('d5');
select throws_ok($$select public.job_bill('30000000-0000-0000-0000-0000000000d1')$$, 'P0001', 'not_found', 'A stranger cannot read a bill');

-- ================================================================ 5. A part is billed once: quote part or shop material, not both
select pg_temp.act_as('d1');
reset role;
insert into public.quote_parts (case_id, part_id, quantity, unit_price_paise)
values ('30000000-0000-0000-0000-0000000000d2', pg_temp.pid('el_p_fan_capacitor'), 1, 7000);
set local role authenticated;
select pg_temp.act_as('d1');
select throws_ok($$select public.pro_request_materials('40000000-0000-0000-0000-0000000000d2', pg_temp.items('el_p_fan_capacitor:1'))$$,
  'P0001', 'duplicate_part', 'A part already on the quote cannot also be asked from a shop');
select lives_ok($$select public.pro_request_materials('40000000-0000-0000-0000-0000000000d3', pg_temp.items('el_p_fan_capacitor:1'), 'quote')$$,
  'An inspection job asks a shop for a capacitor');
select throws_ok($$select public.submit_quote('40000000-0000-0000-0000-0000000000d3',
  jsonb_build_array(jsonb_build_object('service_id', (select id from public.services where code = 'el_short_circuit'), 'quantity', 1, 'unit_price_paise', 22900)),
  'Burnt socket', jsonb_build_array(jsonb_build_object('part_id', pg_temp.pid('el_p_fan_capacitor'), 'quantity', 1)))$$,
  'P0001', 'duplicate_part', 'and cannot also put the same capacitor on the quote');

-- ================================================================ 6. A shop that declines is replaced by the next best shop, for the customer to approve again
reset role;
insert into public.cases (id, customer_id, home_id, trade, job_type, status, title, city_tier, estimate_paise) values
  ('30000000-0000-0000-0000-0000000000d7', '00000000-0000-0000-0000-0000000000d0', '20000000-0000-0000-0000-0000000000d0',
   'electrical', 'quick_fix', 'in_progress', 'Fan noise', 1, 17800);
insert into public.jobs (id, case_id, pro_id, status, accepted_at, started_at) values
  ('40000000-0000-0000-0000-0000000000d7', '30000000-0000-0000-0000-0000000000d7', '00000000-0000-0000-0000-0000000000d1', 'started', now(), now());
set local role authenticated;
select pg_temp.act_as('d1');
select lives_ok($$select public.pro_request_materials('40000000-0000-0000-0000-0000000000d7', pg_temp.items('el_p_fan_capacitor:1'))$$, 'Another job: he asks for a capacitor');
select lives_ok($$select public.pro_propose_shop((select id from public.material_requests where case_id = '30000000-0000-0000-0000-0000000000d7'), pg_temp.sid('Near Shop'))$$, 'proposes the near shop');
select pg_temp.act_as('d0');
select lives_ok($$select public.customer_approve_materials('30000000-0000-0000-0000-0000000000d7')$$, 'and the customer approves');
select pg_temp.act_as('d3');
select lives_ok($$select public.shop_decline_item(pg_temp.q($q$select i.id::text from public.material_request_items i join public.material_requests r on r.id = i.request_id
  where r.case_id = '30000000-0000-0000-0000-0000000000d7' and i.status = 'awaiting_shop'$q$)::uuid)$$, 'The shop cannot supply it');
select is(pg_temp.q($$select s.name from public.material_request_items i join public.material_requests r on r.id = i.request_id
  join public.shops s on s.id = i.proposed_shop_id where r.case_id = '30000000-0000-0000-0000-0000000000d7' and i.status = 'requested'$$), 'Middle Shop',
  'The next best shop is proposed, not ordered');
select is(pg_temp.q($$select count(*)::text from public.procurement_orders o join public.material_requests r on r.id = o.request_id
  join public.material_request_items i on i.order_id = o.id where r.case_id = '30000000-0000-0000-0000-0000000000d7' and i.status = 'awaiting_shop'$$), '0',
  'and nothing reaches that shop until the customer approves again');

select * from finish();
rollback;
