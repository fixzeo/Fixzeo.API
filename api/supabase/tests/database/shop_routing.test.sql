-- Proves shop routing: the server (not the screen) decides which shops may take a request, a shop that
-- does not answer loses the item and is not offered it again, a shop that declines is not offered it again,
-- two requests cannot reserve the same last unit, and an expert buying from his own shop is allowed only
-- when nobody else near the job can supply the items.
-- Run with: npx supabase test db
begin;
create extension if not exists pgtap with schema extensions;
select plan(37);

-- ---------------------------------------------------------------- setup (as postgres)
insert into auth.users (id, phone, aud, role)
select ('00000000-0000-0000-0000-0000000000f' || n)::uuid, '91912340030' || n, 'authenticated', 'authenticated' from generate_series(0, 7) n;
insert into public.pros (id, full_name, trades, status, level) values
  ('00000000-0000-0000-0000-0000000000f1', 'Expert One', '{electrical}', 'active', 3),
  ('00000000-0000-0000-0000-0000000000f6', 'Expert Two', '{electrical}', 'active', 3);
insert into public.homes (id, owner_id, address_line, pincode, location) values
  ('20000000-0000-0000-0000-0000000000f0', '00000000-0000-0000-0000-0000000000f0', 'Flat 1, Routing Test', '500001',
   extensions.st_setsrid(extensions.st_makepoint(78.48, 17.38), 4326)::extensions.geography);
insert into public.cases (id, customer_id, home_id, trade, job_type, status, title, city_tier) values
  ('30000000-0000-0000-0000-0000000000f1', '00000000-0000-0000-0000-0000000000f0', '20000000-0000-0000-0000-0000000000f0', 'electrical', 'diagnose_and_fix', 'in_progress', 'Fan', 1),
  ('30000000-0000-0000-0000-0000000000f2', '00000000-0000-0000-0000-0000000000f0', '20000000-0000-0000-0000-0000000000f0', 'electrical', 'diagnose_and_fix', 'in_progress', 'Sockets', 1);
insert into public.jobs (id, case_id, pro_id, status) values
  ('40000000-0000-0000-0000-0000000000f1', '30000000-0000-0000-0000-0000000000f1', '00000000-0000-0000-0000-0000000000f1', 'started'),
  ('40000000-0000-0000-0000-0000000000f2', '30000000-0000-0000-0000-0000000000f2', '00000000-0000-0000-0000-0000000000f6', 'started');
delete from public.shops;
-- f1, f2: two ordinary shops near the home. f3: the expert's own shop. f4: a shop in another city. f5: a workshop.
-- f6: a small shop with one socket in stock.
insert into public.shops (id, name, address, pincode, location, phone, abilities, appliances, status) values
  ('50000000-0000-0000-0000-0000000000f1', 'Shop One', 'Main Road', '500001', extensions.st_setsrid(extensions.st_makepoint(78.481, 17.381), 4326)::extensions.geography, '9123400301', '{parts}', '{}', 'active'),
  ('50000000-0000-0000-0000-0000000000f2', 'Shop Two', 'Side Road', '500001', extensions.st_setsrid(extensions.st_makepoint(78.482, 17.382), 4326)::extensions.geography, '9123400302', '{parts}', '{}', 'active'),
  ('50000000-0000-0000-0000-0000000000f3', 'Expert Own Shop', 'Own Road', '500001', extensions.st_setsrid(extensions.st_makepoint(78.483, 17.383), 4326)::extensions.geography, '9123400303', '{parts}', '{}', 'active'),
  ('50000000-0000-0000-0000-0000000000f4', 'Far Shop', 'Other City', '110001', extensions.st_setsrid(extensions.st_makepoint(77.2, 28.6), 4326)::extensions.geography, '9123400304', '{parts}', '{}', 'active'),
  ('50000000-0000-0000-0000-0000000000f5', 'Workshop Only', 'Workshop Road', '500001', extensions.st_setsrid(extensions.st_makepoint(78.481, 17.382), 4326)::extensions.geography, '9123400305', '{workshop}', '{fridge}', 'active'),
  ('50000000-0000-0000-0000-0000000000f6', 'Tiny Shop', 'Tiny Road', '500001', extensions.st_setsrid(extensions.st_makepoint(78.484, 17.384), 4326)::extensions.geography, '9123400306', '{parts}', '{}', 'active');
insert into public.shop_members (shop_id, user_id, role) values
  ('50000000-0000-0000-0000-0000000000f1', '00000000-0000-0000-0000-0000000000f2', 'owner'),
  ('50000000-0000-0000-0000-0000000000f2', '00000000-0000-0000-0000-0000000000f3', 'owner'),
  ('50000000-0000-0000-0000-0000000000f3', '00000000-0000-0000-0000-0000000000f1', 'owner'),
  ('50000000-0000-0000-0000-0000000000f4', '00000000-0000-0000-0000-0000000000f4', 'owner'),
  ('50000000-0000-0000-0000-0000000000f5', '00000000-0000-0000-0000-0000000000f5', 'owner'),
  ('50000000-0000-0000-0000-0000000000f6', '00000000-0000-0000-0000-0000000000f3', 'owner');

create function pg_temp.act_as(who text, roles text default '') returns void language sql as $$
  select set_config('request.jwt.claims',
    format('{"sub":"00000000-0000-0000-0000-0000000000%s","role":"authenticated","app_metadata":{"roles":[%s]}}', who, roles), true);
$$;
create function pg_temp.pid(c text) returns uuid language sql security definer as $$ select id from public.parts where code = c $$;
create function pg_temp.req(c text) returns uuid language sql security definer as $$
  select id from public.material_requests where case_id = ('30000000-0000-0000-0000-0000000000' || c)::uuid $$;
create function pg_temp.it(c text, p text) returns uuid language sql security definer as $$
  select i.id from public.material_request_items i
   where i.request_id = pg_temp.req(c) and i.part_id = pg_temp.pid(p) and i.status <> 'cancelled' order by i.created_at desc limit 1 $$;
create function pg_temp.st(c text, p text) returns text language sql security definer as $$
  select status from public.material_request_items where id = pg_temp.it(c, p) $$;
create function pg_temp.excl(c text, p text, shop text) returns boolean language sql security definer as $$
  select ('50000000-0000-0000-0000-0000000000' || shop)::uuid = any (excluded_shops) from public.material_request_items where id = pg_temp.it(c, p) $$;
create function pg_temp.items(variadic q text[]) returns jsonb language sql security definer as $$
  select jsonb_agg(jsonb_build_object('part_id', pg_temp.pid(split_part(x, ':', 1)), 'qty', split_part(x, ':', 2)::numeric)) from unnest(q) x $$;
create function pg_temp.notes(u text, k text) returns integer language sql security definer as $$
  select count(*)::int from public.notifications where user_id = ('00000000-0000-0000-0000-0000000000' || u)::uuid and kind = k $$;
create function pg_temp.notes_r(u text, r text) returns integer language sql security definer as $$
  select count(*)::int from public.notifications
   where user_id = ('00000000-0000-0000-0000-0000000000' || u)::uuid and kind = 'material_update' and params ->> 'result' = r $$;

-- stock: capacitors at f1, f2, f3 (the expert's own), f4 (far), f5 (a workshop: no catalogue, set here to prove it is still refused);
-- regulators at f1; sockets, only one, at f6; a switch only the expert's own shop has.
insert into public.shop_inventory (shop_id, part_id, price_paise, stock_qty)
select s, pg_temp.pid('el_p_fan_capacitor'), 6800, 5
  from unnest(array['50000000-0000-0000-0000-0000000000f1', '50000000-0000-0000-0000-0000000000f2', '50000000-0000-0000-0000-0000000000f3',
                    '50000000-0000-0000-0000-0000000000f4', '50000000-0000-0000-0000-0000000000f5']::uuid[]) s;
insert into public.shop_inventory (shop_id, part_id, price_paise, stock_qty) values
  ('50000000-0000-0000-0000-0000000000f1', pg_temp.pid('el_p_fan_regulator'), 20000, 5),
  ('50000000-0000-0000-0000-0000000000f6', pg_temp.pid('el_p_socket_6a'), 7000, 1),
  ('50000000-0000-0000-0000-0000000000f3', pg_temp.pid('el_p_switch_6a'), 4500, 5);

set local role authenticated;
select pg_temp.act_as('f1');
select lives_ok($$select public.pro_request_materials('40000000-0000-0000-0000-0000000000f1', pg_temp.items('el_p_fan_capacitor:1'))$$,
  'The expert asks for a capacitor');

-- ---------------------------------------------------------------- eligibility is enforced by the server
select throws_ok($$select public.pro_choose_shop(pg_temp.req('f1'), '50000000-0000-0000-0000-0000000000f4')$$, 'P0001', 'shop_not_eligible',
  'A shop in another city cannot be chosen, even though the call is made directly');
select throws_ok($$select public.pro_choose_shop(pg_temp.req('f1'), '50000000-0000-0000-0000-0000000000f5')$$, 'P0001', 'shop_not_eligible',
  'A workshop is not a material shop and cannot take a material order');
select throws_ok($$select public.pro_choose_shop(pg_temp.req('f1'), gen_random_uuid())$$, 'P0001', 'invalid_step',
  'A shop that does not exist is refused');
select pg_temp.act_as('f6');
select throws_ok($$select public.pro_choose_shop(pg_temp.req('f1'), '50000000-0000-0000-0000-0000000000f1')$$, 'P0001', 'not_found',
  'An expert who is not on the booking cannot route its materials');

-- ---------------------------------------------------------------- self-dealing
select pg_temp.act_as('f1');
select throws_ok($$select public.pro_choose_shop(pg_temp.req('f1'), '50000000-0000-0000-0000-0000000000f3')$$, 'P0001', 'own_shop_not_allowed',
  'The expert cannot use his own shop while other shops near the job can supply the item');
select lives_ok($$select public.pro_request_materials('40000000-0000-0000-0000-0000000000f1', pg_temp.items('el_p_switch_6a:1'))$$,
  'He asks for a switch that only his own shop stocks');
select lives_ok($$select public.pro_choose_shop(pg_temp.req('f1'), '50000000-0000-0000-0000-0000000000f3', array[pg_temp.it('f1', 'el_p_switch_6a')])$$,
  'Then his own shop is allowed, because nobody else can supply it');
select is((select (i ->> 'own_shop')::boolean from jsonb_array_elements(public.case_materials('30000000-0000-0000-0000-0000000000f1') -> 'items') i
            where i ->> 'part_id' = pg_temp.pid('el_p_switch_6a')::text), true, 'The expert sees that the order is flagged as his own shop');
select pg_temp.act_as('f0');
select is((select (i ->> 'own_shop')::boolean from jsonb_array_elements(public.case_materials('30000000-0000-0000-0000-0000000000f1') -> 'items') i
            where i ->> 'part_id' = pg_temp.pid('el_p_switch_6a')::text), true, 'So does the customer: it is shown, not hidden');
select pg_temp.act_as('f7', '"ops"');
select is(jsonb_array_length(public.staff_own_shop_orders()), 1, 'Staff can list own-shop orders for audit');
select pg_temp.act_as('f2');
select throws_ok($$select public.staff_own_shop_orders()$$, 'P0001', 'not_found', 'Nobody else can');

-- ---------------------------------------------------------------- a shop that does not answer loses the item
select pg_temp.act_as('f1');
select lives_ok($$select public.pro_choose_shop(pg_temp.req('f1'), '50000000-0000-0000-0000-0000000000f1', array[pg_temp.it('f1', 'el_p_fan_capacitor')])$$,
  'The expert sends the capacitor to Shop One');
select is(pg_temp.notes('f2', 'material_order'), 1, 'The shop is notified of the request');
select is(pg_temp.notes('f3', 'material_order'), 0, 'A shop that was not chosen is not');
select is((select i ->> 'respond_by' from jsonb_array_elements(public.case_materials('30000000-0000-0000-0000-0000000000f1') -> 'items') i
            where i ->> 'part_id' = pg_temp.pid('el_p_fan_capacitor')::text) is not null, true, 'The item shows by when the shop must answer');
select pg_temp.act_as('f2');
select is((public.my_notification_counts() -> 'shop_orders' ->> '50000000-0000-0000-0000-0000000000f1')::int, 1,
  'The shop''s pending count shows the request');
select is((select count(*) from jsonb_array_elements(public.shop_orders('50000000-0000-0000-0000-0000000000f1')) o,
                   jsonb_array_elements(o -> 'items') i where i ->> 'respond_by' is not null)::int, 1,
  'The shop''s own order list shows the answer-by time on the waiting item');
reset role;
update public.material_request_items set routed_at = now() - interval '20 minutes' where id = pg_temp.it('f1', 'el_p_fan_capacitor');
set local role authenticated;
select pg_temp.act_as('f2');
select is(public.my_notification_counts() -> 'shop_orders', '{}'::jsonb, 'After the timeout the request is gone from the shop''s list');
select is(pg_temp.st('f1', 'el_p_fan_capacitor'), 'requested', 'The item went back to the expert');
select is(pg_temp.excl('f1', 'el_p_fan_capacitor', 'f1'), true, 'The shop that stayed silent is excluded from that item');
select is(pg_temp.notes_r('f1', 'timeout'), 1, 'The expert is told the shop did not answer in time');
select pg_temp.act_as('f1');
select throws_ok($$select public.pro_choose_shop(pg_temp.req('f1'), '50000000-0000-0000-0000-0000000000f1', array[pg_temp.it('f1', 'el_p_fan_capacitor')])$$,
  'P0001', 'shop_not_eligible', 'It cannot be sent to that shop again');
select lives_ok($$select public.pro_choose_shop(pg_temp.req('f1'), '50000000-0000-0000-0000-0000000000f2', array[pg_temp.it('f1', 'el_p_fan_capacitor')])$$,
  'Safe rerouting: it goes to another eligible shop');
select pg_temp.act_as('f3');
select lives_ok($$select public.shop_decline_item(pg_temp.it('f1', 'el_p_fan_capacitor'))$$, 'That shop declines it');
select is(pg_temp.excl('f1', 'el_p_fan_capacitor', 'f2'), true, 'A shop that declines is excluded from that item too');
select is(pg_temp.notes_r('f1', 'declined'), 1, 'The expert is told it was declined');

-- ---------------------------------------------------------------- the timeout can be switched off
reset role;
update private.settings set value = '0' where key = 'material_shop_response_minutes';
set local role authenticated;
select pg_temp.act_as('f1');
select lives_ok($$select public.pro_request_materials('40000000-0000-0000-0000-0000000000f1', pg_temp.items('el_p_fan_regulator:1'))$$, 'A regulator is asked for');
select lives_ok($$select public.pro_choose_shop(pg_temp.req('f1'), '50000000-0000-0000-0000-0000000000f1', array[pg_temp.it('f1', 'el_p_fan_regulator')])$$,
  'It goes to Shop One');
reset role;
update public.material_request_items set routed_at = now() - interval '5 hours' where id = pg_temp.it('f1', 'el_p_fan_regulator');
set local role authenticated;
select pg_temp.act_as('f2');
select public.my_notification_counts();
select is(pg_temp.st('f1', 'el_p_fan_regulator'), 'awaiting_shop', 'With the timeout set to 0 the shop keeps the request');

-- ---------------------------------------------------------------- two requests cannot reserve the last unit
select pg_temp.act_as('f1');
select lives_ok($$select public.pro_request_materials('40000000-0000-0000-0000-0000000000f1', pg_temp.items('el_p_socket_6a:1'))$$, 'One expert asks for the last socket');
select pg_temp.act_as('f6');
select lives_ok($$select public.pro_request_materials('40000000-0000-0000-0000-0000000000f2', pg_temp.items('el_p_socket_6a:1'))$$, 'Another expert asks for it too');
select pg_temp.act_as('f1');
select lives_ok($$select public.pro_choose_shop(pg_temp.req('f1'), '50000000-0000-0000-0000-0000000000f6', array[pg_temp.it('f1', 'el_p_socket_6a')])$$, 'Both route it to the same shop');
select pg_temp.act_as('f6');
select lives_ok($$select public.pro_choose_shop(pg_temp.req('f2'), '50000000-0000-0000-0000-0000000000f6', array[pg_temp.it('f2', 'el_p_socket_6a')])$$, 'Both are accepted for routing');
select pg_temp.act_as('f3');
select lives_ok($$select public.shop_confirm_item(pg_temp.it('f1', 'el_p_socket_6a'), 1)$$, 'The shop confirms the first');
select throws_ok($$select public.shop_confirm_item(pg_temp.it('f2', 'el_p_socket_6a'), 1)$$, 'P0001', 'out_of_stock',
  'The second cannot be confirmed: the unit is already reserved');
select is((select reserved_qty from public.shop_inventory where shop_id = '50000000-0000-0000-0000-0000000000f6'
            and part_id = pg_temp.pid('el_p_socket_6a'))::text, '1.00', 'Exactly one unit is reserved, never two');

select * from finish();
rollback;
