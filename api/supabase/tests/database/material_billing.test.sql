-- Proves slice 5: the quote fixes quantities and prices of materials, extras and price rises need the customer,
-- only used materials are billed (price locked when the shop was chosen), the shop's share lands in its ledger,
-- and settlements record transfers made outside Fixzeo without moving money.
-- Run with: npx supabase test db
begin;
create extension if not exists pgtap with schema extensions;
select plan(66);

insert into auth.users (id, phone, aud, role) values
  ('00000000-0000-0000-0000-0000000000c0', '919123400301', 'authenticated', 'authenticated'),
  ('00000000-0000-0000-0000-0000000000c1', '919123400302', 'authenticated', 'authenticated'),
  ('00000000-0000-0000-0000-0000000000c2', '919123400303', 'authenticated', 'authenticated'),
  ('00000000-0000-0000-0000-0000000000c3', '919123400304', 'authenticated', 'authenticated'),
  ('00000000-0000-0000-0000-0000000000c4', '919123400305', 'authenticated', 'authenticated');
insert into public.pros (id, full_name, trades, status, level) values
  ('00000000-0000-0000-0000-0000000000c1', 'Billing Pro', '{electrical}', 'active', 3);
insert into public.homes (id, owner_id, address_line, pincode) values
  ('20000000-0000-0000-0000-0000000000c0', '00000000-0000-0000-0000-0000000000c0', 'Flat 9, Billing Test', '500001');
insert into public.cases (id, customer_id, home_id, trade, job_type, status, title, city_tier, estimate_paise, quote_total_paise, parts_total_paise) values
  ('30000000-0000-0000-0000-0000000000c1', '00000000-0000-0000-0000-0000000000c0', '20000000-0000-0000-0000-0000000000c0',
   'electrical', 'diagnose_and_fix', 'quoted', 'Fan repair', 1, 9900, 50000, 0),
  ('30000000-0000-0000-0000-0000000000c2', '00000000-0000-0000-0000-0000000000c0', '20000000-0000-0000-0000-0000000000c0',
   'electrical', 'diagnose_and_fix', 'quoted', 'Declined repair', 1, 9900, 30000, 0);
insert into public.jobs (id, case_id, pro_id, status) values
  ('40000000-0000-0000-0000-0000000000c1', '30000000-0000-0000-0000-0000000000c1', '00000000-0000-0000-0000-0000000000c1', 'started'),
  ('40000000-0000-0000-0000-0000000000c2', '30000000-0000-0000-0000-0000000000c2', '00000000-0000-0000-0000-0000000000c1', 'started');
insert into public.shops (id, name, address, pincode, location, phone, abilities, status) values
  ('50000000-0000-0000-0000-0000000000c1', 'Billing Hardware', 'Main Road, Test Town', '500001',
   extensions.st_setsrid(extensions.st_makepoint(78.48, 17.38), 4326)::extensions.geography, '9123400303', '{parts}', 'active');
insert into public.shop_members (shop_id, user_id, role) values
  ('50000000-0000-0000-0000-0000000000c1', '00000000-0000-0000-0000-0000000000c2', 'owner');

create function pg_temp.act_as(who text, roles text default '') returns void language sql as $$
  select set_config('request.jwt.claims',
    format('{"sub":"00000000-0000-0000-0000-0000000000%s","role":"authenticated","app_metadata":{"roles":[%s]}}', who, roles), true);
$$;
create function pg_temp.q(s text) returns text language plpgsql security definer as $$
declare r text;
begin execute s into r; return r; end $$;
create function pg_temp.pid(c text) returns uuid language sql security definer as $$ select id from public.parts where code = c $$;
create function pg_temp.it(c text) returns uuid language sql security definer as $$
  select i.id from public.material_request_items i join public.material_requests r on r.id = i.request_id
   where i.part_id = pg_temp.pid(c) and r.case_id = '30000000-0000-0000-0000-0000000000c1' order by i.created_at desc limit 1 $$;
create function pg_temp.f(c text, col text) returns text language plpgsql security definer as $$
declare r text;
begin
  execute format('select %I::text from public.material_request_items where id = $1', col) into r using pg_temp.it(c);
  return r;
end $$;
create function pg_temp.ordid() returns uuid language sql security definer as $$
  select o.id from public.procurement_orders o join public.material_requests r on r.id = o.request_id
   where r.case_id = '30000000-0000-0000-0000-0000000000c1' $$;
create function pg_temp.items(variadic q text[]) returns jsonb language sql security definer as $$
  select jsonb_agg(jsonb_build_object('part_id', pg_temp.pid(split_part(x, ':', 1)), 'qty', split_part(x, ':', 2)::numeric))
    from unnest(q) x $$;
create function pg_temp.rate(c text) returns integer language sql security definer as $$
  select price_paise from public.part_rate_card where part_id = pg_temp.pid(c) and city_tier = 1 $$;

-- a 5% commission so the ledger has both kinds of rows
update private.settings set value = '500' where key = 'shop_commission_bps';
insert into public.shop_inventory (shop_id, part_id, price_paise, stock_qty) values
  ('50000000-0000-0000-0000-0000000000c1', pg_temp.pid('el_p_fan_capacitor'), pg_temp.rate('el_p_fan_capacitor') * 2, 10),
  ('50000000-0000-0000-0000-0000000000c1', pg_temp.pid('el_p_fan_regulator'), pg_temp.rate('el_p_fan_regulator'), 5);

set local role authenticated;

-- ---------------------------------------------------------------- the quote fixes prices
select pg_temp.act_as('c1');
select lives_ok($$select public.pro_request_materials('40000000-0000-0000-0000-0000000000c1',
  pg_temp.items('el_p_fan_capacitor:3', 'el_p_fan_regulator:1'))$$, 'The expert lists the materials for the quote');
select is(pg_temp.q($$select approved_at::text from public.material_requests where case_id = '30000000-0000-0000-0000-0000000000c1'$$), null,
  'Nothing is approved yet');
select pg_temp.act_as('c4');
select throws_ok($$select public.respond_quote('30000000-0000-0000-0000-0000000000c1', true)$$, 'P0001', 'not_found',
  'Someone else cannot approve the quote');
select pg_temp.act_as('c0');
select lives_ok($$select public.respond_quote('30000000-0000-0000-0000-0000000000c1', true)$$, 'The customer approves the quote');
select isnt(pg_temp.q($$select approved_at::text from public.material_requests where case_id = '30000000-0000-0000-0000-0000000000c1'$$), null,
  'The list is now approved');
select is(pg_temp.f('el_p_fan_capacitor', 'approved_qty'), '3.00', 'The approved quantity is fixed');
select is(pg_temp.f('el_p_fan_capacitor', 'approved_unit_price_paise')::int, pg_temp.rate('el_p_fan_capacitor'),
  'and so is the estimated price');

-- ---------------------------------------------------------------- price rise needs approval again
select pg_temp.act_as('c1');
select lives_ok($$select public.pro_choose_shop((select id from public.material_requests
  where case_id = '30000000-0000-0000-0000-0000000000c1'), '50000000-0000-0000-0000-0000000000c1')$$,
  'The expert chooses the shop');
select is(pg_temp.f('el_p_fan_regulator', 'approved_qty'), '1.00', 'A price within the tolerance keeps its approval');
select is(pg_temp.f('el_p_fan_capacitor', 'approved_qty'), null, 'A price far above the approved one needs approval again');
select is(pg_temp.f('el_p_fan_capacitor', 'est_unit_price_paise')::int, pg_temp.rate('el_p_fan_capacitor') * 2,
  'and the shop''s price is shown');
select pg_temp.act_as('c0');
select is((select count(*)::int from jsonb_array_elements(public.case_materials('30000000-0000-0000-0000-0000000000c1') -> 'items') e
            where (e ->> 'approval_needed')::boolean), 1, 'The customer sees one item waiting for him');
select pg_temp.act_as('c2');
select throws_ok($$select public.shop_confirm_item(pg_temp.it('el_p_fan_capacitor'), 3)$$, 'P0001', 'approval_needed',
  'The shop cannot reserve it until the customer approves');
select pg_temp.act_as('c4');
select throws_ok($$select public.customer_decide_material(pg_temp.it('el_p_fan_capacitor'), true)$$, 'P0001', 'not_found',
  'Someone else cannot decide for the customer');
select pg_temp.act_as('c1');
select throws_ok($$select public.customer_decide_material(pg_temp.it('el_p_fan_capacitor'), true)$$, 'P0001', 'not_found',
  'The expert cannot approve for the customer');
select pg_temp.act_as('c0');
select throws_ok($$select public.customer_decide_material(pg_temp.it('el_p_fan_regulator'), true)$$, 'P0001', 'invalid_step',
  'An item that needs no approval cannot be decided');
select lives_ok($$select public.customer_decide_material(pg_temp.it('el_p_fan_capacitor'), true)$$, 'The customer approves the new price');
select is(pg_temp.f('el_p_fan_capacitor', 'approved_unit_price_paise')::int, pg_temp.rate('el_p_fan_capacitor') * 2,
  'The new price is what he approved');
select throws_ok($$select public.customer_decide_material(pg_temp.it('el_p_fan_capacitor'), true)$$, 'P0001', 'invalid_step',
  'It cannot be decided twice');

-- ---------------------------------------------------------------- supply, price locked
select pg_temp.act_as('c2');
select lives_ok($$select public.shop_confirm_item(pg_temp.it('el_p_fan_capacitor'), 3)$$, 'The shop reserves the capacitors');
select lives_ok($$select public.shop_confirm_item(pg_temp.it('el_p_fan_regulator'), 1)$$, 'and the regulator');
select lives_ok($$select public.shop_mark_ready(pg_temp.ordid())$$, 'The order is ready');
reset role;
update public.shop_inventory set price_paise = price_paise + 5000
 where shop_id = '50000000-0000-0000-0000-0000000000c1' and part_id = pg_temp.pid('el_p_fan_capacitor');
set local role authenticated;
select pg_temp.act_as('c2');
select lives_ok($$select public.shop_hand_over(pg_temp.it('el_p_fan_capacitor'), 3)$$, 'The shop hands over 3 capacitors');
select lives_ok($$select public.shop_hand_over(pg_temp.it('el_p_fan_regulator'), 1)$$, 'and the regulator');
select pg_temp.act_as('c1');
select lives_ok($$select public.pro_receive_item(pg_temp.it('el_p_fan_capacitor'), 3)$$, 'The expert counts 3');
select lives_ok($$select public.pro_receive_item(pg_temp.it('el_p_fan_regulator'), 1)$$, 'and 1');
select is(pg_temp.f('el_p_fan_capacitor', 'issue_price_paise')::int, pg_temp.rate('el_p_fan_capacitor') * 2,
  'A price the shop raised after the order does not reach the customer');

-- ---------------------------------------------------------------- an extra after the quote
select lives_ok($$select public.pro_request_materials('40000000-0000-0000-0000-0000000000c1', pg_temp.items('el_p_switch_6a:1'))$$,
  'The expert needs one more part');
select is(pg_temp.f('el_p_switch_6a', 'extra'), 'true', 'It is an extra: added after the quote was approved');
select pg_temp.act_as('c0');
select lives_ok($$select public.customer_decide_material(pg_temp.it('el_p_switch_6a'), false)$$, 'The customer declines it');
select is(pg_temp.f('el_p_switch_6a', 'status'), 'cancelled', 'It is cancelled');

-- ---------------------------------------------------------------- billing waits for every material
select pg_temp.act_as('c1');
select lives_ok($$select public.pro_report_use(pg_temp.it('el_p_fan_capacitor'), 2)$$, 'The expert used 2 of 3 capacitors');
select lives_ok($$select public.pro_report_use(pg_temp.it('el_p_fan_regulator'), 1)$$, 'and the regulator');
select throws_ok($$select public.collect_cash('40000000-0000-0000-0000-0000000000c1')$$, 'P0001', 'materials_open',
  'He cannot bill while a capacitor is still with him');
select lives_ok($$select public.pro_return_items(pg_temp.it('el_p_fan_capacitor'))$$, 'He sends the spare one back');
select throws_ok($$select public.collect_cash('40000000-0000-0000-0000-0000000000c1')$$, 'P0001', 'materials_open',
  'and still cannot bill until the shop has it');
select pg_temp.act_as('c2');
select lives_ok($$select public.shop_receive_return(pg_temp.it('el_p_fan_capacitor'), 1, true)$$, 'The shop takes it back');
select is(pg_temp.f('el_p_fan_capacitor', 'status'), 'return_verified', 'The item is closed');

-- ---------------------------------------------------------------- the bill
select pg_temp.act_as('c4');
select throws_ok($$select public.collect_cash('40000000-0000-0000-0000-0000000000c1')$$, 'P0001', 'not_found',
  'Only the expert on the job can bill it');
select pg_temp.act_as('c1');
select lives_ok($$select public.collect_cash('40000000-0000-0000-0000-0000000000c1')$$, 'The expert bills the job');
select is(pg_temp.q($$select materials_paise::text from public.job_payments where case_id = '30000000-0000-0000-0000-0000000000c1'$$)::int,
  2 * pg_temp.rate('el_p_fan_capacitor') * 2 + pg_temp.rate('el_p_fan_regulator'),
  'Only the 2 capacitors and the regulator that were used are billed, at the locked price');
select is(pg_temp.q($$select total_paise::text from public.job_payments where case_id = '30000000-0000-0000-0000-0000000000c1'$$)::int,
  50000 + 2 * pg_temp.rate('el_p_fan_capacitor') * 2 + pg_temp.rate('el_p_fan_regulator'), 'The total adds them to the quote');
select is(pg_temp.q($$select pro_paise::text from public.job_payments where case_id = '30000000-0000-0000-0000-0000000000c1'$$),
  pg_temp.q($$select private.pro_share_of_labour(50000)::text$$), 'The expert''s share does not include the shop''s materials');
select is(pg_temp.q($$select (pro_paise + fixzeo_paise)::text from public.job_payments where case_id = '30000000-0000-0000-0000-0000000000c1'$$),
  pg_temp.q($$select total_paise::text from public.job_payments where case_id = '30000000-0000-0000-0000-0000000000c1'$$),
  'Fixzeo''s side holds the rest, so a cash job''s cash to hand over includes the materials');
select is(pg_temp.q($$select count(*)::text from public.shop_ledger where kind = 'sale'$$), '2', 'The shop has a sale row per item used');
select is(pg_temp.q($$select count(*)::text from public.shop_ledger where kind = 'commission'$$), '2', 'and a commission row for each');
select lives_ok($$select public.collect_cash('40000000-0000-0000-0000-0000000000c1')$$, 'Billing twice is safe');
select is(pg_temp.q($$select count(*)::text from public.shop_ledger$$), '4', 'It does not write the ledger twice');
select throws_ok($$select public.pro_request_materials('40000000-0000-0000-0000-0000000000c1', pg_temp.items('el_p_socket_6a:1'))$$,
  'P0001', 'invalid_step', 'No materials can be added to a billed job');

-- ---------------------------------------------------------------- a declined quote
select lives_ok($$select public.pro_request_materials('40000000-0000-0000-0000-0000000000c2', pg_temp.items('el_p_switch_6a:1'))$$,
  'Materials are listed on another quote');
select pg_temp.act_as('c0');
select lives_ok($$select public.respond_quote('30000000-0000-0000-0000-0000000000c2', false)$$, 'The customer declines that quote');
select is(pg_temp.q($$select i.status from public.material_request_items i join public.material_requests r on r.id = i.request_id
  where r.case_id = '30000000-0000-0000-0000-0000000000c2'$$), 'cancelled', 'Its materials are dropped');

-- ---------------------------------------------------------------- ledger and settlements
create function pg_temp.owed() returns text language sql security definer as $$
  select sum(amount_paise)::text from public.shop_ledger $$;
select pg_temp.act_as('c4');
select throws_ok($$select public.shop_ledger_summary('50000000-0000-0000-0000-0000000000c1')$$, 'P0001', 'not_found',
  'A stranger cannot see a shop''s ledger');
select pg_temp.act_as('c2');
select is(public.shop_ledger_summary('50000000-0000-0000-0000-0000000000c1') ->> 'unsettled_paise', pg_temp.owed(),
  'The owner sees what Fixzeo owes the shop, net of commission');
select is(public.shop_ledger_summary('50000000-0000-0000-0000-0000000000c1') ->> 'frequency', 'unset',
  'The payout frequency is still undecided');
select throws_ok($$select public.staff_create_settlement('50000000-0000-0000-0000-0000000000c1')$$, 'P0001', 'not_found',
  'A shop cannot create its own settlement');
select pg_temp.act_as('c3', '"ops"');
select is(jsonb_array_length(public.staff_shop_balances() -> 'shops'), 1, 'Staff see the shop that is owed money');
select lives_ok($$select public.staff_create_settlement('50000000-0000-0000-0000-0000000000c1')$$, 'Staff create a settlement');
select throws_ok($$select public.staff_create_settlement('50000000-0000-0000-0000-0000000000c1')$$, 'P0001', 'invalid_step',
  'Only one can be open at a time');
select throws_ok($$select public.staff_update_settlement((select id from public.shop_settlements), 'paid')$$, 'P0001', 'invalid_step',
  'Marking it paid needs the reference of the transfer');
select lives_ok($$select public.staff_update_settlement((select id from public.shop_settlements), 'cancelled')$$, 'A settlement can be cancelled');
select is(public.shop_ledger_summary('50000000-0000-0000-0000-0000000000c1') ->> 'unsettled_paise', pg_temp.owed(),
  'and its rows are owed again');
select lives_ok($$select public.staff_create_settlement('50000000-0000-0000-0000-0000000000c1')$$, 'A new one is created');
select lives_ok($$select public.staff_update_settlement((select id from public.shop_settlements where status = 'pending'), 'paid', 'UTR-123456')$$,
  'Staff record the transfer made outside Fixzeo');
select is(public.shop_ledger_summary('50000000-0000-0000-0000-0000000000c1') ->> 'unsettled_paise', '0', 'Nothing is owed any more');
select is(public.shop_ledger_summary('50000000-0000-0000-0000-0000000000c1') ->> 'settled_paise', pg_temp.owed(), 'and it shows as settled');

select * from finish();
rollback;
