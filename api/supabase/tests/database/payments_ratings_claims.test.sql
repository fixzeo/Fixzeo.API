-- Proves the cash payment ledger, ratings, warranty claims, the quick-fix extension rule and
-- "book my previous expert". Run with: npx supabase test db
-- Money check: labour Rs 178 -> pro 80% = Rs 142.40, gateway 2% = Rs 3.56, Fixzeo 18% = Rs 32.04.
begin;
create extension if not exists pgtap with schema extensions;
select plan(42);

-- ---------------------------------------------------------------- setup (as postgres)
insert into auth.users (id, phone, aud, role) values
  ('00000000-0000-0000-0000-0000000000c1', '919123400041', 'authenticated', 'authenticated'),
  ('00000000-0000-0000-0000-0000000000c2', '919123400042', 'authenticated', 'authenticated'),
  ('00000000-0000-0000-0000-0000000000a1', '919123400051', 'authenticated', 'authenticated'),
  ('00000000-0000-0000-0000-0000000000a2', '919123400052', 'authenticated', 'authenticated'),
  ('00000000-0000-0000-0000-0000000000a3', '919123400053', 'authenticated', 'authenticated'),
  ('00000000-0000-0000-0000-0000000000a5', '919123400055', 'authenticated', 'authenticated');
update public.pros set is_online = false where id::text not like '00000000-0000-0000-0000-0000000000a_';
insert into public.pros (id, full_name, trades, status, level, is_online, last_seen_at) values
  ('00000000-0000-0000-0000-0000000000a1', 'Pay Pro One', '{electrical}', 'active', 2, true, now()),
  ('00000000-0000-0000-0000-0000000000a2', 'Pay Pro Two', '{electrical}', 'active', 2, true, now()),
  ('00000000-0000-0000-0000-0000000000a3', 'Pay Pro Three', '{electrical}', 'active', 2, true, now());
insert into public.homes (id, owner_id, address_line, pincode) values
  ('20000000-0000-0000-0000-0000000000c1', '00000000-0000-0000-0000-0000000000c1', 'Flat 1, Pay Test', '500001');

-- Cases and jobs in every state the tests need. c1 is the customer, a1 the pro.
insert into public.cases (id, customer_id, home_id, trade, job_type, status, title, description, city_tier, estimate_paise, parts_total_paise, advice_only, requested_now) values
  ('30000000-0000-0000-0000-0000000000c1', '00000000-0000-0000-0000-0000000000c1', '20000000-0000-0000-0000-0000000000c1', 'electrical', 'quick_fix',        'completed',   'Fan repair',           null, 2, 17800, 0,     false, false),
  ('30000000-0000-0000-0000-0000000000c2', '00000000-0000-0000-0000-0000000000c1', '20000000-0000-0000-0000-0000000000c1', 'electrical', 'diagnose_and_fix', 'approved',    'Socket sparks',        'Sparks from the socket', 2, 44900, 22000, false, false),
  ('30000000-0000-0000-0000-0000000000c3', '00000000-0000-0000-0000-0000000000c1', '20000000-0000-0000-0000-0000000000c1', 'electrical', 'diagnose_and_fix', 'closed',      'Flicker',              'Lights flicker', 2, 9900, 0, false, false),
  ('30000000-0000-0000-0000-0000000000c4', '00000000-0000-0000-0000-0000000000c1', '20000000-0000-0000-0000-0000000000c1', 'electrical', 'diagnose_and_fix', 'quoted',      'Burning smell',        'Burning smell from the board', 2, 9900, 5000, false, false),
  ('30000000-0000-0000-0000-0000000000c5', '00000000-0000-0000-0000-0000000000c1', '20000000-0000-0000-0000-0000000000c1', 'electrical', 'quick_fix',        'completed',   'Old light fix',        null, 2, 7900, 0, false, false),
  ('30000000-0000-0000-0000-0000000000c6', '00000000-0000-0000-0000-0000000000c1', '20000000-0000-0000-0000-0000000000c1', 'electrical', 'quick_fix',        'in_progress', 'Fan not working',      null, 2, 12900, 0, false, false),
  ('30000000-0000-0000-0000-0000000000c7', '00000000-0000-0000-0000-0000000000c1', '20000000-0000-0000-0000-0000000000c1', 'electrical', 'quick_fix',        'new',         'Switch fitting',       null, 2, 15000, 0, false, false),
  ('30000000-0000-0000-0000-0000000000c8', '00000000-0000-0000-0000-0000000000c1', '20000000-0000-0000-0000-0000000000c1', 'electrical', 'quick_fix',        'completed',   'Doorbell',             null, 2, 8900, 0, false, false);
insert into public.jobs (id, case_id, pro_id, status, accepted_at, started_at, work_done_at) values
  ('40000000-0000-0000-0000-0000000000c1', '30000000-0000-0000-0000-0000000000c1', '00000000-0000-0000-0000-0000000000a1', 'work_done', now(), now(), now()),
  ('40000000-0000-0000-0000-0000000000c2', '30000000-0000-0000-0000-0000000000c2', '00000000-0000-0000-0000-0000000000a1', 'started',   now(), now(), null),
  ('40000000-0000-0000-0000-0000000000c3', '30000000-0000-0000-0000-0000000000c3', '00000000-0000-0000-0000-0000000000a1', 'work_done', now(), now(), now()),
  ('40000000-0000-0000-0000-0000000000c4', '30000000-0000-0000-0000-0000000000c4', '00000000-0000-0000-0000-0000000000a1', 'started',   now(), now(), null),
  ('40000000-0000-0000-0000-0000000000c5', '30000000-0000-0000-0000-0000000000c5', '00000000-0000-0000-0000-0000000000a1', 'work_done', now() - interval '41 days', now() - interval '41 days', now() - interval '40 days'),
  ('40000000-0000-0000-0000-0000000000c6', '30000000-0000-0000-0000-0000000000c6', '00000000-0000-0000-0000-0000000000a1', 'started',   now(), now(), null),
  ('40000000-0000-0000-0000-0000000000c8', '30000000-0000-0000-0000-0000000000c8', '00000000-0000-0000-0000-0000000000a1', 'work_done', now(), now(), now());
-- A booking still looking for an expert, with another expert already alerted.
insert into public.jobs (id, case_id, status) values
  ('40000000-0000-0000-0000-0000000000c7', '30000000-0000-0000-0000-0000000000c7', 'requested');
insert into public.job_offers (job_id, pro_id, round, expires_at) values
  ('40000000-0000-0000-0000-0000000000c7', '00000000-0000-0000-0000-0000000000a2', 1, now() + interval '5 minutes');

create function pg_temp.act_as(who text) returns void language sql as $$
  select set_config('request.jwt.claims',
    format('{"sub":"00000000-0000-0000-0000-0000000000%s","role":"authenticated","app_metadata":{}}', who), true);
$$;
create function pg_temp.act_as_staff() returns void language sql as $$
  select set_config('request.jwt.claims',
    '{"sub":"00000000-0000-0000-0000-0000000000a5","role":"authenticated","app_metadata":{"roles":["ops"]}}', true);
$$;

set local role authenticated;

-- ---------------------------------------------------------------- cash payments
select pg_temp.act_as('a2');
select throws_ok($$select public.collect_cash('40000000-0000-0000-0000-0000000000c1')$$,
  'P0001', 'not_found', 'Another pro cannot record a payment for this job');
select pg_temp.act_as('a1');
select throws_ok($$select public.collect_cash('40000000-0000-0000-0000-0000000000c4')$$,
  'P0001', 'invalid_step', 'No payment while the quote is still waiting for the customer');
select is(public.collect_cash('40000000-0000-0000-0000-0000000000c1') ->> 'total_paise', '17800', 'The bill is the booked price');
select is(
  (select pro_paise || '/' || fixzeo_paise || '/' || gateway_paise from public.job_payments where case_id = '30000000-0000-0000-0000-0000000000c1'),
  '14240/3560/0', 'The pro gets 80% of labour; for cash Fixzeo gets the rest (no gateway fee)');
select is(public.collect_cash('40000000-0000-0000-0000-0000000000c1') ->> 'status', 'captured', 'Recording twice returns the same payment');
select is((select count(*)::int from public.job_payments where case_id = '30000000-0000-0000-0000-0000000000c1'), 1,
  'and never makes a second row');

select public.collect_cash('40000000-0000-0000-0000-0000000000c3');
select is(
  (select labour_paise || '/' || parts_paise from public.job_payments where case_id = '30000000-0000-0000-0000-0000000000c3'),
  '9900/0', 'A declined quote is billed as the visit fee only, no parts');

-- Approved quote: bill 44,900 = labour 22,900 + parts 22,000. Pro: 80% of 22,900 (18,320) + all parts.
select public.collect_cash('40000000-0000-0000-0000-0000000000c2');
select is(
  (select labour_paise || '/' || parts_paise || '/' || pro_paise || '/' || fixzeo_paise
     from public.job_payments where case_id = '30000000-0000-0000-0000-0000000000c2'),
  '22900/22000/40320/4580', 'Parts go to the pro in full; the split applies to labour only');

select pg_temp.act_as('c1');
select is((select count(*)::int from public.job_payments), 3, 'The customer can read the payments on their cases');
select pg_temp.act_as('c2');
select is((select count(*)::int from public.job_payments), 0, 'Another customer cannot');

select pg_temp.act_as('a1');
select is((public.pro_earnings() ->> 'total_paise')::int, 14240 + 7920 + 40320, 'Earnings add up the pro shares');
select is((public.pro_earnings() ->> 'cash_to_settle_paise')::int, 3560 + 1980 + 4580,
  'Cash commission to settle adds up the Fixzeo shares');
select is(jsonb_array_length(public.pro_earnings() -> 'unpaid'), 2,
  'Finished jobs with no payment recorded are listed as unpaid');
select is(jsonb_array_length(public.pro_earnings() -> 'recent'), 3, 'Recent payments are listed');

select pg_temp.act_as('a2');
select is((public.pro_earnings() ->> 'total_paise')::int, 0, 'A pro sees only their own earnings');
select pg_temp.act_as_staff();
select ok(jsonb_array_length(public.staff_cash_to_settle()) >= 1, 'Staff see which pro owes Fixzeo cash');
select is(public.staff_settle_cash('00000000-0000-0000-0000-0000000000a1'), 10120::bigint, 'Staff can settle a pro''s cash commission');
select pg_temp.act_as('a1');
select is((public.pro_earnings() ->> 'cash_to_settle_paise')::int, 0, 'and the pro then owes nothing');
select pg_temp.act_as('c1');
select throws_ok($$select public.staff_settle_cash('00000000-0000-0000-0000-0000000000a1')$$,
  'P0001', 'not_found', 'Only staff can settle');
select throws_ok($$select public.staff_cash_to_settle()$$, 'P0001', 'not_found', 'and only staff can see who owes cash');

-- ---------------------------------------------------------------- ratings
select pg_temp.act_as('c2');
select throws_ok($$select public.rate_job('30000000-0000-0000-0000-0000000000c1', 5)$$,
  'P0001', 'not_found', 'Only the customer can rate');
select pg_temp.act_as('c1');
select throws_ok($$select public.rate_job('30000000-0000-0000-0000-0000000000c6', 5)$$,
  'P0001', 'invalid_step', 'No rating before the work is done');
select throws_ok($$select public.rate_job('30000000-0000-0000-0000-0000000000c1', 6)$$,
  'P0001', 'invalid_rating', 'Stars are 1 to 5');
select throws_ok($$select public.rate_job('30000000-0000-0000-0000-0000000000c1', 5, array['brilliant'])$$,
  'P0001', 'invalid_rating', 'Only known tags are accepted');
select lives_ok($$select public.rate_job('30000000-0000-0000-0000-0000000000c1', 5, array['on_time', 'polite'], 'Came on time')$$,
  'The customer rates the expert');
select throws_ok($$select public.rate_job('30000000-0000-0000-0000-0000000000c1', 4)$$,
  'P0001', 'already_rated', 'One rating per booking');
select public.rate_job('30000000-0000-0000-0000-0000000000c3', 3);
select pg_temp.act_as('a1');
select is(public.pro_earnings() ->> 'rating_avg', '4.00', 'The pro''s average rating is kept up to date (5 and 3)');
select is((public.pro_earnings() ->> 'rating_count')::int, 2, 'and the number of ratings');

-- ---------------------------------------------------------------- warranty claims
select pg_temp.act_as('c1');
select throws_ok($$select public.report_problem('30000000-0000-0000-0000-0000000000c1', 'short')$$,
  'P0001', 'invalid_claim', 'A claim needs a real description');
select throws_ok($$select public.report_problem('30000000-0000-0000-0000-0000000000c5', 'The light stopped working again')$$,
  'P0001', 'guarantee_expired', 'No claim after the 30-day quick-fix guarantee');
select lives_ok($$select public.report_problem('30000000-0000-0000-0000-0000000000c1', 'The fan stopped again after two days')$$,
  'A claim inside the guarantee is accepted');
select throws_ok($$select public.report_problem('30000000-0000-0000-0000-0000000000c1', 'It is still not working properly')$$,
  'P0001', 'claim_open', 'One open claim at a time');
select throws_ok($$select public.report_problem('30000000-0000-0000-0000-0000000000c3', 'The visit was not what I expected')$$,
  'P0001', 'invalid_step', 'No claim on a declined quote or advice-only visit');

select pg_temp.act_as_staff();
select ok(jsonb_array_length(public.staff_claims('open')) >= 1, 'Staff see open claims');
select lives_ok($$select public.staff_resolve_claim((select id from public.warranty_claims where case_id = '30000000-0000-0000-0000-0000000000c1'), 'resolved', 'Expert revisited and replaced the capacitor')$$,
  'Staff resolve a claim with a note');
select pg_temp.act_as('c1');
select is((select status from public.warranty_claims where case_id = '30000000-0000-0000-0000-0000000000c1'), 'resolved', 'The customer sees the outcome');
select throws_ok($$select public.staff_claims()$$, 'P0001', 'not_found', 'Only staff can list claims');

-- ---------------------------------------------------------------- another day for a quick fix
select pg_temp.act_as('a1');
select throws_ok(
  $$select public.request_extension('40000000-0000-0000-0000-0000000000c6', 'more_work_found', 'Checked the fan', 'Replace the motor',
      ((((now() at time zone 'Asia/Kolkata')::date + 1) + '10:00'::time) at time zone 'Asia/Kolkata'))$$,
  'P0001', 'not_allowed_for_quick_fix', 'A quick fix cannot ask for another day for other reasons');
select throws_ok(
  $$select public.request_extension('40000000-0000-0000-0000-0000000000c6', 'waiting_for_material', 'Checked the fan', 'Fit the new capacitor',
      ((((now() at time zone 'Asia/Kolkata')::date + 1) + '10:00'::time) at time zone 'Asia/Kolkata'))$$,
  'P0001', 'not_allowed_for_quick_fix', 'and not even to wait for a part: a Direct Service has no extra day');

-- ---------------------------------------------------------------- book my previous expert
select pg_temp.act_as('c1');
select is(public.offer_to_preferred_pro('30000000-0000-0000-0000-0000000000c7', '00000000-0000-0000-0000-0000000000a3'), false,
  'An expert who never worked for this customer is not offered first');
select is(public.offer_to_preferred_pro('30000000-0000-0000-0000-0000000000c7', '00000000-0000-0000-0000-0000000000a1'), true,
  'The previous expert is alerted first');
reset role;
select is(
  (select string_agg(pro_id::text || '=' || status::text, ',' order by pro_id) from public.job_offers
    where job_id = '40000000-0000-0000-0000-0000000000c7'),
  '00000000-0000-0000-0000-0000000000a1=pending,00000000-0000-0000-0000-0000000000a2=expired',
  'and the others wait until his short window ends');

select * from finish();
rollback;
