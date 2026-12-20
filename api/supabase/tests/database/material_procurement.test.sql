-- Proves the procurement flow: an expert asks for materials, a shop reserves and hands them over,
-- both sides count, use and returns are tracked, disputes are settled by staff, and the customer sees
-- only what was used.
-- Run with: npx supabase test db
begin;
create extension if not exists pgtap with schema extensions;
select plan(67);

insert into auth.users (id, phone, aud, role) values
  ('00000000-0000-0000-0000-0000000000b0', '919123400201', 'authenticated', 'authenticated'),
  ('00000000-0000-0000-0000-0000000000b1', '919123400202', 'authenticated', 'authenticated'),
  ('00000000-0000-0000-0000-0000000000b2', '919123400203', 'authenticated', 'authenticated'),
  ('00000000-0000-0000-0000-0000000000b3', '919123400204', 'authenticated', 'authenticated'),
  ('00000000-0000-0000-0000-0000000000b4', '919123400205', 'authenticated', 'authenticated');
insert into public.pros (id, full_name, trades, status, level) values
  ('00000000-0000-0000-0000-0000000000b1', 'Material Pro', '{electrical}', 'active', 3);
insert into public.homes (id, owner_id, address_line, pincode) values
  ('20000000-0000-0000-0000-0000000000b0', '00000000-0000-0000-0000-0000000000b0', 'Flat 4, Procurement Test', '500001');
insert into public.cases (id, customer_id, home_id, trade, job_type, status, title, city_tier) values
  ('30000000-0000-0000-0000-0000000000b1', '00000000-0000-0000-0000-0000000000b0',
   '20000000-0000-0000-0000-0000000000b0', 'electrical', 'diagnose_and_fix', 'in_progress', 'Fan and switch', 1);
insert into public.jobs (id, case_id, pro_id, status) values
  ('40000000-0000-0000-0000-0000000000b1', '30000000-0000-0000-0000-0000000000b1',
   '00000000-0000-0000-0000-0000000000b1', 'started');
insert into public.shops (id, name, address, pincode, location, phone, abilities, status) values
  ('50000000-0000-0000-0000-0000000000b1', 'Proc Hardware', 'Main Road, Test Town', '500001',
   extensions.st_setsrid(extensions.st_makepoint(78.48, 17.38), 4326)::extensions.geography, '9123400203', '{parts}', 'active');
insert into public.shop_members (shop_id, user_id, role) values
  ('50000000-0000-0000-0000-0000000000b1', '00000000-0000-0000-0000-0000000000b2', 'owner');
-- a second shop (same owner) for the item a shop has declined: that shop is not offered it again
insert into public.shops (id, name, address, pincode, location, phone, abilities, status) values
  ('50000000-0000-0000-0000-0000000000b9', 'Proc Hardware Two', 'Side Road, Test Town', '500001',
   extensions.st_setsrid(extensions.st_makepoint(78.481, 17.381), 4326)::extensions.geography, '9123400209', '{parts}', 'active');
insert into public.shop_members (shop_id, user_id, role) values
  ('50000000-0000-0000-0000-0000000000b9', '00000000-0000-0000-0000-0000000000b2', 'owner');

create function pg_temp.act_as(who text, roles text default '') returns void language sql as $$
  select set_config('request.jwt.claims',
    format('{"sub":"00000000-0000-0000-0000-0000000000%s","role":"authenticated","app_metadata":{"roles":[%s]}}', who, roles), true);
$$;
create function pg_temp.pid(c text) returns uuid language sql security definer as $$
  select id from public.parts where code = c $$;
create function pg_temp.it(c text) returns uuid language sql security definer as $$
  select i.id from public.material_request_items i where i.part_id = pg_temp.pid(c) and i.status <> 'cancelled'
   order by i.created_at desc limit 1 $$;
create function pg_temp.st(c text) returns text language sql security definer as $$
  select i.status from public.material_request_items i where i.id = pg_temp.it(c) $$;
create function pg_temp.inv(c text) returns text language sql security definer as $$
  select stock_qty || '/' || reserved_qty from public.shop_inventory
   where part_id = pg_temp.pid(c)
     and shop_id = coalesce((select o.shop_id from public.material_request_items i join public.procurement_orders o on o.id = i.order_id
                              where i.id = pg_temp.it(c)), '50000000-0000-0000-0000-0000000000b1') $$;
create function pg_temp.req() returns uuid language sql security definer as $$
  select id from public.material_requests where case_id = '30000000-0000-0000-0000-0000000000b1' $$;
create function pg_temp.ord() returns text language sql security definer as $$
  select status from public.procurement_orders where request_id = pg_temp.req()
   order by (shop_id = '50000000-0000-0000-0000-0000000000b9') desc, created_at desc limit 1 $$;
create function pg_temp.dis(c text) returns uuid language sql security definer as $$
  select id from public.procurement_disputes where item_id = pg_temp.it(c) and status = 'open' limit 1 $$;
create function pg_temp.items(variadic q text[]) returns jsonb language sql security definer as $$
  select jsonb_agg(jsonb_build_object('part_id', pg_temp.pid(split_part(x, ':', 1)), 'qty', split_part(x, ':', 2)::numeric))
    from unnest(q) x $$;
create function pg_temp.f(c text, col text) returns text language plpgsql security definer as $$
declare r text;
begin
  execute format('select %I::text from public.material_request_items where id = $1', col) into r using pg_temp.it(c);
  return r;
end $$;

-- the shop's stock (set directly: slice 3 tests cover the functions)
insert into public.shop_inventory (shop_id, part_id, price_paise, stock_qty) values
  ('50000000-0000-0000-0000-0000000000b1', pg_temp.pid('el_p_fan_capacitor'), 6800, 10),
  ('50000000-0000-0000-0000-0000000000b1', pg_temp.pid('el_p_fan_regulator'), 20000, 2),
  ('50000000-0000-0000-0000-0000000000b9', pg_temp.pid('el_p_fan_regulator'), 20000, 2);

-- The price list is staff-only, so read the expected price now (as the table owner) for the check below.
create temp table expected_capacitor_price as
  select price_paise from public.part_rate_card where part_id = pg_temp.pid('el_p_fan_capacitor') and city_tier = 1;
grant select on expected_capacitor_price to authenticated;

set local role authenticated;

-- ask for materials
select pg_temp.act_as('b4');
select throws_ok($$select public.pro_request_materials('40000000-0000-0000-0000-0000000000b1', pg_temp.items('el_p_fan_capacitor:1'))$$,
  'P0001', 'not_found', 'Someone who is not on the booking cannot ask for materials');
select pg_temp.act_as('b1');
select throws_ok($$select public.pro_request_materials('40000000-0000-0000-0000-0000000000b1', '[]')$$,
  'P0001', 'invalid_items', 'An empty list is refused');
select throws_ok($$select public.pro_request_materials('40000000-0000-0000-0000-0000000000b1', pg_temp.items('el_p_fan_capacitor:0'))$$,
  'P0001', 'invalid_items', 'A zero quantity is refused');
select lives_ok($$select public.pro_request_materials('40000000-0000-0000-0000-0000000000b1',
  pg_temp.items('el_p_fan_capacitor:3', 'el_p_fan_regulator:1', 'el_p_switch_6a:2'))$$, 'The expert asks for three materials');
select is((select count(*)::int from public.material_request_items where request_id = pg_temp.req() and status = 'requested'), 3,
  'They wait on his list');
select is(pg_temp.f('el_p_fan_capacitor', 'est_unit_price_paise')::int,
  (select price_paise from expected_capacitor_price),
  'The estimate comes from the rate card');
select throws_ok($$select public.pro_request_materials('40000000-0000-0000-0000-0000000000b1', pg_temp.items('el_p_fan_capacitor:1'))$$,
  'P0001', 'invalid_items', 'The same part cannot be asked for twice');

-- choose a shop
select throws_ok($$select public.pro_choose_shop(pg_temp.req(), '50000000-0000-0000-0000-0000000000b1')$$,
  'P0001', 'out_of_stock', 'A shop that lacks one of the parts cannot be chosen for the whole list');
select is((select count(*)::int from public.material_request_items where request_id = pg_temp.req() and status = 'requested'), 3,
  'Nothing moved when it failed');
select lives_ok($$select public.pro_cancel_item(pg_temp.it('el_p_switch_6a'))$$, 'The expert drops the part the shop lacks');
select lives_ok($$select public.pro_choose_shop(pg_temp.req(), '50000000-0000-0000-0000-0000000000b1')$$, 'The rest go to the shop');
select is(pg_temp.st('el_p_fan_capacitor') || '/' || pg_temp.ord(), 'awaiting_shop/awaiting_shop', 'Item and order wait for the shop');

-- the shop reserves
select pg_temp.act_as('b4');
select throws_ok($$select public.shop_confirm_item(pg_temp.it('el_p_fan_capacitor'), 3)$$, 'P0001', 'not_found',
  'Only the shop''s own people can confirm');
select pg_temp.act_as('b2');
select throws_ok($$select public.shop_confirm_item(pg_temp.it('el_p_fan_capacitor'), 5)$$, 'P0001', 'invalid_qty',
  'A shop cannot confirm more than was asked for');
select lives_ok($$select public.shop_confirm_item(pg_temp.it('el_p_fan_capacitor'), 3)$$, 'The shop confirms 3 capacitors');
select is(pg_temp.inv('el_p_fan_capacitor'), '10.00/3.00', 'Three are set aside');
select lives_ok($$select public.shop_confirm_item(pg_temp.it('el_p_fan_regulator'), 1)$$, 'It confirms the regulator');
select is(pg_temp.ord(), 'confirmed', 'The order is confirmed');
select lives_ok($$select public.shop_decline_item(pg_temp.it('el_p_fan_regulator'))$$, 'The shop then declines the regulator');
select is(pg_temp.st('el_p_fan_regulator') || '/' || pg_temp.inv('el_p_fan_regulator'), 'requested/2.00/0.00',
  'It goes back to the expert and the stock is free again');
select pg_temp.act_as('b1');
select throws_ok($$select public.pro_choose_shop(pg_temp.req(), '50000000-0000-0000-0000-0000000000b1')$$, 'P0001', 'shop_not_eligible',
  'The shop that declined is not offered the item again');
select lives_ok($$select public.pro_choose_shop(pg_temp.req(), '50000000-0000-0000-0000-0000000000b9')$$, 'The expert sends it to another shop');
select pg_temp.act_as('b2');
select lives_ok($$select public.shop_confirm_item(pg_temp.it('el_p_fan_regulator'), 1)$$, 'The shop confirms it this time');
select lives_ok($$select public.shop_mark_ready(id) from public.procurement_orders where request_id = pg_temp.req() and status = 'confirmed'$$,
  'The shop marks the order ready');
select is(pg_temp.st('el_p_fan_capacitor') || '/' || pg_temp.ord(), 'ready/ready', 'Items and order are ready');

-- handover: both sides must count the same
select lives_ok($$select public.shop_hand_over(pg_temp.it('el_p_fan_capacitor'), 3)$$, 'The shop hands over 3');
select is(pg_temp.st('el_p_fan_capacitor'), 'ready', 'It is not issued until the expert counts too');
select pg_temp.act_as('b4');
select throws_ok($$select public.pro_receive_item(pg_temp.it('el_p_fan_capacitor'), 3)$$, 'P0001', 'not_found',
  'Only the expert on the order can receive');
select pg_temp.act_as('b1');
select lives_ok($$select public.pro_receive_item(pg_temp.it('el_p_fan_capacitor'), 3)$$, 'The expert counts 3');
select is(pg_temp.st('el_p_fan_capacitor') || '/' || pg_temp.f('el_p_fan_capacitor', 'qty_issued') || '/' || pg_temp.f('el_p_fan_capacitor', 'issue_price_paise'),
  'issued/3.00/6800', 'The same count issues it at the shop''s price');
select is(pg_temp.inv('el_p_fan_capacitor'), '7.00/0.00', 'Stock went down and the reservation is gone');
select throws_ok($$select public.pro_receive_item(pg_temp.it('el_p_fan_capacitor'), 3)$$, 'P0001', 'invalid_step',
  'It cannot be received twice');
select pg_temp.act_as('b2');
select lives_ok($$select public.shop_hand_over(pg_temp.it('el_p_fan_regulator'), 1)$$, 'The shop hands over the regulator');
select pg_temp.act_as('b1');
select throws_ok($$select public.pro_receive_item(pg_temp.it('el_p_fan_regulator'), 2)$$, 'P0001', 'invalid_qty',
  'The expert cannot receive more than was confirmed');
select lives_ok($$select public.pro_receive_item(pg_temp.it('el_p_fan_regulator'), 0.5)$$, 'He counts a different number');
select is(pg_temp.st('el_p_fan_regulator') || '/' || pg_temp.ord(), 'disputed/disputed', 'A different count is a dispute');
select is((select reason from public.procurement_disputes where item_id = pg_temp.it('el_p_fan_regulator')), 'count_mismatch',
  'It is recorded as a count mismatch');
select is(pg_temp.inv('el_p_fan_regulator'), '2.00/1.00', 'The shop''s stock stays reserved while it is open');

-- staff settle it
select pg_temp.act_as('b3', '"ops"');
select throws_ok($$select public.staff_resolve_dispute(pg_temp.dis('el_p_fan_regulator'), 'issue', 1)$$, 'P0001', 'invalid_step',
  'A resolution needs a note');
select lives_ok($$select public.staff_resolve_dispute(pg_temp.dis('el_p_fan_regulator'), 'issue', 1, 'Checked with both: 1 was handed over')$$,
  'Staff issue the agreed quantity');
select is(pg_temp.st('el_p_fan_regulator') || '/' || pg_temp.inv('el_p_fan_regulator'), 'issued/1.00/0.00', 'It is issued and stock moves');

-- use and return
select pg_temp.act_as('b1');
select lives_ok($$select public.pro_report_use(pg_temp.it('el_p_fan_regulator'), 1)$$, 'The regulator was used');
select is(pg_temp.st('el_p_fan_regulator'), 'consumed', 'Fully used means consumed');
select throws_ok($$select public.pro_return_items(pg_temp.it('el_p_fan_regulator'))$$, 'P0001', 'invalid_step',
  'Nothing is left to return of a consumed item');
select lives_ok($$select public.pro_report_use(pg_temp.it('el_p_fan_capacitor'), 1)$$, 'One capacitor was used');
select is(pg_temp.st('el_p_fan_capacitor'), 'partially_consumed', 'Some used means partially consumed');
select throws_ok($$select public.pro_report_use(pg_temp.it('el_p_fan_capacitor'), 1)$$, 'P0001', 'invalid_qty',
  'The used count can only go up');
select throws_ok($$select public.pro_report_use(pg_temp.it('el_p_fan_capacitor'), 4)$$, 'P0001', 'invalid_qty',
  'He cannot use more than he was given');
select lives_ok($$select public.pro_return_items(pg_temp.it('el_p_fan_capacitor'))$$, 'He returns the rest');
select is(pg_temp.f('el_p_fan_capacitor', 'qty_return_sent'), '2.00', 'The return is everything not used');

-- the customer sees only what was used
select pg_temp.act_as('b0');
select is((public.case_materials('30000000-0000-0000-0000-0000000000b1') ->> 'billable_paise')::int, 6800 + 20000,
  'The customer''s total is used quantity times issue price');
select is((public.case_materials('30000000-0000-0000-0000-0000000000b1') -> 'items' -> 0 ->> 'shop_phone'), null,
  'The shop''s phone is hidden from the customer');
select pg_temp.act_as('b4');
select throws_ok($$select public.case_materials('30000000-0000-0000-0000-0000000000b1')$$, 'P0001', 'not_found',
  'A stranger cannot read the booking''s materials');

-- a short or damaged return is a dispute
select pg_temp.act_as('b2');
select lives_ok($$select public.shop_receive_return(pg_temp.it('el_p_fan_capacitor'), 1)$$, 'The shop counts one back, not two');
select is(pg_temp.st('el_p_fan_capacitor'), 'disputed', 'A short return is a dispute');
select pg_temp.act_as('b3', '"ops"');
select lives_ok($$select public.staff_resolve_dispute(pg_temp.dis('el_p_fan_capacitor'), 'close_return', 1, 'One capacitor was lost on the way')$$,
  'Staff close it at the quantity that came back');
select is(pg_temp.st('el_p_fan_capacitor') || '/' || pg_temp.inv('el_p_fan_capacitor'), 'return_verified/8.00/0.00',
  'It is closed and the returned one is back in stock');

-- full return: stock is restored and the order closes
reset role;
insert into public.shop_inventory (shop_id, part_id, price_paise, stock_qty)
values ('50000000-0000-0000-0000-0000000000b1', pg_temp.pid('el_p_switch_6a'), 4500, 5);
set local role authenticated;
select pg_temp.act_as('b1');
select public.pro_request_materials('40000000-0000-0000-0000-0000000000b1', pg_temp.items('el_p_switch_6a:2'));
select public.pro_choose_shop(pg_temp.req(), '50000000-0000-0000-0000-0000000000b1');
select pg_temp.act_as('b2');
select public.shop_confirm_item(pg_temp.it('el_p_switch_6a'), 2);
select public.shop_mark_ready((select id from public.procurement_orders where request_id = pg_temp.req() and status = 'confirmed'));
select public.shop_hand_over(pg_temp.it('el_p_switch_6a'), 2);
select pg_temp.act_as('b1');
select public.pro_receive_item(pg_temp.it('el_p_switch_6a'), 2);
select public.pro_return_items(pg_temp.it('el_p_switch_6a'));
select pg_temp.act_as('b2');
select lives_ok($$select public.shop_receive_return(pg_temp.it('el_p_switch_6a'), 2)$$, 'A full return is accepted');
select is(pg_temp.st('el_p_switch_6a') || '/' || pg_temp.inv('el_p_switch_6a'), 'return_verified/5.00/0.00', 'It is verified and back in stock');
select pg_temp.act_as('b1');
select is((select count(*)::int from public.material_events where item_id = pg_temp.it('el_p_switch_6a')), 8,
  'Every step of the item is in its history');
select pg_temp.act_as('b2');
select is(jsonb_array_length(public.shop_orders('50000000-0000-0000-0000-0000000000b1', true)) || '/'
  || jsonb_array_length(public.shop_orders('50000000-0000-0000-0000-0000000000b1', false)), '0/2',
  'Both orders are finished and listed as such');

-- an item added after the customer approved needs approval, and a reservation that is never collected is released
reset role;
update public.material_requests set approved_at = now() where id = pg_temp.req();
insert into public.shop_inventory (shop_id, part_id, price_paise, stock_qty)
values ('50000000-0000-0000-0000-0000000000b1', pg_temp.pid('el_p_socket_6a'), 7000, 3);
set local role authenticated;
select pg_temp.act_as('b1');
select public.pro_request_materials('40000000-0000-0000-0000-0000000000b1', pg_temp.items('el_p_socket_6a:1'));
select is(pg_temp.f('el_p_socket_6a', 'extra'), 'true', 'An item added after approval is marked extra');
select public.pro_choose_shop(pg_temp.req(), '50000000-0000-0000-0000-0000000000b1');
select pg_temp.act_as('b2');
select throws_ok($$select public.shop_confirm_item(pg_temp.it('el_p_socket_6a'), 1)$$, 'P0001', 'approval_needed',
  'The shop cannot reserve an extra the customer has not approved');
reset role;
update public.material_request_items set approved_qty = 1, approved_unit_price_paise = 7000 where id = pg_temp.it('el_p_socket_6a');
set local role authenticated;
select pg_temp.act_as('b2');
select lives_ok($$select public.shop_confirm_item(pg_temp.it('el_p_socket_6a'), 1)$$, 'Once approved it can be reserved');
reset role;
update public.procurement_orders set reserve_until = now() - interval '1 minute' where id = (select order_id from public.material_request_items where id = pg_temp.it('el_p_socket_6a'));
set local role authenticated;
select pg_temp.act_as('b3', '"ops"');
select lives_ok($$select public.staff_release_expired_reservations()$$, 'Staff release expired reservations');
select is(pg_temp.st('el_p_socket_6a') || '/' || pg_temp.inv('el_p_socket_6a'), 'requested/3.00/0.00',
  'The item goes back to the expert and the stock is free');
select pg_temp.act_as('b4');
select throws_ok($$select public.staff_disputes()$$, 'P0001', 'not_found', 'Only staff see disputes');

select * from finish();
rollback;
