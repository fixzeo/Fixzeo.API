-- Proves a described appliance problem (no appliance picked): it reaches an expert who can repair some appliance with
-- an approved shop, he can quote only appliances he can repair, and the shop and time-limit checks use the quote.
-- Run with: npx supabase test db
begin;
create extension if not exists pgtap with schema extensions;
select plan(12);

-- ---------------------------------------------------------------- setup (as postgres)
insert into auth.users (id, phone, aud, role) values
  ('00000000-0000-0000-0000-0000000000f1', '919123400091', 'authenticated', 'authenticated'),
  ('00000000-0000-0000-0000-0000000000f2', '919123400092', 'authenticated', 'authenticated'),
  ('00000000-0000-0000-0000-0000000000f3', '919123400093', 'authenticated', 'authenticated');
update public.pros set is_online = false where id::text not like '00000000-0000-0000-0000-0000000000f_';
insert into public.pros (id, full_name, trades, status, level, is_online, last_seen_at) values
  ('00000000-0000-0000-0000-0000000000f2', 'Shop Expert', '{electrical,appliances}', 'active', 2, true, now()),
  ('00000000-0000-0000-0000-0000000000f3', 'No Shop Expert', '{electrical,appliances}', 'active', 2, true, now());
insert into public.pro_appliances (pro_id, appliance_type) values
  ('00000000-0000-0000-0000-0000000000f2', 'grinder'),
  ('00000000-0000-0000-0000-0000000000f2', 'mixer'),
  ('00000000-0000-0000-0000-0000000000f3', 'grinder');
insert into public.homes (id, owner_id, address_line, pincode) values
  ('20000000-0000-0000-0000-0000000000f1', '00000000-0000-0000-0000-0000000000f1', 'Flat 3, Described Test', '500081');
delete from public.shops;
insert into public.shops (id, name, address, pincode, location, phone, abilities, appliances, status, owner_name, licence_note,
                          owner_id_last4, deposit_paise, visited_at, address_proof_kind) values
  ('50000000-0000-0000-0000-0000000000f1', 'Workshop One', 'Main road, Madhapur', '500081',
   extensions.st_setsrid(extensions.st_makepoint(78.39, 17.45), 4326)::extensions.geography, '9876500031',
   '{workshop}', '{grinder,mixer}', 'active', 'Owner', 'GST 36AAAAA0000A1Z5', '1234', 1500000, now(), 'licence');
insert into public.shop_members (shop_id, user_id, role) values
  ('50000000-0000-0000-0000-0000000000f1', '00000000-0000-0000-0000-0000000000f2', 'owner');
insert into public.shop_links (shop_id, pro_id, status, appliances, decided_at) values
  ('50000000-0000-0000-0000-0000000000f1', '00000000-0000-0000-0000-0000000000f2', 'approved', '{grinder,mixer}', now());
-- A described problem: an appliance visit with no appliances on it, with a job the expert has started.
insert into public.cases (id, customer_id, home_id, trade, job_type, status, title, description, city_tier, estimate_paise, parts_total_paise, advice_only, requested_now) values
  ('30000000-0000-0000-0000-0000000000f1', '00000000-0000-0000-0000-0000000000f1', '20000000-0000-0000-0000-0000000000f1', 'appliances', 'diagnose_and_fix', 'inspected', 'Described', 'My machine makes a loud noise', 2, 9900, 0, false, false);
insert into public.jobs (id, case_id, pro_id, status, accepted_at, started_at) values
  ('40000000-0000-0000-0000-0000000000f1', '30000000-0000-0000-0000-0000000000f1', '00000000-0000-0000-0000-0000000000f2', 'started', now(), now());

create function pg_temp.act_as(who text) returns void language sql as $$
  select set_config('request.jwt.claims',
    format('{"sub":"00000000-0000-0000-0000-0000000000%s","role":"authenticated","app_metadata":{}}', who), true);
$$;
create function pg_temp.sid(c text) returns text language sql security definer as $$
  select id::text from public.services where code = c
$$;
create function pg_temp.can(p text, c text) returns boolean language sql security definer as $$
  select private.pro_can_do_case_appliances(('00000000-0000-0000-0000-0000000000' || p)::uuid, ('30000000-0000-0000-0000-0000000000' || c)::uuid)
$$;
create function pg_temp.types_of(c text) returns text language sql security definer as $$
  select array_to_string(private.case_appliance_types(('30000000-0000-0000-0000-0000000000' || c)::uuid), ',')
$$;
create function pg_temp.shop_ok(p text, c text) returns boolean language sql security definer as $$
  select private.pro_shop_ok(('00000000-0000-0000-0000-0000000000' || p)::uuid, '50000000-0000-0000-0000-0000000000f1', ('30000000-0000-0000-0000-0000000000' || c)::uuid)
$$;

-- ---------------------------------------------------------------- matching
select is(pg_temp.can('f2', 'f1'), true, 'An expert who repairs some appliance with an approved shop can take a described problem');
select is(pg_temp.can('f3', 'f1'), false, 'An expert with no approved shop cannot');
select is(pg_temp.types_of('f1'), '', 'A described problem lists no appliances yet');

-- ---------------------------------------------------------------- the quote
set local role authenticated;
select pg_temp.act_as('f2');
select throws_ok(
  format($f$select public.submit_quote('40000000-0000-0000-0000-0000000000f1', '[{"service_id":"%s","quantity":1,"unit_price_paise":54900}]'::jsonb)$f$, pg_temp.sid('ap_fridge_fix')),
  'P0001', 'appliance_not_on_booking', 'He cannot quote an appliance he cannot repair');
select lives_ok(
  format($f$select public.submit_quote('40000000-0000-0000-0000-0000000000f1', '[{"service_id":"%s","quantity":1,"unit_price_paise":24900}]'::jsonb)$f$, pg_temp.sid('ap_grinder_fix')),
  'He can quote one he repairs');
select is(pg_temp.types_of('f1'), 'grinder', 'The appliances now come from the quote');
select is(pg_temp.shop_ok('f2', 'f1'), true, 'and his linked shop that repairs it is accepted');
select is(pg_temp.shop_ok('f3', 'f1'), false, 'but another expert cannot use it');
select is((select shop_hours from public.appliance_types where code = 'grinder'), 6::smallint, 'A grinder has the 6 hour limit');

-- ---------------------------------------------------------------- booking by description
create function pg_temp.slot(days int default 1) returns timestamptz language sql as $$
  select (((now() at time zone 'Asia/Kolkata')::date + days) + '10:00'::time) at time zone 'Asia/Kolkata'
$$;
select pg_temp.act_as('f1');
select lives_ok(
  format($f$select public.book_case('30000000-0000-0000-0000-0000000000f2', '20000000-0000-0000-0000-0000000000f1', 'appliances',
            '[{"service_id":"%s","quantity":1}]'::jsonb, pg_temp.slot(1), 'My fridge is warm and makes a noise')$f$, pg_temp.sid('ap_inspection_visit')),
  'A customer can book an appliance visit by describing the problem');
select pg_temp.act_as('f2');
select is(jsonb_array_length(public.pro_offers()), 1, 'It reaches the expert who repairs appliances');
select pg_temp.act_as('f3');
select is(jsonb_array_length(public.pro_offers()), 0, 'but not the expert without an approved shop');

select * from finish();
rollback;
