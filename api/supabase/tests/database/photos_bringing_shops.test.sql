-- Proves customer photos, the parts an expert brings, and partner shops. Run with: npx supabase test db
begin;
create extension if not exists pgtap with schema extensions;
select plan(32);

-- ---------------------------------------------------------------- setup (as postgres)
delete from public.shops; -- other shops on a used database would change the counts
insert into auth.users (id, phone, aud, role) values
  ('00000000-0000-0000-0000-0000000000b1', '919123400061', 'authenticated', 'authenticated'),
  ('00000000-0000-0000-0000-0000000000b2', '919123400062', 'authenticated', 'authenticated'),
  ('00000000-0000-0000-0000-0000000000b3', '919123400063', 'authenticated', 'authenticated'),
  ('00000000-0000-0000-0000-0000000000b4', '919123400064', 'authenticated', 'authenticated'),
  ('00000000-0000-0000-0000-0000000000b5', '919123400065', 'authenticated', 'authenticated');
insert into public.pros (id, full_name, trades, status, level, is_online, last_seen_at) values
  ('00000000-0000-0000-0000-0000000000b2', 'Photo Pro', '{electrical}', 'active', 2, false, now()),
  ('00000000-0000-0000-0000-0000000000b3', 'Other Pro', '{electrical}', 'active', 2, false, now());
-- The home is pinned at Hitech City, Hyderabad.
insert into public.homes (id, owner_id, address_line, pincode, location) values
  ('20000000-0000-0000-0000-0000000000b1', '00000000-0000-0000-0000-0000000000b1', 'Flat 3, Photo Test', '500081',
   extensions.st_setsrid(extensions.st_makepoint(78.3800, 17.4500), 4326)::extensions.geography);
insert into public.cases (id, customer_id, home_id, trade, job_type, status, title, city_tier, estimate_paise, requested_now) values
  ('30000000-0000-0000-0000-0000000000b1', '00000000-0000-0000-0000-0000000000b1', '20000000-0000-0000-0000-0000000000b1',
   'electrical', 'quick_fix', 'scheduled', 'Fan not working', 2, 12900, false);
insert into public.jobs (id, case_id, pro_id, status, accepted_at) values
  ('40000000-0000-0000-0000-0000000000b1', '30000000-0000-0000-0000-0000000000b1', '00000000-0000-0000-0000-0000000000b2', 'accepted', now());
-- The expert is 5 km west of the home (about 78.3340 E, same latitude), seen just now.
update public.pros set last_location = extensions.st_setsrid(extensions.st_makepoint(78.3340, 17.4500), 4326)::extensions.geography,
       last_location_at = now() where id = '00000000-0000-0000-0000-0000000000b2';

create function pg_temp.act_as(who text) returns void language sql as $$
  select set_config('request.jwt.claims',
    format('{"sub":"00000000-0000-0000-0000-0000000000%s","role":"authenticated","app_metadata":{}}', who), true);
$$;
create function pg_temp.act_as_staff() returns void language sql as $$
  select set_config('request.jwt.claims',
    '{"sub":"00000000-0000-0000-0000-0000000000b5","role":"authenticated","app_metadata":{"roles":["ops"]}}', true);
$$;
create function pg_temp.shop(name text, lat double precision, lng double precision, abilities text default 'parts') returns jsonb language sql as $$
  select jsonb_build_object('name', name, 'address', 'Shop road, Hyderabad', 'pincode', '500081', 'lat', lat, 'lng', lng,
    'phone', '9876543210', 'hours', '9 am - 8 pm', 'abilities', jsonb_build_array(abilities),
    'owner_name', 'Owner', 'licence_note', 'GST 36AAAAA0000A1Z5', 'owner_id_last4', '1234', 'deposit_paise', 1000000, 'visited', true,
    'address_proof_kind', 'licence',
    'appliances', case when abilities = 'workshop' then jsonb_build_array('fridge') else '[]'::jsonb end)
$$;

set local role authenticated;

-- ---------------------------------------------------------------- customer photos
select pg_temp.act_as('b1');
select lives_ok(
  $$select public.add_case_photos('30000000-0000-0000-0000-0000000000b1',
      '[{"path":"00000000-0000-0000-0000-0000000000b1/30000000-0000-0000-0000-0000000000b1/a.jpg","kind":"problem"},
        {"path":"00000000-0000-0000-0000-0000000000b1/30000000-0000-0000-0000-0000000000b1/b.jpg","kind":"model_sticker"}]'::jsonb)$$,
  'A customer adds photos to their booking');
select throws_ok(
  $$select public.add_case_photos('30000000-0000-0000-0000-0000000000b1',
      '[{"path":"00000000-0000-0000-0000-0000000000b9/30000000-0000-0000-0000-0000000000b1/a.jpg","kind":"problem"}]'::jsonb)$$,
  'P0001', 'invalid_photos', 'A path outside their own folder is refused');
select throws_ok(
  $$select public.add_case_photos('30000000-0000-0000-0000-0000000000b1',
      '[{"path":"00000000-0000-0000-0000-0000000000b1/30000000-0000-0000-0000-0000000000b1/c.jpg","kind":"selfie"}]'::jsonb)$$,
  'P0001', 'invalid_photos', 'An unknown kind is refused');
select throws_ok(
  $$select public.add_case_photos('30000000-0000-0000-0000-0000000000b1',
      '[{"path":"00000000-0000-0000-0000-0000000000b1/30000000-0000-0000-0000-0000000000b1/c.jpg","kind":"problem"},
        {"path":"00000000-0000-0000-0000-0000000000b1/30000000-0000-0000-0000-0000000000b1/d.jpg","kind":"problem"},
        {"path":"00000000-0000-0000-0000-0000000000b1/30000000-0000-0000-0000-0000000000b1/e.jpg","kind":"problem"}]'::jsonb)$$,
  'P0001', 'invalid_photos', 'More than 4 photos in all is refused');
select is((select count(*)::int from public.case_photos), 2, 'Two photos are linked');
select pg_temp.act_as('b4');
select throws_ok(
  $$select public.add_case_photos('30000000-0000-0000-0000-0000000000b1',
      '[{"path":"00000000-0000-0000-0000-0000000000b4/30000000-0000-0000-0000-0000000000b1/a.jpg","kind":"problem"}]'::jsonb)$$,
  'P0001', 'not_found', 'Another customer cannot add photos to this booking');
select is((select count(*)::int from public.case_photos), 0, 'and cannot see them');

select pg_temp.act_as('b2');
select is((select count(*)::int from public.case_photos), 2, 'The expert on the job sees the photos');
select is((select jsonb_array_length(j -> 'photos') from jsonb_array_elements(public.pro_jobs()) j
            where j ->> 'job_id' = '40000000-0000-0000-0000-0000000000b1'), 2, 'and they come with his job');
select pg_temp.act_as('b3');
select is((select count(*)::int from public.case_photos), 0, 'Another expert does not see them');
select pg_temp.act_as('b2');
select is(private.can_read_case_photo('00000000-0000-0000-0000-0000000000b1/30000000-0000-0000-0000-0000000000b1/a.jpg'), true,
  'The expert on the job may read the files');
select pg_temp.act_as('b3');
select is(private.can_read_case_photo('00000000-0000-0000-0000-0000000000b1/30000000-0000-0000-0000-0000000000b1/a.jpg'), false,
  'Another expert may not');
select pg_temp.act_as('b1');
select is(private.can_read_case_photo('00000000-0000-0000-0000-0000000000b1/30000000-0000-0000-0000-0000000000b1/a.jpg'), true,
  'The customer may');

-- ---------------------------------------------------------------- parts the expert brings
select pg_temp.act_as('b2');
select lives_ok(
  $$select public.set_bringing('40000000-0000-0000-0000-0000000000b1',
      jsonb_build_array(jsonb_build_object('part_id', (select id from public.parts where code = 'el_p_fan_capacitor'), 'quantity', 2)))$$,
  'The expert says which parts he brings');
select is((select (j -> 'bringing' -> 0 ->> 'price_paise')::int from jsonb_array_elements(public.pro_jobs()) j
            where j ->> 'job_id' = '40000000-0000-0000-0000-0000000000b1'), 6000, 'The list shows the list price');
select throws_ok(
  $$select public.set_bringing('40000000-0000-0000-0000-0000000000b1',
      jsonb_build_array(jsonb_build_object('part_id', (select id from public.parts where code = 'pl_p_tap_cartridge'), 'quantity', 1)))$$,
  'P0001', 'invalid_items', 'A part from another trade is refused');
select throws_ok(
  $$select public.set_bringing('40000000-0000-0000-0000-0000000000b1',
      jsonb_build_array(jsonb_build_object('part_id', (select id from public.parts where code = 'el_p_mcb_16a'), 'quantity', 11)))$$,
  'P0001', 'invalid_items', 'A quantity above 10 is refused');
select pg_temp.act_as('b3');
select throws_ok($$select public.set_bringing('40000000-0000-0000-0000-0000000000b1', '[]'::jsonb)$$,
  'P0001', 'not_found', 'Another expert cannot change it');
select pg_temp.act_as('b1');
select is((public.booking_live_status('30000000-0000-0000-0000-0000000000b1') -> 'bringing' -> 0 ->> 'quantity')::int, 2,
  'The customer sees what the expert is bringing');
select pg_temp.act_as('b2');
select lives_ok($$select public.set_bringing('40000000-0000-0000-0000-0000000000b1', '[]'::jsonb)$$, 'The expert can clear the list');
select is((select jsonb_array_length(j -> 'bringing') from jsonb_array_elements(public.pro_jobs()) j
            where j ->> 'job_id' = '40000000-0000-0000-0000-0000000000b1'), 0, 'and nothing is left');

-- ---------------------------------------------------------------- partner shops
select pg_temp.act_as('b1');
select throws_ok($$select public.staff_shops()$$, 'P0001', 'not_found', 'A customer cannot list shops');
select throws_ok($$select public.staff_save_shop(null, pg_temp.shop('Sneaky', 17.45, 78.38))$$, 'P0001', 'not_found', 'or add one');
select pg_temp.act_as_staff();
-- Near the way (about 2.8 km west of the home, between the expert and the home), far away, and a workshop only.
select lives_ok($$select public.staff_save_shop(null, pg_temp.shop('Way Electricals', 17.4500, 78.3550))$$, 'Staff add a shop');
select public.staff_save_shop(null, pg_temp.shop('Far Hardware', 17.3000, 78.5000));
select public.staff_save_shop(null, pg_temp.shop('Fridge Works', 17.4500, 78.3550, 'workshop'));
select throws_ok($$select public.staff_save_shop(null, pg_temp.shop('Bad Pin', 120, 78.5))$$, 'P0001', 'invalid_shop', 'A bad map pin is refused');
select is(jsonb_array_length(public.staff_shops('applied')), 3, 'New shops start as applied');
select throws_ok($$select public.staff_set_shop_status((select id from public.shops where name = 'Way Electricals'), 'rejected')$$,
  'P0001', 'invalid_shop', 'Rejecting needs a note');
select lives_ok($$select public.staff_set_shop_status((select id from public.shops where name = 'Way Electricals'), 'active')$$, 'A checked shop can go active');
select public.staff_set_shop_status((select id from public.shops where name = 'Far Hardware'), 'active');
select public.staff_set_shop_status((select id from public.shops where name = 'Fridge Works'), 'active');

-- An unchecked shop cannot go active
select public.staff_save_shop(null, jsonb_set(pg_temp.shop('Unchecked', 17.45, 78.35), '{visited}', 'false'));
select throws_ok($$select public.staff_set_shop_status((select id from public.shops where name = 'Unchecked'), 'active')$$,
  'P0001', 'invalid_step', 'but a shop nobody visited cannot');

select pg_temp.act_as('b2');
select is((select string_agg(e ->> 'name', ',') from jsonb_array_elements(public.pro_nearby_shops('40000000-0000-0000-0000-0000000000b1')) e),
  'Way Electricals', 'The expert is shown only the active parts shop near his way');
select ok((public.pro_nearby_shops('40000000-0000-0000-0000-0000000000b1') -> 0 ->> 'detour_m')::int < 200,
  'A shop right on the way has a small detour');
select pg_temp.act_as('b3');
select throws_ok($$select public.pro_nearby_shops('40000000-0000-0000-0000-0000000000b1')$$, 'P0001', 'not_found',
  'Another expert cannot ask about this job');

select * from finish();
rollback;
