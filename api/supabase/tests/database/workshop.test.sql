-- Proves the workshop flow: proposing a shop, the customer's approval, pickup and delivery codes, photos at
-- each step, the shop value cap, that nothing is billed or finished at home while the appliance is out, and the
-- staff view. Run with: npx supabase test db
begin;
create extension if not exists pgtap with schema extensions;
select plan(55);

-- ---------------------------------------------------------------- setup (as postgres)
insert into auth.users (id, phone, aud, role) values
  ('00000000-0000-0000-0000-0000000000e1', '919123400081', 'authenticated', 'authenticated'),
  ('00000000-0000-0000-0000-0000000000e2', '919123400082', 'authenticated', 'authenticated'),
  ('00000000-0000-0000-0000-0000000000e3', '919123400083', 'authenticated', 'authenticated'),
  ('00000000-0000-0000-0000-0000000000e6', '919123400086', 'authenticated', 'authenticated');
update public.pros set is_online = false where id::text not like '00000000-0000-0000-0000-0000000000e_';
insert into public.pros (id, full_name, trades, status, level, is_online, last_seen_at) values
  ('00000000-0000-0000-0000-0000000000e2', 'Shop Expert', '{electrical,appliances}', 'active', 2, true, now()),
  ('00000000-0000-0000-0000-0000000000e3', 'Other Expert', '{electrical,appliances}', 'active', 2, true, now());
insert into public.homes (id, owner_id, address_line, pincode) values
  ('20000000-0000-0000-0000-0000000000e1', '00000000-0000-0000-0000-0000000000e1', 'Flat 9, Workshop Test', '500081');
delete from public.shops;
insert into public.shops (id, name, address, pincode, location, phone, abilities, appliances, status, owner_name, licence_note,
                          owner_id_last4, deposit_paise, visited_at, address_proof_kind) values
  ('50000000-0000-0000-0000-0000000000e1', 'Workshop One', 'Main road, Madhapur', '500081',
   extensions.st_setsrid(extensions.st_makepoint(78.39, 17.45), 4326)::extensions.geography, '9876500021',
   '{workshop}', '{grinder,mixer}', 'active', 'Owner', 'GST 36AAAAA0000A1Z5', '1234', 1500000, now(), 'licence');
insert into public.shop_links (shop_id, pro_id, status, appliances, decided_at) values
  ('50000000-0000-0000-0000-0000000000e1', '00000000-0000-0000-0000-0000000000e2', 'approved', '{grinder,mixer}', now());

-- Five approved appliance bookings, each with a job the expert has started. e1 grinder and mixer (the full flow),
-- e2 a fridge (the shop does not repair fridges), e3 cancelled by staff, e4 declined by the customer, e5 left alone.
insert into public.cases (id, customer_id, home_id, trade, job_type, status, title, description, city_tier, estimate_paise, parts_total_paise, advice_only, requested_now) values
  ('30000000-0000-0000-0000-0000000000e1', '00000000-0000-0000-0000-0000000000e1', '20000000-0000-0000-0000-0000000000e1', 'appliances', 'diagnose_and_fix', 'approved', 'Grinder and mixer', 'Grinder, mixer', 2, 120000, 0, false, false),
  ('30000000-0000-0000-0000-0000000000e2', '00000000-0000-0000-0000-0000000000e1', '20000000-0000-0000-0000-0000000000e1', 'appliances', 'diagnose_and_fix', 'approved', 'Fridge', 'Fridge', 2, 250000, 0, false, false),
  ('30000000-0000-0000-0000-0000000000e3', '00000000-0000-0000-0000-0000000000e1', '20000000-0000-0000-0000-0000000000e1', 'appliances', 'diagnose_and_fix', 'approved', 'Grinder two', 'Grinder', 2, 90000, 0, false, false),
  ('30000000-0000-0000-0000-0000000000e4', '00000000-0000-0000-0000-0000000000e1', '20000000-0000-0000-0000-0000000000e1', 'appliances', 'diagnose_and_fix', 'approved', 'Mixer two', 'Mixer', 2, 90000, 0, false, false),
  ('30000000-0000-0000-0000-0000000000e5', '00000000-0000-0000-0000-0000000000e1', '20000000-0000-0000-0000-0000000000e1', 'appliances', 'diagnose_and_fix', 'inspected', 'Not approved yet', 'Grinder', 2, 90000, 0, false, false);
insert into public.case_appliances (case_id, appliance_type, problem) values
  ('30000000-0000-0000-0000-0000000000e1', 'grinder', 'Not spinning'),
  ('30000000-0000-0000-0000-0000000000e1', 'mixer', 'Jar leaks'),
  ('30000000-0000-0000-0000-0000000000e2', 'fridge', 'Not cooling'),
  ('30000000-0000-0000-0000-0000000000e3', 'grinder', 'Motor hums'),
  ('30000000-0000-0000-0000-0000000000e4', 'mixer', 'Blade is loose'),
  ('30000000-0000-0000-0000-0000000000e5', 'grinder', 'Not spinning');
insert into public.jobs (id, case_id, pro_id, status, accepted_at, started_at) values
  ('40000000-0000-0000-0000-0000000000e1', '30000000-0000-0000-0000-0000000000e1', '00000000-0000-0000-0000-0000000000e2', 'started', now(), now()),
  ('40000000-0000-0000-0000-0000000000e2', '30000000-0000-0000-0000-0000000000e2', '00000000-0000-0000-0000-0000000000e2', 'started', now(), now()),
  ('40000000-0000-0000-0000-0000000000e3', '30000000-0000-0000-0000-0000000000e3', '00000000-0000-0000-0000-0000000000e2', 'started', now(), now()),
  ('40000000-0000-0000-0000-0000000000e4', '30000000-0000-0000-0000-0000000000e4', '00000000-0000-0000-0000-0000000000e2', 'started', now(), now()),
  ('40000000-0000-0000-0000-0000000000e5', '30000000-0000-0000-0000-0000000000e5', '00000000-0000-0000-0000-0000000000e2', 'started', now(), now());

create function pg_temp.act_as(who text) returns void language sql as $$
  select set_config('request.jwt.claims',
    format('{"sub":"00000000-0000-0000-0000-0000000000%s","role":"authenticated","app_metadata":{}}', who), true);
$$;
create function pg_temp.act_as_staff() returns void language sql as $$
  select set_config('request.jwt.claims',
    '{"sub":"00000000-0000-0000-0000-0000000000e6","role":"authenticated","app_metadata":{"roles":["ops"]}}', true);
$$;
-- The tables are closed to app users on purpose, so these helpers read them as the owner.
create function pg_temp.order_of(c text) returns uuid language sql security definer as $$
  select id from public.workshop_orders where case_id = ('30000000-0000-0000-0000-0000000000' || c)::uuid
   and status not in ('declined', 'cancelled')
$$;
create function pg_temp.live_orders(c text) returns int language sql security definer as $$
  select count(*)::int from public.workshop_orders where case_id = ('30000000-0000-0000-0000-0000000000' || c)::uuid
   and status not in ('declined', 'cancelled')
$$;
create function pg_temp.pickup_code(c text) returns text language sql security definer as $$
  select pickup_code from public.workshop_orders where id = pg_temp.order_of(c)
$$;
create function pg_temp.delivery_code(c text) returns text language sql security definer as $$
  select delivery_code from public.workshop_orders where id = pg_temp.order_of(c)
$$;
create function pg_temp.status_of(t text, c text) returns text language sql security definer as $$
  select case t when 'job' then (select status::text from public.jobs where case_id = ('30000000-0000-0000-0000-0000000000' || c)::uuid)
                else (select status::text from public.cases where id = ('30000000-0000-0000-0000-0000000000' || c)::uuid) end
$$;
-- n photo paths for the current order of a case: <case id>/<order id>/<n>.jpg
create function pg_temp.ph(c text, n int) returns jsonb language sql security definer as $$
  select coalesce(jsonb_agg('30000000-0000-0000-0000-0000000000' || c || '/' || pg_temp.order_of(c)::text || '/' || i || '.jpg'), '[]'::jsonb)
    from generate_series(1, n) i
$$;

set local role authenticated;

-- ---------------------------------------------------------------- proposing
select pg_temp.act_as('e2');
select is(jsonb_array_length(public.workshop_shops('40000000-0000-0000-0000-0000000000e1')), 1,
  'The expert is offered the shop he is linked to');
select is(jsonb_array_length(public.workshop_shops('40000000-0000-0000-0000-0000000000e2')), 0,
  'but no shop for a fridge, which the shop does not repair');
select throws_ok($$select public.workshop_propose('40000000-0000-0000-0000-0000000000e2', '50000000-0000-0000-0000-0000000000e1', 100000)$$,
  'P0001', 'shop_not_ok', 'He cannot propose it for a fridge');
select throws_ok($$select public.workshop_propose('40000000-0000-0000-0000-0000000000e5', '50000000-0000-0000-0000-0000000000e1', 100000)$$,
  'P0001', 'invalid_step', 'or before the customer has approved the quote');
select throws_ok($$select public.workshop_propose('40000000-0000-0000-0000-0000000000e1', '50000000-0000-0000-0000-0000000000e1', 2000000)$$,
  'P0001', 'value_too_high', 'An appliance worth more than the shop cap (15,000 rupees) is refused');
select throws_ok($$select public.workshop_propose('40000000-0000-0000-0000-0000000000e1', '50000000-0000-0000-0000-0000000000e1', -1)$$,
  'P0001', 'invalid_order', 'A negative value is refused');
select pg_temp.act_as('e3');
select throws_ok($$select public.workshop_propose('40000000-0000-0000-0000-0000000000e1', '50000000-0000-0000-0000-0000000000e1', 100000)$$,
  'P0001', 'not_found', 'Another expert cannot propose on this job');
select pg_temp.act_as('e2');
select lives_ok($$select public.workshop_propose('40000000-0000-0000-0000-0000000000e1', '50000000-0000-0000-0000-0000000000e1', 100000)$$,
  'He proposes the shop and a value of 1,000 rupees');
select lives_ok($$select public.workshop_propose('40000000-0000-0000-0000-0000000000e1', '50000000-0000-0000-0000-0000000000e1', 120000)$$,
  'A new proposal replaces one nobody has answered');
select is(pg_temp.live_orders('e1'), 1, 'so there is still one live order');

-- ---------------------------------------------------------------- customer approval
select pg_temp.act_as('e1');
select is(public.workshop_for_case('30000000-0000-0000-0000-0000000000e1') ->> 'status', 'proposed', 'The customer sees the proposal');
select is(public.workshop_for_case('30000000-0000-0000-0000-0000000000e1') -> 'shop' ->> 'name', 'Workshop One', 'and which shop it is');
select is(public.workshop_for_case('30000000-0000-0000-0000-0000000000e1') -> 'pickup_code', 'null'::jsonb, 'There is no handover code until they approve');
select pg_temp.act_as('e3');
select throws_ok($$select public.workshop_respond('30000000-0000-0000-0000-0000000000e1', true)$$, 'P0001', 'not_found',
  'Only the customer can answer it');
select pg_temp.act_as('e2');
select throws_ok($$select public.workshop_pickup(pg_temp.order_of('e1'), '0000', pg_temp.ph('e1', 2))$$, 'P0001', 'invalid_step',
  'The expert cannot pick up before the customer approves');
select pg_temp.act_as('e1');
select lives_ok($$select public.workshop_respond('30000000-0000-0000-0000-0000000000e1', true)$$, 'The customer approves the shop');
select ok(public.workshop_for_case('30000000-0000-0000-0000-0000000000e1') ->> 'pickup_code' ~ '^[0-9]{4}$',
  'and gets a 4-digit handover code');
select ok(public.workshop_for_case('30000000-0000-0000-0000-0000000000e1') ->> 'due_at' is not null, 'and a promised date');
select is((public.workshop_for_case('30000000-0000-0000-0000-0000000000e1') ->> 'promised_hours')::int, 6,
  'which is 6 hours for a grinder and a mixer, set by the server');
select pg_temp.act_as('e2');
select is(public.workshop_for_case('30000000-0000-0000-0000-0000000000e1') -> 'pickup_code', 'null'::jsonb,
  'The expert does not see the code: the customer gives it to him');

-- ---------------------------------------------------------------- nothing is finished or billed at home
select throws_ok($$select public.advance_job('40000000-0000-0000-0000-0000000000e1', 'work_done')$$, 'P0001', 'workshop_open',
  'He cannot mark the work done at home while the appliance is going to the shop');
select throws_ok($$select public.collect_cash('40000000-0000-0000-0000-0000000000e1')$$, 'P0001', 'invalid_step',
  'or collect cash before it is handed back');

-- ---------------------------------------------------------------- pickup
select throws_ok($$select public.workshop_pickup(pg_temp.order_of('e1'), '12x4', pg_temp.ph('e1', 2))$$, 'P0001', 'wrong_code',
  'A wrong handover code is refused');
select throws_ok($$select public.workshop_pickup(pg_temp.order_of('e1'), pg_temp.pickup_code('e1'), pg_temp.ph('e1', 1))$$, 'P0001', 'photos_needed',
  'Pickup needs 2 photos');
select throws_ok($$select public.workshop_pickup(pg_temp.order_of('e1'), pg_temp.pickup_code('e1'), '["30000000-0000-0000-0000-0000000000e9/x/1.jpg","30000000-0000-0000-0000-0000000000e9/x/2.jpg"]'::jsonb)$$,
  'P0001', 'invalid_photos', 'and photos of this order only');
select lives_ok($$select public.workshop_pickup(pg_temp.order_of('e1'), pg_temp.pickup_code('e1'), pg_temp.ph('e1', 2), 'Scratch on the lid')$$,
  'With the right code and 2 photos the appliance is picked up');

-- ---------------------------------------------------------------- stages at the shop
select throws_ok($$select public.workshop_stage(pg_temp.order_of('e1'), 'repairing', '[]'::jsonb)$$, 'P0001', 'invalid_step',
  'Stages cannot be skipped');
select throws_ok($$select public.workshop_stage(pg_temp.order_of('e1'), 'at_shop', pg_temp.ph('e1', 1))$$, 'P0001', 'photos_needed',
  'The shop receipt needs 2 photos');
select lives_ok($$select public.workshop_stage(pg_temp.order_of('e1'), 'at_shop', pg_temp.ph('e1', 2))$$, 'The shop receipt is recorded');
select lives_ok($$select public.workshop_stage(pg_temp.order_of('e1'), 'diagnosed', '[]'::jsonb, 'Motor winding burnt')$$, 'then the diagnosis');
select lives_ok($$select public.workshop_stage(pg_temp.order_of('e1'), 'repairing', '[]'::jsonb)$$, 'then the repair');
select throws_ok($$select public.workshop_deliver(pg_temp.order_of('e1'), '0000', pg_temp.ph('e1', 1))$$, 'P0001', 'invalid_step',
  'It cannot be delivered before it is ready');
select throws_ok($$select public.workshop_stage(pg_temp.order_of('e1'), 'ready', '[]'::jsonb)$$, 'P0001', 'photos_needed',
  'Ready needs a photo');
select lives_ok($$select public.workshop_stage(pg_temp.order_of('e1'), 'ready', pg_temp.ph('e1', 1))$$, 'Ready is recorded with a photo');

-- ---------------------------------------------------------------- delivery
select pg_temp.act_as('e1');
select ok(public.workshop_for_case('30000000-0000-0000-0000-0000000000e1') ->> 'delivery_code' ~ '^[0-9]{4}$',
  'The customer now has a delivery code');
select pg_temp.act_as('e2');
select throws_ok($$select public.workshop_deliver(pg_temp.order_of('e1'), '12x4', pg_temp.ph('e1', 1))$$, 'P0001', 'wrong_code',
  'A wrong delivery code is refused');
select lives_ok($$select public.workshop_deliver(pg_temp.order_of('e1'), pg_temp.delivery_code('e1'), pg_temp.ph('e1', 1))$$,
  'With the right code and a photo it is delivered');
select is(pg_temp.status_of('job', 'e1') || '/' || pg_temp.status_of('case', 'e1'), 'work_done/completed',
  'which finishes the job');
select lives_ok($$select public.collect_cash('40000000-0000-0000-0000-0000000000e1')$$, 'and cash can now be collected');
select is(jsonb_array_length(public.workshop_for_case('30000000-0000-0000-0000-0000000000e1') -> 'events'), 6,
  'Every step is on record: pickup, receipt, diagnosis, repair, ready, delivery');
select pg_temp.act_as('e3');
select throws_ok($$select public.workshop_for_case('30000000-0000-0000-0000-0000000000e1')$$, 'P0001', 'not_found',
  'Someone not on the booking cannot read it');

-- ---------------------------------------------------------------- problems go back to the same shop
select pg_temp.act_as('e1');
select lives_ok($$select public.report_problem('30000000-0000-0000-0000-0000000000e1', 'The grinder stopped again after two days')$$,
  'The customer reports a problem inside the guarantee');
select pg_temp.act_as_staff();
select is(public.staff_claims() -> 0 ->> 'shop_name', 'Workshop One', 'Staff see the shop it came from on the claim');

-- ---------------------------------------------------------------- staff
select is(jsonb_array_length(public.staff_workshop_orders('delivered')), 1, 'Staff list the delivered order');
select lives_ok($$select public.staff_set_shop_cap('50000000-0000-0000-0000-0000000000e1', 2500000)$$, 'Staff raise a shop cap');
select throws_ok($$select public.staff_set_shop_cap('50000000-0000-0000-0000-0000000000e1', 50)$$, 'P0001', 'invalid_shop', 'but not below 1,000 rupees');
select is((select (s ->> 'value_cap_paise')::int from jsonb_array_elements(public.staff_shops()) s limit 1), 2500000,
  'and the staff shop list shows it');

-- ---------------------------------------------------------------- declined and cancelled
select pg_temp.act_as('e2');
select lives_ok($$select public.workshop_propose('40000000-0000-0000-0000-0000000000e3', '50000000-0000-0000-0000-0000000000e1', 90000)$$,
  'He proposes the shop on another booking');
select pg_temp.act_as('e1');
select lives_ok($$select public.workshop_respond('30000000-0000-0000-0000-0000000000e3', false)$$, 'The customer declines it');
select ok(public.workshop_for_case('30000000-0000-0000-0000-0000000000e3') is null, 'and there is no workshop order left');
select pg_temp.act_as('e2');
select lives_ok($$select public.workshop_propose('40000000-0000-0000-0000-0000000000e3', '50000000-0000-0000-0000-0000000000e1', 90000)$$,
  'He can propose again after a decline');
select lives_ok($$select public.workshop_propose('40000000-0000-0000-0000-0000000000e4', '50000000-0000-0000-0000-0000000000e1', 90000)$$,
  'A third booking is proposed');
select pg_temp.act_as('e1');
select public.workshop_respond('30000000-0000-0000-0000-0000000000e4', true);
select pg_temp.act_as_staff();
select throws_ok($$select public.staff_cancel_workshop(pg_temp.order_of('e4'), '  ')$$, 'P0001', 'invalid_note', 'Staff need a note to end an order');
select lives_ok($$select public.staff_cancel_workshop(pg_temp.order_of('e4'), 'Shop closed down')$$, 'and can then end a stuck one');
select pg_temp.act_as('e1');
select ok(public.workshop_for_case('30000000-0000-0000-0000-0000000000e4') is null, 'which the customer no longer sees');

select * from finish();
rollback;
