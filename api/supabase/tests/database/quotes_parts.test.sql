-- Proves parts on quotes, advice-only visits and survey-first jobs. Run with: npx supabase test db
-- Electrical cases in the pilot zone (tier 2): fan capacitor Rs 60, MCB 16A Rs 220, short circuit repair Rs 229,
-- full house rewiring Rs 2,999 (survey first).
begin;
create extension if not exists pgtap with schema extensions;
select plan(27);

-- ---------------------------------------------------------------- setup (as postgres)
insert into auth.users (id, phone, aud, role) values
  ('00000000-0000-0000-0000-0000000000f1', '919123400031', 'authenticated', 'authenticated'),
  ('00000000-0000-0000-0000-0000000000f2', '919123400032', 'authenticated', 'authenticated'),
  ('00000000-0000-0000-0000-0000000000f3', '919123400033', 'authenticated', 'authenticated'),
  ('00000000-0000-0000-0000-0000000000f4', '919123400034', 'authenticated', 'authenticated');
insert into public.homes (id, owner_id, address_line, pincode) values
  ('20000000-0000-0000-0000-0000000000f1', '00000000-0000-0000-0000-0000000000f1', 'Flat 1, Quote Test', '500001');
insert into public.pros (id, full_name, trades, status, level, is_online, last_seen_at) values
  ('00000000-0000-0000-0000-0000000000f2', 'Quote Pro', '{electrical}', 'active', 2, false, now()),
  ('00000000-0000-0000-0000-0000000000f3', 'Other Pro', '{electrical}', 'active', 2, false, now());

-- Two inspection visits that are under way: the pro has typed the start code, so the case is "inspected".
insert into public.cases (id, customer_id, home_id, trade, job_type, status, title, description, city_tier, estimate_paise) values
  ('30000000-0000-0000-0000-0000000000f1', '00000000-0000-0000-0000-0000000000f1', '20000000-0000-0000-0000-0000000000f1',
   'electrical', 'diagnose_and_fix', 'inspected', 'Sparks from the kitchen socket', 'Sparks from the kitchen socket when the mixer runs', 2, 9900),
  ('30000000-0000-0000-0000-0000000000f2', '00000000-0000-0000-0000-0000000000f1', '20000000-0000-0000-0000-0000000000f1',
   'electrical', 'diagnose_and_fix', 'inspected', 'Lights flicker in the hall', 'Lights flicker in the hall every evening', 2, 9900);
insert into public.case_items (case_id, service_id, quantity, unit_price_paise)
select c.id, s.id, 1, 9900
  from public.cases c, public.services s
 where c.id in ('30000000-0000-0000-0000-0000000000f1', '30000000-0000-0000-0000-0000000000f2')
   and s.trade = 'electrical' and s.job_type = 'diagnose_and_fix' and s.is_active;
insert into public.jobs (id, case_id, pro_id, status, accepted_at, started_at) values
  ('40000000-0000-0000-0000-0000000000f1', '30000000-0000-0000-0000-0000000000f1', '00000000-0000-0000-0000-0000000000f2', 'started', now(), now()),
  ('40000000-0000-0000-0000-0000000000f2', '30000000-0000-0000-0000-0000000000f2', '00000000-0000-0000-0000-0000000000f2', 'started', now(), now());

create function pg_temp.act_as(who text) returns void language sql as $$
  select set_config('request.jwt.claims',
    format('{"sub":"00000000-0000-0000-0000-0000000000%s","role":"authenticated","app_metadata":{}}', who), true);
$$;
create function pg_temp.svc(code text, qty int, price int) returns jsonb language sql as $$
  select jsonb_build_object('service_id', (select id from public.services where services.code = $1), 'quantity', qty, 'unit_price_paise', price)
$$;
create function pg_temp.part(code text, qty int) returns jsonb language sql as $$
  select jsonb_build_object('part_id', (select id from public.parts where parts.code = $1), 'quantity', qty)
$$;

-- ---------------------------------------------------------------- the price list
select is(
  (select count(*)::int from public.parts where is_active) > 20, true, 'There is a price list of common parts');
select is(
  (select survey_first from public.services where code = 'el_house_rewiring'), true, 'Full house rewiring is survey first');
select is(
  (select survey_first from public.services where code = 'el_bulb_replace'), false, 'A bulb change is not survey first');

set local role anon;
select throws_ok($$select count(*) from public.parts$$, '42501', null, 'Signed-out visitors cannot read the parts list');

set local role authenticated;
select pg_temp.act_as('f1');
select is((select count(*)::int from public.parts) > 20, true, 'A signed-in customer can read the parts list');

-- ---------------------------------------------------------------- the pro sees options for this job
select pg_temp.act_as('f2');
select is(
  (select count(*)::int from jsonb_array_elements(public.pro_quote_parts('40000000-0000-0000-0000-0000000000f1')) e
    where e ->> 'code' not like 'el\_p\_%'), 0, 'The pro is offered electrical parts only');
select is(
  (select (e ->> 'price_paise')::int from jsonb_array_elements(public.pro_quote_parts('40000000-0000-0000-0000-0000000000f1')) e
    where e ->> 'code' = 'el_p_fan_capacitor'), 6000, 'A part shows its tier-2 price');
select pg_temp.act_as('f3');
select throws_ok($$select public.pro_quote_parts('40000000-0000-0000-0000-0000000000f1')$$,
  'P0001', 'not_found', 'Another pro cannot see parts options for this job');

-- ---------------------------------------------------------------- a quote with parts
select pg_temp.act_as('f2');
select lives_ok(
  $$select public.submit_quote('40000000-0000-0000-0000-0000000000f1',
      jsonb_build_array(pg_temp.svc('el_short_circuit', 1, 22900)),
      'Loose wire behind the socket burnt the MCB',
      jsonb_build_array(pg_temp.part('el_p_mcb_16a', 1), pg_temp.part('el_p_fan_capacitor', 2)))$$,
  'A pro can quote labour and parts together');
select pg_temp.act_as('f1');
select is(
  (select quote_total_paise from public.cases where id = '30000000-0000-0000-0000-0000000000f1'),
  22900 + 22000 + 12000, 'The quote total is labour plus parts');
select is(
  (select parts_total_paise from public.cases where id = '30000000-0000-0000-0000-0000000000f1'),
  34000, 'The case says how much of the quote is parts');
select pg_temp.act_as('f2');
select is(
  (select unit_price_paise from public.quote_parts
    where case_id = '30000000-0000-0000-0000-0000000000f1' and part_id = (select id from public.parts where code = 'el_p_fan_capacitor')),
  6000, 'The part price is the list price');
select is(
  (select jsonb_array_length(j -> 'quote_parts') from jsonb_array_elements(public.pro_jobs()) j
    where j ->> 'job_id' = '40000000-0000-0000-0000-0000000000f1'), 2, 'The pro sees the part lines on the job');

select throws_ok(
  $$select public.submit_quote('40000000-0000-0000-0000-0000000000f1',
      jsonb_build_array(pg_temp.svc('el_short_circuit', 1, 22900)), null,
      jsonb_build_array(pg_temp.part('pl_p_tap_cartridge', 1)))$$,
  'P0001', 'invalid_items', 'A part from another trade is refused');
select throws_ok(
  $$select public.submit_quote('40000000-0000-0000-0000-0000000000f1',
      jsonb_build_array(pg_temp.svc('el_short_circuit', 1, 22900)), null,
      jsonb_build_array(pg_temp.part('el_p_mcb_16a', 1), pg_temp.part('el_p_mcb_16a', 1)))$$,
  'P0001', 'invalid_items', 'The same part twice is refused');
select throws_ok(
  $$select public.submit_quote('40000000-0000-0000-0000-0000000000f1',
      jsonb_build_array(pg_temp.svc('el_short_circuit', 1, 22900)), null,
      jsonb_build_array(pg_temp.part('el_p_mcb_16a', 11)))$$,
  'P0001', 'invalid_items', 'A part quantity above 10 is refused');
select throws_ok(
  $$select public.submit_quote('40000000-0000-0000-0000-0000000000f1',
      jsonb_build_array(pg_temp.svc('el_short_circuit', 1, 45900)), null, '[]'::jsonb)$$,
  'P0001', 'price_out_of_range', 'Labour above 2x the rate card is refused');
select lives_ok(
  $$select public.submit_quote('40000000-0000-0000-0000-0000000000f1',
      jsonb_build_array(pg_temp.svc('el_house_rewiring', 1, 1499500)), null, '[]'::jsonb)$$,
  'A survey-first job may be quoted up to 5x the starting price');
select throws_ok(
  $$select public.submit_quote('40000000-0000-0000-0000-0000000000f1',
      jsonb_build_array(pg_temp.svc('el_house_rewiring', 1, 1499600)), null, '[]'::jsonb)$$,
  'P0001', 'price_out_of_range', 'Not above 5x the starting price');

-- Back to the real quote, then the customer decides.
select public.submit_quote('40000000-0000-0000-0000-0000000000f1',
  jsonb_build_array(pg_temp.svc('el_short_circuit', 1, 22900)), 'Loose wire',
  jsonb_build_array(pg_temp.part('el_p_mcb_16a', 1)));
select pg_temp.act_as('f1');
select is((select count(*)::int from public.quote_parts where case_id = '30000000-0000-0000-0000-0000000000f1'), 1,
  'The customer can read the part lines of their quote');
select pg_temp.act_as('f4');
select is((select count(*)::int from public.quote_parts where case_id = '30000000-0000-0000-0000-0000000000f1'), 0,
  'Nobody else can read them');
select pg_temp.act_as('f1');
select lives_ok($$select public.respond_quote('30000000-0000-0000-0000-0000000000f1', true)$$, 'The customer approves');
select is((select estimate_paise from public.cases where id = '30000000-0000-0000-0000-0000000000f1'),
  22900 + 22000, 'The bill is labour plus parts');

-- ---------------------------------------------------------------- advice only
select pg_temp.act_as('f3');
select throws_ok($$select public.submit_advice('40000000-0000-0000-0000-0000000000f2', 'No repair needed')$$,
  'P0001', 'not_found', 'Only the assigned pro can give advice');
select pg_temp.act_as('f2');
select throws_ok($$select public.submit_advice('40000000-0000-0000-0000-0000000000f2', '  ')$$,
  'P0001', 'invalid_items', 'Advice needs a note');
select lives_ok(
  $$select public.submit_advice('40000000-0000-0000-0000-0000000000f2', 'The flicker is the old bulb holder. A new holder is cheaper than a repair; ask any shop.')$$,
  'A pro can end the visit with advice only');
select pg_temp.act_as('f1');
select is(
  (select status::text || '/' || advice_only::text || '/' || estimate_paise from public.cases where id = '30000000-0000-0000-0000-0000000000f2'),
  'closed/true/9900', 'The case is closed with only the visit fee due');

select * from finish();
rollback;
