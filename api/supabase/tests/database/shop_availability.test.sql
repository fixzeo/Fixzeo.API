-- Proves shop operating hours and availability: weekly hours with closed days, special dates, manual switch,
-- temporary closure, the shop's own time zone, and that closed shops take no NEW order while orders already
-- confirmed stay usable. The status maths is checked at fixed moments (Mon 21 Dec 2026 is a Monday).
-- Users: a0 customer, a1 shop owner, a2 expert, a3 staff, a4 stranger. Run with: npx supabase test db
begin;
create extension if not exists pgtap with schema extensions;
select plan(69);

insert into auth.users (id, phone, aud, role) select ('00000000-0000-0000-0000-0000000000a' || n)::uuid, '91912340060' || n, 'authenticated', 'authenticated'
  from generate_series(0, 4) n;
update public.pros set is_online = false;
insert into public.pros (id, full_name, trades, status, level, is_online, last_seen_at) values
  ('00000000-0000-0000-0000-0000000000a2', 'Hours Expert', '{electrical}', 'active', 3, false, now());
insert into public.homes (id, owner_id, address_line, pincode) values
  ('20000000-0000-0000-0000-0000000000a0', '00000000-0000-0000-0000-0000000000a0', 'Flat 3, Hours Test', '500001');
insert into public.cases (id, customer_id, home_id, trade, job_type, status, title, city_tier) values
  ('30000000-0000-0000-0000-0000000000a1', '00000000-0000-0000-0000-0000000000a0', '20000000-0000-0000-0000-0000000000a0',
   'electrical', 'diagnose_and_fix', 'in_progress', 'Fan repair', 1);
insert into public.jobs (id, case_id, pro_id, status) values
  ('40000000-0000-0000-0000-0000000000a1', '30000000-0000-0000-0000-0000000000a1', '00000000-0000-0000-0000-0000000000a2', 'started');
delete from public.shops;
insert into public.shops (id, name, address, pincode, location, phone, abilities, status, owner_name, service_radius_m) values
  ('50000000-0000-0000-0000-0000000000a1', 'Hours Shop', 'Main Road, Test Town', '500001',
   extensions.st_setsrid(extensions.st_makepoint(78.48, 17.38), 4326)::extensions.geography, '9123400601', '{parts}', 'active', 'Owner', 6000),
  ('50000000-0000-0000-0000-0000000000a2', 'No Hours Shop', 'Side Road, Test Town', '500001',
   extensions.st_setsrid(extensions.st_makepoint(78.481, 17.381), 4326)::extensions.geography, '9123400602', '{parts}', 'active', 'Owner', 6000);
insert into public.shop_members (shop_id, user_id, role) values
  ('50000000-0000-0000-0000-0000000000a1', '00000000-0000-0000-0000-0000000000a1', 'owner');
insert into public.shop_inventory (shop_id, part_id, price_paise, stock_qty)
select s, p.id, 6800, 20 from public.parts p, (values ('50000000-0000-0000-0000-0000000000a1'::uuid), ('50000000-0000-0000-0000-0000000000a2'::uuid)) v(s)
 where p.code = 'el_p_fan_capacitor';
-- Monday to Saturday 09:00-20:00, Sunday closed (no row)
insert into public.shop_hours (shop_id, weekday, opens, closes)
select '50000000-0000-0000-0000-0000000000a1', d, '09:00', '20:00' from generate_series(1, 6) d;

create function pg_temp.act_as(who text, roles text default '') returns void language sql as $$
  select set_config('request.jwt.claims',
    format('{"sub":"00000000-0000-0000-0000-0000000000%s","role":"authenticated","app_metadata":{"roles":[%s]}}', who, roles), true);
$$;
create function pg_temp.sid(n text) returns uuid language sql security definer as $$ select id from public.shops where name = n $$;
-- the status of the main shop at a moment: open / reason / next opening / closing time
create function pg_temp.st(at text, key text, shop text default 'Hours Shop') returns text language sql security definer as $$
  select private.shop_status(pg_temp.sid(shop), at::timestamptz) ->> key $$;
create function pg_temp.tz(v text) returns timestamptz language sql as $$ select v::timestamptz $$;
create function pg_temp.pid(c text) returns uuid language sql security definer as $$ select id from public.parts where code = c $$;
create function pg_temp.names(j jsonb) returns text language sql as $$
  select coalesce(string_agg(e ->> 'name', ',' order by ord), '') from jsonb_array_elements(j) with ordinality t(e, ord) $$;
create function pg_temp.items(variadic q text[]) returns jsonb language sql security definer as $$
  select jsonb_agg(jsonb_build_object('part_id', pg_temp.pid(split_part(x, ':', 1)), 'qty', split_part(x, ':', 2)::numeric)) from unnest(q) x $$;
create function pg_temp.req() returns uuid language sql security definer as $$
  select id from public.material_requests where case_id = '30000000-0000-0000-0000-0000000000a1' $$;
create function pg_temp.it(c text) returns uuid language sql security definer as $$
  select i.id from public.material_request_items i join public.material_requests r on r.id = i.request_id
   where r.case_id = '30000000-0000-0000-0000-0000000000a1' and i.part_id = pg_temp.pid(c) and i.status <> 'cancelled' order by i.created_at desc limit 1 $$;
create function pg_temp.ordid() returns uuid language sql security definer as $$
  select o.id from public.procurement_orders o join public.material_requests r on r.id = o.request_id
   where r.case_id = '30000000-0000-0000-0000-0000000000a1' limit 1 $$;
create function pg_temp.today_plus(n int) returns text language sql as $$ select ((now() at time zone 'Asia/Kolkata')::date + n)::text $$;

-- ---------------------------------------------------------------- the weekly schedule
select is(pg_temp.st('2026-12-21 10:00+05:30', 'open'), 'true', 'Open on a Monday morning');
select is(pg_temp.tz(pg_temp.st('2026-12-21 10:00+05:30', 'closes_at')), pg_temp.tz('2026-12-21 20:00+05:30'), 'and it says when it closes');
select is(pg_temp.st('2026-12-21 08:00+05:30', 'open'), 'false', 'Closed before opening time');
select is(pg_temp.tz(pg_temp.st('2026-12-21 08:00+05:30', 'next_open')), pg_temp.tz('2026-12-21 09:00+05:30'), 'and opens at 09:00 the same day');
select is(pg_temp.st('2026-12-21 08:00+05:30', 'reason'), 'schedule', 'because of its hours');
select is(pg_temp.st('2026-12-21 19:59:59+05:30', 'open'), 'true', 'Open until the closing minute');
select is(pg_temp.st('2026-12-21 20:00+05:30', 'open'), 'false', 'Closed at closing time');
select is(pg_temp.tz(pg_temp.st('2026-12-21 20:00+05:30', 'next_open')), pg_temp.tz('2026-12-22 09:00+05:30'), 'and opens next morning');
select is(pg_temp.st('2026-12-20 12:00+05:30', 'open'), 'false', 'A day with no hours (Sunday) is a closed day');
select is(pg_temp.tz(pg_temp.st('2026-12-20 12:00+05:30', 'next_open')), pg_temp.tz('2026-12-21 09:00+05:30'), 'and the next opening skips to Monday');

-- ---------------------------------------------------------------- special dates
reset role;
insert into public.shop_special_hours (shop_id, on_date, closed, note) values (pg_temp.sid('Hours Shop'), '2026-12-21', true, 'Holiday');
insert into public.shop_special_hours (shop_id, on_date, closed, opens, closes) values (pg_temp.sid('Hours Shop'), '2026-12-22', false, '10:00', '14:00');
select is(pg_temp.st('2026-12-21 10:00+05:30', 'open'), 'false', 'A date marked closed overrides the weekly hours');
select is(pg_temp.st('2026-12-21 10:00+05:30', 'reason'), 'holiday', 'and says it is a holiday');
select is(pg_temp.tz(pg_temp.st('2026-12-21 10:00+05:30', 'next_open')), pg_temp.tz('2026-12-22 10:00+05:30'), 'The next opening uses the special hours of the next day');
select is(pg_temp.st('2026-12-22 09:30+05:30', 'open'), 'false', 'Special hours replace the usual 09:00 opening');
select is(pg_temp.st('2026-12-22 11:00+05:30', 'open'), 'true', 'and the shop is open inside them');
select is(pg_temp.tz(pg_temp.st('2026-12-22 11:00+05:30', 'closes_at')), pg_temp.tz('2026-12-22 14:00+05:30'), 'until the special closing time');
select is(pg_temp.st('2026-12-22 15:00+05:30', 'open'), 'false', 'and closed after it');
delete from public.shop_special_hours;

-- ---------------------------------------------------------------- temporary closure and the manual switch
update public.shops set closed_until = '2026-12-21 15:00+05:30', closed_reason = 'Family function' where id = pg_temp.sid('Hours Shop');
select is(pg_temp.st('2026-12-21 10:00+05:30', 'open'), 'false', 'A temporary closure closes the shop in working hours');
select is(pg_temp.st('2026-12-21 10:00+05:30', 'reason') || '/' || pg_temp.st('2026-12-21 10:00+05:30', 'note'), 'temporary/Family function',
  'with its reason');
select is(pg_temp.tz(pg_temp.st('2026-12-21 10:00+05:30', 'next_open')), pg_temp.tz('2026-12-21 15:00+05:30'),
  'It reopens when the closure ends, if that is within hours');
select is(pg_temp.st('2026-12-21 16:00+05:30', 'open'), 'true', 'and it is open again afterwards');
update public.shops set closed_until = '2026-12-21 21:00+05:30' where id = pg_temp.sid('Hours Shop');
select is(pg_temp.tz(pg_temp.st('2026-12-21 10:00+05:30', 'next_open')), pg_temp.tz('2026-12-22 09:00+05:30'),
  'A closure that ends after closing time reopens the next day');
update public.shops set closed_until = null, closed_reason = null, manual_closed = true where id = pg_temp.sid('Hours Shop');
select is(pg_temp.st('2026-12-21 10:00+05:30', 'open') || '/' || pg_temp.st('2026-12-21 10:00+05:30', 'reason'), 'false/manual',
  'The Open/Closed switch closes the shop');
select is(pg_temp.st('2026-12-21 10:00+05:30', 'next_open'), null, 'with no next opening until the owner switches it back');
update public.shops set manual_closed = false where id = pg_temp.sid('Hours Shop');

-- ---------------------------------------------------------------- time zone
update public.shops set timezone = 'America/New_York' where id = pg_temp.sid('Hours Shop');
select is(pg_temp.st('2026-12-21 10:00+05:30', 'open'), 'false',
  'Hours are read in the shop''s own zone: 10:00 in India is still Sunday night in New York');
select is(pg_temp.tz(pg_temp.st('2026-12-21 10:00+05:30', 'next_open')), pg_temp.tz('2026-12-21 09:00-05:00'), 'and it opens at 09:00 there');
select is(pg_temp.st('2026-12-21 15:00+00', 'open'), 'true', 'and it is open at 10:00 on the shop''s own clock');
update public.shops set timezone = 'Asia/Kolkata' where id = pg_temp.sid('Hours Shop');

-- ---------------------------------------------------------------- a shop with no hours at all
select is(pg_temp.st('2026-12-21 03:00+05:30', 'open', 'No Hours Shop'), 'true', 'A shop with no hours configured counts as available');
select is(pg_temp.st('2026-12-21 03:00+05:30', 'scheduled', 'No Hours Shop'), 'false', 'and says its hours are not set');
set local role authenticated;

-- ---------------------------------------------------------------- the owner edits availability
select pg_temp.act_as('a1');
select is(jsonb_array_length(public.shop_availability(pg_temp.sid('Hours Shop')) -> 'schedule'), 6, 'The owner reads the weekly schedule');
select is(public.shop_availability(pg_temp.sid('Hours Shop')) ->> 'timezone', 'Asia/Kolkata', 'and the shop''s time zone');
select pg_temp.act_as('a4');
select throws_ok($$select public.shop_availability(pg_temp.sid('Hours Shop'))$$, 'P0001', 'not_found', 'A stranger cannot read it');
select throws_ok($$select public.shop_set_availability(pg_temp.sid('Hours Shop'), '{"manual_closed": true}')$$, 'P0001', 'not_found', 'or change it');
select pg_temp.act_as('a3', '"ops"');
select lives_ok($$select public.shop_availability(pg_temp.sid('Hours Shop'))$$, 'Staff can read it');
select pg_temp.act_as('a1');
select throws_ok($$select public.shop_set_availability(pg_temp.sid('Hours Shop'), '{"schedule": [{"weekday": 1, "opens": "20:00", "closes": "09:00"}]}')$$,
  'P0001', 'invalid_shop', 'Closing before opening is refused');
select throws_ok($$select public.shop_set_availability(pg_temp.sid('Hours Shop'), '{"schedule": [{"weekday": 9, "opens": "09:00", "closes": "20:00"}]}')$$,
  'P0001', 'invalid_shop', 'A day that does not exist is refused');
select throws_ok($$select public.shop_set_availability(pg_temp.sid('Hours Shop'),
  '{"schedule": [{"weekday": 1, "opens": "09:00", "closes": "20:00"}, {"weekday": 1, "opens": "10:00", "closes": "11:00"}]}')$$,
  'P0001', 'invalid_shop', 'The same day twice is refused');
select throws_ok($$select public.shop_set_availability(pg_temp.sid('Hours Shop'), '{"closed_until": "2020-01-01T00:00:00Z"}')$$,
  'P0001', 'invalid_shop', 'A closure that ends in the past is refused');
select throws_ok($$select public.shop_set_availability(pg_temp.sid('Hours Shop'), jsonb_build_object('closed_until', (now() + interval '120 days')::text))$$,
  'P0001', 'invalid_shop', 'A closure longer than 90 days is refused');
select throws_ok($$select public.shop_set_availability(pg_temp.sid('Hours Shop'), jsonb_build_object('special',
  jsonb_build_array(jsonb_build_object('date', '2020-01-01', 'closed', true))))$$, 'P0001', 'invalid_shop', 'A special date in the past is refused');
select throws_ok($$select public.shop_set_availability(pg_temp.sid('Hours Shop'), jsonb_build_object('special',
  jsonb_build_array(jsonb_build_object('date', pg_temp.today_plus(3), 'closed', false, 'opens', '12:00', 'closes', '10:00'))))$$,
  'P0001', 'invalid_shop', 'Special hours that close before they open are refused');
select throws_ok($$select public.shop_set_availability(pg_temp.sid('Hours Shop'), jsonb_build_object('closed_reason', repeat('x', 121)))$$,
  'P0001', 'invalid_shop', 'A very long reason is refused');
select lives_ok($$select public.shop_set_availability(pg_temp.sid('Hours Shop'), jsonb_build_object('special', jsonb_build_array(
  jsonb_build_object('date', pg_temp.today_plus(3), 'closed', true, 'note', 'Festival'),
  jsonb_build_object('date', pg_temp.today_plus(4), 'closed', false, 'opens', '12:00', 'closes', '16:00'))))$$,
  'The owner adds a closed date and a date with special hours');
select is(jsonb_array_length(public.shop_availability(pg_temp.sid('Hours Shop')) -> 'special'), 2, 'Both show in the list of upcoming dates');
select lives_ok($$select public.shop_set_availability(pg_temp.sid('Hours Shop'), '{"special": []}')$$, 'Saving an empty list clears them');
select is(jsonb_array_length(public.shop_availability(pg_temp.sid('Hours Shop')) -> 'special'), 0, 'and they are gone');
select lives_ok($$select public.shop_set_availability(pg_temp.sid('Hours Shop'),
  (select jsonb_build_object('schedule', jsonb_agg(jsonb_build_object('weekday', d, 'opens', '00:00', 'closes', '23:59'))) from generate_series(0, 6) d))$$,
  'The owner sets hours for all seven days');
select is(public.shop_availability(pg_temp.sid('Hours Shop')) -> 'status' ->> 'open', 'true', 'and the shop shows as open now');
select lives_ok($$select public.shop_set_availability(pg_temp.sid('Hours Shop'), jsonb_build_object('closed_until', (now() + interval '2 days')::text, 'closed_reason', 'Family function'))$$,
  'The owner closes it for two days');
select is(public.shop_availability(pg_temp.sid('Hours Shop')) -> 'status' ->> 'reason', 'temporary', 'and it shows as temporarily closed');
select lives_ok($$select public.shop_set_availability(pg_temp.sid('Hours Shop'), '{"closed_until": null, "closed_reason": null}')$$, 'and ends the closure early');
select is(public.shop_availability(pg_temp.sid('Hours Shop')) -> 'status' ->> 'open', 'true', 'It is open again');

-- ---------------------------------------------------------------- closed shops take no new order, confirmed ones stay usable
select pg_temp.act_as('a2');
select lives_ok($$select public.pro_request_materials('40000000-0000-0000-0000-0000000000a1', pg_temp.items('el_p_fan_capacitor:2'))$$,
  'The expert needs 2 capacitors');
select is(pg_temp.names(public.shops_for_materials(17.38, 78.48, pg_temp.items('el_p_fan_capacitor:2'), '500001')), 'Hours Shop,No Hours Shop',
  'Both are offered while the shop is open');
select pg_temp.act_as('a1');
select lives_ok($$select public.shop_set_availability(pg_temp.sid('Hours Shop'), '{"manual_closed": true, "closed_reason": "Stock count"}')$$,
  'The owner switches the shop to Closed');
select pg_temp.act_as('a2');
select is(pg_temp.names(public.shops_for_materials(17.38, 78.48, pg_temp.items('el_p_fan_capacitor:2'), '500001')), 'No Hours Shop',
  'A closed shop is not offered for a new request');
select is(pg_temp.names(public.shops_for_materials(17.38, 78.48, pg_temp.items('el_p_fan_capacitor:2'), '500001', 'nearest', 10, true)), 'No Hours Shop,Hours Shop',
  'unless closed shops are asked for, and then it comes last');
select is((public.shops_for_materials(17.38, 78.48, pg_temp.items('el_p_fan_capacitor:2'), '500001', 'nearest', 10, true) -> 1 ->> 'open_now')::boolean, false,
  'marked closed');
select throws_ok($$select public.pro_choose_shop(pg_temp.req(), pg_temp.sid('Hours Shop'))$$, 'P0001', 'shop_closed', 'and it cannot be chosen');
select pg_temp.act_as('a1');
select lives_ok($$select public.shop_set_availability(pg_temp.sid('Hours Shop'), '{"manual_closed": false}')$$, 'The owner reopens');
select pg_temp.act_as('a2');
select lives_ok($$select public.pro_choose_shop(pg_temp.req(), pg_temp.sid('Hours Shop'))$$, 'and now it can be chosen');
select pg_temp.act_as('a1');
select lives_ok($$select public.shop_confirm_item(pg_temp.it('el_p_fan_capacitor'), 2)$$, 'The shop confirms the order');
select lives_ok($$select public.shop_set_availability(pg_temp.sid('Hours Shop'), '{"manual_closed": true}')$$, 'then closes for the day');
select is(jsonb_array_length(public.shop_orders(pg_temp.sid('Hours Shop'), true)), 1, 'The confirmed order is still on its screen');
select lives_ok($$select public.shop_mark_ready(pg_temp.ordid())$$, 'it can still be made ready');
select lives_ok($$select public.shop_hand_over(pg_temp.it('el_p_fan_capacitor'), 2)$$, 'handed over');
select pg_temp.act_as('a2');
select lives_ok($$select public.pro_receive_item(pg_temp.it('el_p_fan_capacitor'), 2)$$, 'and the expert can still collect it from a closed shop');
select lives_ok($$select public.pro_request_materials('40000000-0000-0000-0000-0000000000a1', pg_temp.items('el_p_switch_6a:1'))$$, 'A new item is requested');
select throws_ok($$select public.pro_choose_shop(pg_temp.req(), pg_temp.sid('Hours Shop'))$$, 'P0001', 'shop_closed',
  'but it cannot be added to the closed shop''s order');

select * from finish();
rollback;
