-- Proves the shop's side of the catalogue (price, stock, history, custom materials with staff review)
-- and nearest-shop discovery.
-- Run with: npx supabase test db
begin;
create extension if not exists pgtap with schema extensions;
select plan(49);

insert into auth.users (id, phone, aud, role) values
  ('00000000-0000-0000-0000-0000000000a1', '919123400101', 'authenticated', 'authenticated'),
  ('00000000-0000-0000-0000-0000000000a2', '919123400102', 'authenticated', 'authenticated'),
  ('00000000-0000-0000-0000-0000000000a3', '919123400103', 'authenticated', 'authenticated'),
  ('00000000-0000-0000-0000-0000000000a4', '919123400104', 'authenticated', 'authenticated'),
  ('00000000-0000-0000-0000-0000000000a5', '919123400105', 'authenticated', 'authenticated');
insert into public.pros (id, full_name, trades, status, level) values
  ('00000000-0000-0000-0000-0000000000a3', 'Test Pro', '{electrical,appliances}', 'active', 3);

create function pg_temp.act_as(who text, roles text default '') returns void language sql as $$
  select set_config('request.jwt.claims',
    format('{"sub":"00000000-0000-0000-0000-0000000000%s","role":"authenticated","app_metadata":{"roles":[%s]}}', who, roles), true);
$$;
create function pg_temp.shop(n text, lat numeric, lng numeric, radius int, pins jsonb default '[]') returns jsonb language sql as $$
  select jsonb_build_object('name', n, 'phone', '9123400111', 'address', 'Main Road, Test Town',
    'pincode', '500001', 'lat', lat, 'lng', lng, 'abilities', jsonb_build_array('parts'),
    'owner_name', 'Asha Rao', 'service_radius_m', radius, 'pincodes', pins)
$$;
create function pg_temp.sid(n text) returns uuid language sql security definer as $$
  select id from public.shops where name = n $$;
create function pg_temp.pid(c text) returns uuid language sql security definer as $$
  select id from public.parts where code = c $$;
create function pg_temp.inv(n text, c text) returns public.shop_inventory language sql security definer as $$
  select i.* from public.shop_inventory i where i.shop_id = pg_temp.sid(n) and i.part_id = pg_temp.pid(c) $$;
create function pg_temp.prop(n text) returns uuid language sql security definer as $$
  select id from public.parts where name_en = n $$;
create function pg_temp.items(variadic q text[]) returns jsonb language sql security definer as $$
  select jsonb_agg(jsonb_build_object('part_id', pg_temp.pid(split_part(x, ':', 1)), 'qty', split_part(x, ':', 2)::numeric))
    from unnest(q) x $$;
create function pg_temp.names(r jsonb) returns text language sql as $$
  select coalesce(string_agg(e ->> 'name', ',' order by o), '') from jsonb_array_elements(r) with ordinality t(e, o) $$;

set local role authenticated;
select pg_temp.act_as('a1');
select public.shop_register(pg_temp.shop('Shop A', 17.38, 78.48, 6000));
select pg_temp.act_as('a2');
select public.shop_register(pg_temp.shop('Shop B', 17.38, 78.48, 6000));
select public.shop_register(pg_temp.shop('Shop C', 17.50, 78.48, 5000, '["500009"]'));

select pg_temp.act_as('a1');
select throws_ok($$select public.shop_set_stock(pg_temp.sid('Shop A'), pg_temp.pid('el_p_fan_capacitor'), 6500, 10)$$,
  'P0001', 'invalid_step', 'A shop that is not active yet cannot stock anything');

reset role;
update public.shops set status = 'active' where name in ('Shop A', 'Shop B', 'Shop C');
update public.shops set appliances = '{fridge}' where name = 'Shop A';
set local role authenticated;
select pg_temp.act_as('a1');

-- price and stock
select lives_ok($$select public.shop_set_stock(pg_temp.sid('Shop A'), pg_temp.pid('el_p_fan_capacitor'), 6500, 10, true, 'Havells')$$,
  'An owner stocks a catalogue part with a price');
select is((select price_paise || '/' || stock_qty || '/' || brand from pg_temp.inv('Shop A', 'el_p_fan_capacitor')), '6500/10.00/Havells',
  'Price, stock and brand are saved');
select is((select count(*)::int from public.material_price_history h where h.inventory_id = (pg_temp.inv('Shop A', 'el_p_fan_capacitor')).id), 1,
  'The first price is in the history');
select lives_ok($$select public.shop_set_stock(pg_temp.sid('Shop A'), pg_temp.pid('el_p_fan_capacitor'), 6800, 15, true, 'Havells')$$,
  'Price and stock can be changed');
select is((select count(*)::int from public.material_price_history h where h.inventory_id = (pg_temp.inv('Shop A', 'el_p_fan_capacitor')).id), 2,
  'A price change adds a history row');
select is((public.shop_stock_history(pg_temp.sid('Shop A'), pg_temp.pid('el_p_fan_capacitor')) -> 'moves' -> 0 ->> 'kind'), 'stock_in',
  'Adding stock is logged as stock_in');
select throws_ok($$select public.shop_set_stock(pg_temp.sid('Shop A'), pg_temp.pid('el_p_fan_capacitor'), 0, 5)$$,
  'P0001', 'invalid_price', 'A zero price is refused');
select throws_ok($$select public.shop_set_stock(pg_temp.sid('Shop A'), pg_temp.pid('el_p_fan_capacitor'), 6800, -1)$$,
  'P0001', 'invalid_stock', 'Negative stock is refused');
select throws_ok($$select public.shop_set_stock(pg_temp.sid('Shop A'), gen_random_uuid(), 6800, 1)$$,
  'P0001', 'invalid_part', 'An unknown part is refused');
select pg_temp.act_as('a3');
select throws_ok($$select public.shop_set_stock(pg_temp.sid('Shop A'), pg_temp.pid('el_p_fan_capacitor'), 1, 1)$$,
  'P0001', 'not_found', 'Someone who is not a member cannot change the stock');
select throws_ok($$select public.shop_catalogue(pg_temp.sid('Shop A'))$$, 'P0001', 'not_found',
  'Someone who is not a member cannot read the shop''s catalogue view');
select pg_temp.act_as('a1');
select is((public.shop_catalogue(pg_temp.sid('Shop A'), 'capacitor') -> 0 ->> 'price_paise')::int, 6800,
  'The catalogue shows this shop''s own price');
select is((public.shop_catalogue(pg_temp.sid('Shop A')) -> 0 ->> 'code'), 'el_p_fan_capacitor', 'Stocked parts come first');

-- reserved stock is protected
reset role;
update public.shop_inventory set reserved_qty = 3 where shop_id = pg_temp.sid('Shop A');
set local role authenticated;
select pg_temp.act_as('a1');
select throws_ok($$select public.shop_set_stock(pg_temp.sid('Shop A'), pg_temp.pid('el_p_fan_capacitor'), 6800, 2)$$,
  'P0001', 'invalid_stock', 'Stock cannot drop below what is reserved');
select throws_ok($$select public.shop_remove_stock(pg_temp.sid('Shop A'), pg_temp.pid('el_p_fan_capacitor'))$$,
  'P0001', 'invalid_step', 'A part with reserved stock cannot be removed');
reset role;
update public.shop_inventory set reserved_qty = 0 where shop_id = pg_temp.sid('Shop A');
set local role authenticated;
select pg_temp.act_as('a1');
select lives_ok($$select public.shop_remove_stock(pg_temp.sid('Shop A'), pg_temp.pid('el_p_fan_capacitor'))$$, 'A free part can be removed');
select is((public.shop_catalogue(pg_temp.sid('Shop A'), 'capacitor') -> 0 ->> 'stocked')::boolean, false, 'It is no longer shown as stocked');
select lives_ok($$select public.shop_set_stock(pg_temp.sid('Shop A'), pg_temp.pid('el_p_fan_capacitor'), 6800, 12)$$, 'Stocking it again brings it back');
select is((select count(*)::int from public.shop_inventory where shop_id = pg_temp.sid('Shop A')), 1, 'It is the same row, history kept');

-- custom materials
select lives_ok($$select public.shop_propose_part(pg_temp.sid('Shop A'), 'Fan blade guard', 'electrical', 'piece')$$,
  'A shop proposes a material the catalogue lacks');
select is((public.shop_my_proposals(pg_temp.sid('Shop A')) -> 0 ->> 'status'), 'pending_review', 'It waits for review');
select throws_ok($$select public.shop_propose_part(pg_temp.sid('Shop A'), 'fan blade GUARD', 'electrical')$$,
  'P0001', 'part_exists', 'The same name cannot be proposed twice');
select throws_ok($$select public.shop_set_stock(pg_temp.sid('Shop A'), pg_temp.prop('Fan blade guard'), 100, 1)$$,
  'P0001', 'invalid_part', 'A part under review cannot be stocked yet');

select pg_temp.act_as('a3');
select throws_ok($$select public.staff_material_proposals()$$, 'P0001', 'not_found', 'Only staff see the review queue');
select pg_temp.act_as('a4', '"ops"');
select is((public.staff_material_proposals() -> 0 ->> 'shop_name'), 'Shop A', 'Staff see which shop proposed it');
select throws_ok($$select public.staff_decide_part(pg_temp.prop('Fan blade guard'), 'reject')$$,
  'P0001', 'invalid_step', 'A rejection needs a note');
select lives_ok($$select public.staff_decide_part(pg_temp.prop('Fan blade guard'), 'approve', null, null, 'पंखे की जाली')$$,
  'Staff approve it with a Hindi name');
select pg_temp.act_as('a1');
select lives_ok($$select public.shop_set_stock(pg_temp.sid('Shop A'), pg_temp.prop('Fan blade guard'), 100, 1)$$,
  'Once approved the shop can stock it');

select lives_ok($$select public.shop_propose_part(pg_temp.sid('Shop A'), 'Cap for fan', 'electrical')$$, 'A second proposal');
select pg_temp.act_as('a4', '"ops"');
select lives_ok($$select public.staff_decide_part(pg_temp.prop('Cap for fan'), 'merge', pg_temp.pid('el_p_fan_capacitor'))$$,
  'Staff merge it into an existing part');
select is((select status from public.parts where name_en = 'Cap for fan'), 'merged', 'It is marked merged');

reset role;
insert into public.parts (code, trade, name_en, name_hi, status, is_active, proposed_by_shop)
select 'shop_x' || g, 'electrical', 'Pending ' || g, 'Pending ' || g, 'pending_review', false, pg_temp.sid('Shop A')
  from generate_series(1, 20) g;
set local role authenticated;
select pg_temp.act_as('a1');
select throws_ok($$select public.shop_propose_part(pg_temp.sid('Shop A'), 'One too many', 'electrical')$$,
  'P0001', 'too_many_proposals', 'A shop cannot have more than 20 proposals waiting');

-- discovery: Shop A and B at the job, C about 13 km away (radius 5 km, pincode 500009 listed)
select pg_temp.act_as('a1');
select public.shop_set_stock(pg_temp.sid('Shop A'), pg_temp.pid('el_p_fan_regulator'), 20000, 1);
select pg_temp.act_as('a2');
select public.shop_set_stock(pg_temp.sid('Shop B'), pg_temp.pid('el_p_fan_capacitor'), 6000, 5);
select public.shop_set_stock(pg_temp.sid('Shop B'), pg_temp.pid('el_p_fan_regulator'), 21000, 5);
select public.shop_set_stock(pg_temp.sid('Shop C'), pg_temp.pid('el_p_fan_capacitor'), 5500, 5);
reset role;
insert into public.shop_hours (shop_id, weekday, opens, closes)
select pg_temp.sid('Shop A'), d, '00:00', '23:59:59' from generate_series(0, 6) d;
insert into public.shop_hours (shop_id, weekday, opens, closes)
select pg_temp.sid('Shop B'), d, '00:00', '00:01' from generate_series(0, 6) d;
set local role authenticated;

select pg_temp.act_as('a5');
select throws_ok($$select public.shops_for_materials(17.38, 78.48, pg_temp.items('el_p_fan_capacitor:1'))$$,
  'P0001', 'not_found', 'Only an expert or staff can look for shops');
select pg_temp.act_as('a3');
select throws_ok($$select public.shops_for_materials(17.38, 78.48, '[]')$$, 'P0001', 'invalid_items', 'An empty list is refused');
select throws_ok($$select public.shops_for_materials(95, 78.48, pg_temp.items('el_p_fan_capacitor:1'))$$,
  'P0001', 'invalid_location', 'A bad location is refused');
select throws_ok($$select public.shops_for_materials(17.38, 78.48, '[{"part_id": "x", "qty": 1}]')$$,
  'P0001', 'invalid_items', 'A bad part id is refused');

select is(pg_temp.names(public.shops_for_materials(17.38, 78.48, pg_temp.items('el_p_fan_capacitor:2'))), 'Shop A',
  'Open shops near the job that stock the part are listed; the closed one and the one out of its radius are not');
select is(pg_temp.names(public.shops_for_materials(17.38, 78.48, pg_temp.items('el_p_fan_capacitor:2'), null, 'nearest', 10, true)), 'Shop A,Shop B',
  'Asking for closed shops too lists them after the open ones');
select is(pg_temp.names(public.shops_for_materials(17.38, 78.48, pg_temp.items('el_p_fan_capacitor:2'), '500009')), 'Shop A,Shop C',
  'A shop whose pincode list has the job''s pincode is included');
select is((public.shops_for_materials(17.38, 78.48, pg_temp.items('el_p_fan_capacitor:2')) -> 0 ->> 'total_paise')::int, 13600,
  'The total is the shop''s own price times the quantity');
select is((public.shops_for_materials(17.38, 78.48, pg_temp.items('el_p_fan_capacitor:2')) -> 0 ->> 'open_now')::boolean, true,
  'A shop that is open all day is open now');
select is((public.shops_for_materials(17.38, 78.48, pg_temp.items('el_p_fan_capacitor:2'), null, 'nearest', 10, true) -> 1 ->> 'open_now')::boolean, false,
  'A shop whose hours have passed is closed');
select is(pg_temp.names(public.shops_for_materials(17.38, 78.48, pg_temp.items('el_p_fan_capacitor:1', 'el_p_fan_regulator:2'), null, 'nearest', 10, true)),
  'Shop A,Shop B',
  'A closed shop comes after the open ones, even if it covers everything');
select is((public.shops_for_materials(17.38, 78.48, pg_temp.items('el_p_fan_capacitor:1', 'el_p_fan_regulator:2')) -> 0 ->> 'all_covered')::boolean, false,
  'A shop short of stock is listed but not marked as covering everything');
select is(pg_temp.names(public.shops_for_materials(17.38, 78.48, pg_temp.items('el_p_switch_6a:1'))), '',
  'Shops that stock none of the parts are not listed');
-- cheapest first
reset role;
update public.shop_inventory set price_paise = 5000
 where shop_id = pg_temp.sid('Shop B') and part_id = pg_temp.pid('el_p_fan_capacitor');
-- both shops open, so that the order depends on distance or price only
update public.shops set location = extensions.st_setsrid(extensions.st_makepoint(78.4812, 17.3812), 4326)::extensions.geography
 where id = pg_temp.sid('Shop B');
delete from public.shop_hours where shop_id = pg_temp.sid('Shop B');
insert into public.shop_hours (shop_id, weekday, opens, closes)
select pg_temp.sid('Shop B'), d, '00:00', '23:59:59' from generate_series(0, 6) d;
set local role authenticated;
select pg_temp.act_as('a3');
select is(pg_temp.names(public.shops_for_materials(17.38, 78.48, pg_temp.items('el_p_fan_capacitor:1'))), 'Shop A,Shop B',
  'By default the nearest shop comes first');
select is(pg_temp.names(public.shops_for_materials(17.38, 78.48, pg_temp.items('el_p_fan_capacitor:1'), null, 'cheapest')), 'Shop B,Shop A',
  'Cheapest first puts the lower total first');
select throws_ok($$select public.shops_for_materials(17.38, 78.48, pg_temp.items('el_p_fan_capacitor:1'), null, 'dearest')$$,
  'P0001', 'invalid_items', 'An unknown sort is refused');

select * from finish();
rollback;
