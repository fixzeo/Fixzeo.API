-- Proves an appliance quote can only list repairs for the appliances on the booking. (Setup shared with workshop.test.sql.)
-- Old header: Proves the workshop flow: proposing a shop, the customer's approval, pickup and delivery codes, photos at
-- each step, the shop value cap, that nothing is billed or finished at home while the appliance is out, and the
-- staff view. Run with: npx supabase test db
begin;
create extension if not exists pgtap with schema extensions;
select plan(4);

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
select pg_temp.act_as('e2');
create function pg_temp.sid(c text) returns text language sql security definer as $$
  select id::text from public.services where code = c
$$;

select throws_ok(
  format($f$select public.submit_quote('40000000-0000-0000-0000-0000000000e5', '[{"service_id":"%s","quantity":1,"unit_price_paise":64900}]'::jsonb)$f$, pg_temp.sid('ap_fridge_repair')),
  'P0001', 'appliance_not_on_booking', 'A fridge repair cannot be quoted on a grinder booking');
select throws_ok(
  format($f$select public.submit_quote('40000000-0000-0000-0000-0000000000e5', '[{"service_id":"%s","quantity":1,"unit_price_paise":34900},{"service_id":"%s","quantity":1,"unit_price_paise":64900}]'::jsonb)$f$,
         pg_temp.sid('ap_grinder_repair'), pg_temp.sid('ap_fridge_repair')),
  'P0001', 'appliance_not_on_booking', 'even when the right repair is listed beside it');
select lives_ok(
  format($f$select public.submit_quote('40000000-0000-0000-0000-0000000000e5', '[{"service_id":"%s","quantity":1,"unit_price_paise":34900}]'::jsonb)$f$, pg_temp.sid('ap_grinder_repair')),
  'The repair of the booked appliance can be quoted');
select is((select count(*)::int from public.quote_items where case_id = '30000000-0000-0000-0000-0000000000e5'), 1,
  'and the quote holds only that line');

select * from finish();
rollback;
