-- Proves workshop owner access and workshop hours: members of a workshop see the repairs sent to THAT workshop
-- (and nothing of the customer), nobody else does, the expert stays the one who records the work, and a closed
-- workshop takes no new proposal.
-- Run with: npx supabase test db
begin;
create extension if not exists pgtap with schema extensions;
select plan(22);

-- ---------------------------------------------------------------- setup (as postgres)
insert into auth.users (id, phone, aud, role) values
  ('00000000-0000-0000-0000-0000000000e1', '919123400181', 'authenticated', 'authenticated'),
  ('00000000-0000-0000-0000-0000000000e2', '919123400182', 'authenticated', 'authenticated'),
  ('00000000-0000-0000-0000-0000000000e6', '919123400186', 'authenticated', 'authenticated'),
  ('00000000-0000-0000-0000-0000000000e7', '919123400187', 'authenticated', 'authenticated'),
  ('00000000-0000-0000-0000-0000000000e8', '919123400188', 'authenticated', 'authenticated'),
  ('00000000-0000-0000-0000-0000000000e9', '919123400189', 'authenticated', 'authenticated'),
  ('00000000-0000-0000-0000-0000000000ea', '919123400190', 'authenticated', 'authenticated');
update public.pros set is_online = false where id::text not like '00000000-0000-0000-0000-0000000000e_';
insert into public.pros (id, full_name, trades, status, level, is_online, last_seen_at) values
  ('00000000-0000-0000-0000-0000000000e2', 'Shop Expert', '{electrical,appliances}', 'active', 2, true, now());
insert into public.homes (id, owner_id, address_line, pincode) values
  ('20000000-0000-0000-0000-0000000000e1', '00000000-0000-0000-0000-0000000000e1', 'Flat 9, Workshop Owner Test', '500081');
delete from public.shops;
insert into public.shops (id, name, address, pincode, location, phone, abilities, appliances, status, owner_name, licence_note,
                          owner_id_last4, deposit_paise, visited_at, address_proof_kind) values
  ('50000000-0000-0000-0000-0000000000e1', 'Workshop One', 'Main road, Madhapur', '500081',
   extensions.st_setsrid(extensions.st_makepoint(78.39, 17.45), 4326)::extensions.geography, '9876500021',
   '{workshop}', '{grinder,mixer}', 'active', 'Owner', 'GST 36AAAAA0000A1Z5', '1234', 1500000, now(), 'licence'),
  ('50000000-0000-0000-0000-0000000000e2', 'Workshop Two', 'Other road', '500082',
   extensions.st_setsrid(extensions.st_makepoint(78.40, 17.46), 4326)::extensions.geography, '9876500022',
   '{workshop}', '{grinder}', 'active', 'Owner', 'GST 36AAAAA0000A1Z6', '1235', 1500000, now(), 'licence'),
  ('50000000-0000-0000-0000-0000000000e3', 'Parts Only', 'Parts road', '500083',
   extensions.st_setsrid(extensions.st_makepoint(78.41, 17.47), 4326)::extensions.geography, '9876500023',
   '{parts}', '{}', 'active', 'Owner', 'GST 36AAAAA0000A1Z7', '1236', 1500000, now(), 'licence');
insert into public.shop_members (shop_id, user_id, role) values
  ('50000000-0000-0000-0000-0000000000e1', '00000000-0000-0000-0000-0000000000e7', 'owner'),
  ('50000000-0000-0000-0000-0000000000e1', '00000000-0000-0000-0000-0000000000e8', 'staff'),
  ('50000000-0000-0000-0000-0000000000e2', '00000000-0000-0000-0000-0000000000e9', 'owner'),
  ('50000000-0000-0000-0000-0000000000e3', '00000000-0000-0000-0000-0000000000ea', 'owner');
insert into public.shop_hours (shop_id, weekday, opens, closes)
select '50000000-0000-0000-0000-0000000000e1', d, '00:00', '23:59:59' from generate_series(0, 6) d;
insert into public.shop_links (shop_id, pro_id, status, appliances, decided_at) values
  ('50000000-0000-0000-0000-0000000000e1', '00000000-0000-0000-0000-0000000000e2', 'approved', '{grinder,mixer}', now());
insert into public.cases (id, customer_id, home_id, trade, job_type, status, title, description, city_tier, estimate_paise, parts_total_paise, advice_only, requested_now) values
  ('30000000-0000-0000-0000-0000000000e1', '00000000-0000-0000-0000-0000000000e1', '20000000-0000-0000-0000-0000000000e1', 'appliances', 'diagnose_and_fix', 'approved', 'Grinder and mixer', 'Grinder, mixer', 2, 120000, 0, false, false),
  ('30000000-0000-0000-0000-0000000000e3', '00000000-0000-0000-0000-0000000000e1', '20000000-0000-0000-0000-0000000000e1', 'appliances', 'diagnose_and_fix', 'approved', 'Grinder two', 'Grinder', 2, 90000, 0, false, false);
insert into public.case_appliances (case_id, appliance_type, problem) values
  ('30000000-0000-0000-0000-0000000000e1', 'grinder', 'Not spinning'),
  ('30000000-0000-0000-0000-0000000000e1', 'mixer', 'Jar leaks'),
  ('30000000-0000-0000-0000-0000000000e3', 'grinder', 'Motor hums');
insert into public.jobs (id, case_id, pro_id, status, accepted_at, started_at) values
  ('40000000-0000-0000-0000-0000000000e1', '30000000-0000-0000-0000-0000000000e1', '00000000-0000-0000-0000-0000000000e2', 'started', now(), now()),
  ('40000000-0000-0000-0000-0000000000e3', '30000000-0000-0000-0000-0000000000e3', '00000000-0000-0000-0000-0000000000e2', 'started', now(), now());

create function pg_temp.act_as(who text) returns void language sql as $$
  select set_config('request.jwt.claims',
    format('{"sub":"00000000-0000-0000-0000-0000000000%s","role":"authenticated","app_metadata":{}}', who), true);
$$;
create function pg_temp.order_of(c text) returns uuid language sql security definer as $$
  select id from public.workshop_orders where case_id = ('30000000-0000-0000-0000-0000000000' || c)::uuid
   order by created_at desc limit 1 $$;
create function pg_temp.notes(u text, k text) returns integer language sql security definer as $$
  select count(*)::int from public.notifications
   where user_id = ('00000000-0000-0000-0000-0000000000' || u)::uuid and kind = k $$;

set local role authenticated;

-- ---------------------------------------------------------------- hours: a closed workshop takes no proposal
reset role;
update public.shops set manual_closed = true, closed_reason = 'holiday' where id = '50000000-0000-0000-0000-0000000000e1';
set local role authenticated;
select pg_temp.act_as('e2');
select is((public.workshop_shops('40000000-0000-0000-0000-0000000000e3') -> 0 ->> 'open_now')::boolean, false,
  'The expert is told the workshop is closed');
select throws_ok($$select public.workshop_propose('40000000-0000-0000-0000-0000000000e3', '50000000-0000-0000-0000-0000000000e1', 50000)$$,
  'P0001', 'shop_closed', 'A closed workshop takes no new proposal (checked in the backend)');
reset role;
update public.shops set manual_closed = false, closed_reason = null where id = '50000000-0000-0000-0000-0000000000e1';
set local role authenticated;
select pg_temp.act_as('e2');
select is((public.workshop_shops('40000000-0000-0000-0000-0000000000e3') -> 0 ->> 'open_now')::boolean, true,
  'Opened again, it shows as open');
select lives_ok($$select public.workshop_propose('40000000-0000-0000-0000-0000000000e1', '50000000-0000-0000-0000-0000000000e1', 100000)$$,
  'An open workshop takes the proposal');

-- ---------------------------------------------------------------- the owner sees the repair once the customer agrees
select pg_temp.act_as('e7');
select is(jsonb_array_length(public.shop_repairs('50000000-0000-0000-0000-0000000000e1')), 0,
  'A proposal the customer has not answered is not on the owner''s list');
select pg_temp.act_as('e1');
select lives_ok($$select public.workshop_respond('30000000-0000-0000-0000-0000000000e1', true)$$, 'The customer approves the workshop');
select pg_temp.act_as('e7');
select is(jsonb_array_length(public.shop_repairs('50000000-0000-0000-0000-0000000000e1')), 1, 'The owner sees the approved repair');
select is((public.shop_repairs('50000000-0000-0000-0000-0000000000e1') -> 0 ->> 'status') || '/'
          || (public.shop_repairs('50000000-0000-0000-0000-0000000000e1') -> 0 ->> 'pro_name') || '/'
          || (public.shop_repairs('50000000-0000-0000-0000-0000000000e1') -> 0 -> 'appliances')::text,
  'approved/Shop Expert/["grinder", "mixer"]', 'It shows the status, the expert and the appliances');
select is((select count(*)::int from jsonb_object_keys(public.shop_repairs('50000000-0000-0000-0000-0000000000e1') -> 0) k
            where k in ('customer_name', 'address', 'phone', 'photos', 'note', 'pickup_code', 'delivery_code', 'case_id', 'customer_id')), 0,
  'No customer details, codes, photos or notes are shown to the workshop');
select pg_temp.act_as('e8');
select is(jsonb_array_length(public.shop_repairs('50000000-0000-0000-0000-0000000000e1')), 1, 'A staff member of the workshop sees it too');

-- ---------------------------------------------------------------- nobody else does
select pg_temp.act_as('e9');
select throws_ok($$select public.shop_repairs('50000000-0000-0000-0000-0000000000e1')$$, 'P0001', 'not_found',
  'The owner of another workshop cannot see these repairs');
select is(jsonb_array_length(public.shop_repairs('50000000-0000-0000-0000-0000000000e2')), 0, 'Their own workshop has none');
select pg_temp.act_as('ea');
select throws_ok($$select public.shop_repairs('50000000-0000-0000-0000-0000000000e1')$$, 'P0001', 'not_found',
  'A material shop owner cannot see them');
select throws_ok($$select public.shop_repairs('50000000-0000-0000-0000-0000000000e3')$$, 'P0001', 'not_found',
  'A material shop has no repair list at all');
select pg_temp.act_as('e2');
select throws_ok($$select public.shop_repairs('50000000-0000-0000-0000-0000000000e1')$$, 'P0001', 'not_found',
  'The expert is not a member of the workshop, so he does not use the owner''s list');
select pg_temp.act_as('e1');
select throws_ok($$select public.shop_repairs('50000000-0000-0000-0000-0000000000e1')$$, 'P0001', 'not_found',
  'The customer cannot use it');

-- ---------------------------------------------------------------- the expert stays responsible
select pg_temp.act_as('e7');
select throws_ok($$select public.workshop_pickup(pg_temp.order_of('e1'), '000000', '[]'::jsonb)$$, 'P0001', 'not_found',
  'The owner cannot record the pickup: that stays with the expert on the job');
select throws_ok($$select public.workshop_stage(pg_temp.order_of('e1'), 'at_shop', '[]'::jsonb)$$, 'P0001', 'not_found',
  'Nor the stages');
select throws_ok($$select public.workshop_deliver(pg_temp.order_of('e1'), '000000', '[]'::jsonb)$$, 'P0001', 'not_found',
  'Nor the delivery');

-- ---------------------------------------------------------------- they are told
select is(pg_temp.notes('e7', 'repair_update'), 1, 'The owner got a repair notification');
select is(pg_temp.notes('e8', 'repair_update'), 1, 'So did the workshop''s staff member');
select is(pg_temp.notes('e9', 'repair_update') + pg_temp.notes('ea', 'repair_update'), 0, 'Owners of other businesses did not');

select * from finish();
rollback;
