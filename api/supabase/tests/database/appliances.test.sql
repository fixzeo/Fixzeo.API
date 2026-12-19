-- Proves appliance orders: expert and shop lists, links with approval, booking one or many appliances,
-- and that an order reaches ONLY experts with an approved shop for every appliance on it.
-- Run with: npx supabase test db
begin;
create extension if not exists pgtap with schema extensions;
select plan(43);

-- ---------------------------------------------------------------- setup (as postgres)
insert into auth.users (id, phone, aud, role) values
  ('00000000-0000-0000-0000-0000000000d1', '919123400071', 'authenticated', 'authenticated'),
  ('00000000-0000-0000-0000-0000000000d2', '919123400072', 'authenticated', 'authenticated'),
  ('00000000-0000-0000-0000-0000000000d3', '919123400073', 'authenticated', 'authenticated'),
  ('00000000-0000-0000-0000-0000000000d4', '919123400074', 'authenticated', 'authenticated'),
  ('00000000-0000-0000-0000-0000000000d5', '919123400075', 'authenticated', 'authenticated'),
  ('00000000-0000-0000-0000-0000000000d6', '919123400076', 'authenticated', 'authenticated');
update public.pros set is_online = false where id::text not like '00000000-0000-0000-0000-0000000000d_';
-- d2 and d3 repair grinders; d3 mixers too. d4 repairs nothing yet. All are active and online.
insert into public.pros (id, full_name, trades, status, level, is_online, last_seen_at) values
  ('00000000-0000-0000-0000-0000000000d2', 'Grinder Only', '{electrical}', 'active', 2, true, now()),
  ('00000000-0000-0000-0000-0000000000d3', 'Grinder And Mixer', '{electrical}', 'active', 2, true, now()),
  ('00000000-0000-0000-0000-0000000000d4', 'No Shop', '{electrical}', 'active', 2, true, now());
insert into public.homes (id, owner_id, address_line, pincode) values
  ('20000000-0000-0000-0000-0000000000d1', '00000000-0000-0000-0000-0000000000d1', 'Flat 5, Appliance Test', '500081');
delete from public.shops;
insert into public.shops (id, name, address, pincode, location, phone, abilities, appliances, status, owner_name, licence_note,
                          owner_id_last4, deposit_paise, visited_at, address_proof_kind) values
  ('50000000-0000-0000-0000-0000000000d1', 'Appliance Works', 'Main road, Madhapur', '500081',
   extensions.st_setsrid(extensions.st_makepoint(78.39, 17.45), 4326)::extensions.geography, '9876500011',
   '{workshop}', '{grinder,mixer}', 'active', 'Owner', 'GST 36AAAAA0000A1Z5', '1234', 1000000, now(), 'licence'),
  ('50000000-0000-0000-0000-0000000000d2', 'Parts Only Shop', 'Side road, Madhapur', '500081',
   extensions.st_setsrid(extensions.st_makepoint(78.39, 17.46), 4326)::extensions.geography, '9876500012',
   '{parts}', '{}', 'active', 'Owner', 'GST 36BBBBB0000B1Z5', '5678', 1000000, now(), 'licence');

-- appliance repair goes only through a workshop the expert owns (a shop has one owner): d2 owns d1, d3 owns d3
insert into public.shops (id, name, address, pincode, location, phone, abilities, appliances, status, owner_name, licence_note,
                          owner_id_last4, deposit_paise, visited_at, address_proof_kind) values
  ('50000000-0000-0000-0000-0000000000d3', 'Mixer Works', 'Lake road, Madhapur', '500081',
   extensions.st_setsrid(extensions.st_makepoint(78.40, 17.45), 4326)::extensions.geography, '9876500013',
   '{workshop}', '{grinder,mixer}', 'active', 'Owner', 'GST 36CCCCC0000C1Z5', '9012', 1000000, now(), 'licence');
insert into public.shop_members (shop_id, user_id, role) values
  ('50000000-0000-0000-0000-0000000000d1', '00000000-0000-0000-0000-0000000000d2', 'owner'),
  ('50000000-0000-0000-0000-0000000000d3', '00000000-0000-0000-0000-0000000000d3', 'owner');

create function pg_temp.act_as(who text) returns void language sql as $$
  select set_config('request.jwt.claims',
    format('{"sub":"00000000-0000-0000-0000-0000000000%s","role":"authenticated","app_metadata":{}}', who), true);
$$;
create function pg_temp.act_as_staff() returns void language sql as $$
  select set_config('request.jwt.claims',
    '{"sub":"00000000-0000-0000-0000-0000000000d6","role":"authenticated","app_metadata":{"roles":["ops"]}}', true);
$$;
create function pg_temp.slot(days int default 1, hhmm text default '10:00') returns timestamptz language sql as $$
  select (((now() at time zone 'Asia/Kolkata')::date + days) + hhmm::time) at time zone 'Asia/Kolkata'
$$;

-- Link ids are looked up as the owner (the table is closed to app users on purpose).
create function pg_temp.owner_ok() returns void language sql security definer as $$
  update public.shop_links set owner_status = 'approved' $$;
create function pg_temp.link_of(p text) returns uuid language sql security definer as $$
  select id from public.shop_links where pro_id = ('00000000-0000-0000-0000-0000000000' || p)::uuid
$$;

set local role authenticated;

-- ---------------------------------------------------------------- the catalogue
select pg_temp.act_as('d1');
select is((select count(*)::int from public.appliance_types where is_active), 12, 'There are 12 appliance types');
select is((select count(*)::int from public.services where trade = 'appliances' and is_active), 17, 'and an inspection visit plus a list of services');

-- ---------------------------------------------------------------- expert lists
select pg_temp.act_as('d2');
select lives_ok($$select public.pro_set_appliances(array['grinder'])$$, 'An expert chooses the appliances he repairs');
select is((select 'appliances' = any (trades) from public.pros where id = '00000000-0000-0000-0000-0000000000d2'), true,
  'which adds the appliances trade');
select throws_ok($$select public.pro_set_appliances(array['grinder', 'grinder'])$$, 'P0001', 'invalid_appliances', 'The same appliance twice is refused');
select throws_ok($$select public.pro_set_appliances(array['toaster'])$$, 'P0001', 'invalid_appliances', 'An unknown appliance is refused');
select pg_temp.act_as('d3');
select public.pro_set_appliances(array['grinder', 'mixer']);
select pg_temp.act_as('d1');
select throws_ok($$select public.pro_set_appliances(array['grinder'])$$, 'P0001', 'not_a_pro', 'A customer cannot');

-- ---------------------------------------------------------------- links
select pg_temp.act_as('d2');
select is(jsonb_array_length(public.pro_appliance_setup() -> 'shops'), 1, 'Only active workshop shops are offered for a link');
select throws_ok($$select public.pro_request_link('50000000-0000-0000-0000-0000000000d2', array['grinder'])$$, 'P0001', 'not_found',
  'A parts-only shop cannot be linked for appliances');
select throws_ok($$select public.pro_request_link('50000000-0000-0000-0000-0000000000d1', array['fridge'])$$, 'P0001', 'invalid_appliances',
  'A link only for appliances the shop repairs');
select throws_ok($$select public.pro_request_link('50000000-0000-0000-0000-0000000000d1', array['mixer'])$$, 'P0001', 'invalid_appliances',
  'and the expert repairs');
select lives_ok($$select public.pro_request_link('50000000-0000-0000-0000-0000000000d1', array['grinder'])$$, 'An expert asks for a link');
select throws_ok($$select public.pro_request_link('50000000-0000-0000-0000-0000000000d1', array['grinder'])$$, 'P0001', 'link_exists',
  'but only once');
select is(public.pro_appliance_setup() -> 'links' -> 0 ->> 'status', 'pending', 'It starts pending');

-- No approved link yet: nobody can repair grinders.
select is(public.appliance_coverage(), '[]'::jsonb, 'Until a link is approved, no appliance is covered');

select pg_temp.act_as('d3');
select public.pro_request_link('50000000-0000-0000-0000-0000000000d3', array['grinder', 'mixer']);
select pg_temp.act_as('d2');
select throws_ok($$select public.staff_decide_link(pg_temp.link_of('d2'), 'approved')$$, 'P0001', 'not_found',
  'An expert cannot approve links');

select pg_temp.act_as_staff();
select is(jsonb_array_length(public.staff_shop_links('pending')), 2, 'Staff see the two requests');
select pg_temp.owner_ok();  -- the shop owner has approved both (his own steps are tested in shop_signup)
select lives_ok($$select public.staff_decide_link(pg_temp.link_of('d2'), 'approved')$$,
  'Staff approve a link');
select lives_ok($$select public.staff_decide_link(pg_temp.link_of('d3'), 'approved')$$,
  'and another');
select throws_ok($$select public.staff_decide_link(pg_temp.link_of('d3'), 'paused')$$,
  'P0001', 'invalid_step', 'Pausing needs a note');
select is(public.appliance_coverage(), '["grinder", "mixer"]'::jsonb, 'Now grinders and mixers are covered, not fridges');

-- ---------------------------------------------------------------- booking
select pg_temp.act_as('d1');
select lives_ok(
  $$select public.book_appliances('30000000-0000-0000-0000-0000000000d1', '20000000-0000-0000-0000-0000000000d1',
      '[{"type":"grinder","brand":"Preethi","age_years":3,"fault":"ap_grinder_fix","problem":"Not spinning"},{"type":"mixer","fault":"ap_mixer_fix","problem":"Jar leaks"}]'::jsonb, pg_temp.slot())$$,
  'A customer books a grinder and a mixer in one visit');
select is((select trade::text || '/' || job_type::text from public.cases where id = '30000000-0000-0000-0000-0000000000d1'),
  'appliances/diagnose_and_fix', 'It is an inspection visit for the appliances trade');
select is((select count(*)::int from public.case_appliances where case_id = '30000000-0000-0000-0000-0000000000d1'), 2, 'with both appliances recorded');
select ok((select description from public.cases where id = '30000000-0000-0000-0000-0000000000d1') like 'Grinder (Preethi, 3 yrs): Grinder repair - Not spinning%',
  'and a readable description');
select is(public.book_appliances('30000000-0000-0000-0000-0000000000d1', '20000000-0000-0000-0000-0000000000d1', '[]'::jsonb, pg_temp.slot()),
  '30000000-0000-0000-0000-0000000000d1'::uuid, 'Booking again with the same id is safe');
select throws_ok($$select public.book_appliances(gen_random_uuid(), '20000000-0000-0000-0000-0000000000d1',
  '[{"type":"toaster","fault":"ap_grinder_fix","problem":"Not heating"}]'::jsonb, pg_temp.slot())$$, 'P0001', 'invalid_appliances', 'An unknown appliance is refused');
select throws_ok($$select public.book_appliances(gen_random_uuid(), '20000000-0000-0000-0000-0000000000d1',
  '[{"type":"grinder","problem":"Not spinning"}]'::jsonb, pg_temp.slot())$$, 'P0001', 'invalid_appliances', 'and one without a fault');
select throws_ok($$select public.book_appliances(gen_random_uuid(), '20000000-0000-0000-0000-0000000000d1',
  '[{"type":"grinder","fault":"ap_mixer_fix"}]'::jsonb, pg_temp.slot())$$, 'P0001', 'invalid_appliances', 'and a fault of another appliance');
select throws_ok($$select public.book_appliances(gen_random_uuid(), '20000000-0000-0000-0000-0000000000d1',
  '[{"type":"grinder","fault":"ap_grinder_fix","problem":"Not spinning"},{"type":"grinder","fault":"ap_grinder_fix","problem":"Smells burnt"}]'::jsonb, pg_temp.slot())$$,
  'P0001', 'invalid_appliances', 'and the same appliance twice');
select throws_ok($$select public.book_appliances(gen_random_uuid(), '20000000-0000-0000-0000-0000000000d1',
  '[{"type":"grinder","fault":"ap_grinder_fix","problem":"Not spinning"}]'::jsonb, null)$$, 'P0001', 'now_unavailable', 'Appliances cannot be booked for now');

-- ---------------------------------------------------------------- who gets the offer
select pg_temp.act_as('d3');
select is(jsonb_array_length(public.pro_offers()), 1, 'The expert who repairs both gets the offer');
select is(jsonb_array_length(public.pro_offers() -> 0 -> 'appliances'), 2, 'and sees the two appliances');
select pg_temp.act_as('d2');
select is(jsonb_array_length(public.pro_offers()), 0, 'The grinder-only expert does not: he cannot do the mixer');
select pg_temp.act_as('d4');
select is(jsonb_array_length(public.pro_offers()), 0, 'An expert with no shop link does not');

-- A grinder-only booking reaches both linked experts, still not the one without a shop.
select pg_temp.act_as('d1');
select public.book_appliances('30000000-0000-0000-0000-0000000000d2', '20000000-0000-0000-0000-0000000000d1',
  '[{"type":"grinder","fault":"ap_grinder_fix","problem":"Makes a loud noise"}]'::jsonb, pg_temp.slot(1, '12:00'));
select pg_temp.act_as('d2');
select is((select count(*)::int from jsonb_array_elements(public.pro_offers()) o
            where o -> 'appliances' -> 0 ->> 'name_en' = 'Grinder'), 1, 'A grinder order reaches the grinder expert');
select pg_temp.act_as('d4');
select is(jsonb_array_length(public.pro_offers()), 0, 'but never the expert without a shop');

-- Pausing his link takes him out of the next orders.
select pg_temp.act_as_staff();
select public.staff_decide_link(pg_temp.link_of('d2'), 'paused', null, 'Complaint under review');
select pg_temp.act_as('d1');
select public.book_appliances('30000000-0000-0000-0000-0000000000d3', '20000000-0000-0000-0000-0000000000d1',
  '[{"type":"grinder","fault":"ap_grinder_fix","problem":"Jar will not lock"}]'::jsonb, pg_temp.slot(1, '14:00'));
select pg_temp.act_as('d2');
select is((select count(*)::int from jsonb_array_elements(public.pro_offers()) o
            where o -> 'appliances' -> 0 ->> 'name_en' = 'Grinder'), 1, 'A paused link gets no new offers (only the earlier one is left)');

-- ---------------------------------------------------------------- privacy
select pg_temp.act_as('d4');
select is((select count(*)::int from public.case_appliances), 0, 'An expert not on the booking cannot read its appliances');
select pg_temp.act_as('d1');
select is((select count(*)::int from public.case_appliances), 4, 'The customer reads their own');

-- ---------------------------------------------------------------- shop checks
select pg_temp.act_as_staff();
select is(public.staff_save_shop(null, jsonb_build_object('name', 'New Workshop', 'address', 'Road 1, Hyderabad', 'pincode', '500081',
    'lat', 17.45, 'lng', 78.39, 'phone', '9876500013', 'abilities', jsonb_build_array('workshop'), 'appliances', jsonb_build_array('fridge'),
    'licence_note', 'GST 36CCCCC0000C1Z5', 'owner_id_last4', '4321', 'deposit_paise', 1000000, 'visited', true)) is not null, true,
  'Staff add a workshop with its appliances');
select throws_ok($$select public.staff_set_shop_status((select id from public.shops where name = 'New Workshop'), 'active')$$,
  'P0001', 'invalid_step', 'but it cannot go active without address proof');
select throws_ok($$select public.staff_save_shop(null, jsonb_build_object('name', 'Bad One', 'address', 'Road 2, Hyderabad', 'pincode', '500081',
    'lat', 17.45, 'lng', 78.39, 'phone', '9876500014', 'abilities', jsonb_build_array('workshop'), 'appliances', jsonb_build_array('toaster')))$$,
  'P0001', 'invalid_shop', 'An unknown appliance on a shop is refused');

select * from finish();
rollback;
