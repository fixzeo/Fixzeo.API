-- Proves the priority fee: an instant booking that is still searching can add extra money to get a faster
-- expert; experts see it on the offer; it is billed with the job and goes 100% to the expert; it is dropped
-- when the booking moves to a time slot. Run with: npx supabase test db
-- Money check: labour Rs 178 -> pro 80% = Rs 142.40; plus a Rs 20 fee, all to the pro = Rs 162.40.
begin;
create extension if not exists pgtap with schema extensions;
select plan(15);
-- Slot rules for Direct Service are proven in direct_service.test.sql; here the days and coverage are opened up.
update private.settings set value = '1' where key = 'direct_slot_days_ahead';
update private.settings set value = 'false' where key = 'slot_coverage_required';


-- ---------------------------------------------------------------- setup (as postgres)
update private.settings set value = '0' where key = 'now_start_hour';
update private.settings set value = '24' where key = 'now_end_hour';

insert into auth.users (id, phone, aud, role) values
  ('00000000-0000-0000-0000-0000000000b0', '919123400060', 'authenticated', 'authenticated'),
  ('00000000-0000-0000-0000-0000000000b1', '919123400061', 'authenticated', 'authenticated'),
  ('00000000-0000-0000-0000-0000000000b2', '919123400062', 'authenticated', 'authenticated'),
  ('00000000-0000-0000-0000-0000000000b3', '919123400063', 'authenticated', 'authenticated');
update public.pros set is_online = false where id::text not like '00000000-0000-0000-0000-0000000000b_';
insert into public.pros (id, full_name, trades, status, level, is_online, last_seen_at) values
  ('00000000-0000-0000-0000-0000000000b1', 'Fee Pro One', '{plumbing}', 'active', 3, true, now()),
  ('00000000-0000-0000-0000-0000000000b2', 'Fee Pro Two', '{plumbing}', 'active', 2, true, now()),
  ('00000000-0000-0000-0000-0000000000b3', 'Fee Pro Three', '{plumbing}', 'active', 1, true, now());
insert into public.homes (id, owner_id, address_line, pincode) values
  ('20000000-0000-0000-0000-0000000000b0', '00000000-0000-0000-0000-0000000000b0', 'Flat 7, Fee Test', '500001');
-- A finished job that carries a Rs 20 priority fee, to check the bill and the split.
insert into public.cases (id, customer_id, home_id, trade, job_type, status, title, description, city_tier, estimate_paise, parts_total_paise, advice_only, requested_now, priority_paise) values
  ('30000000-0000-0000-0000-0000000000b2', '00000000-0000-0000-0000-0000000000b0', '20000000-0000-0000-0000-0000000000b0', 'plumbing', 'quick_fix', 'completed', 'Tap repair', null, 2, 17800, 0, false, true, 2000);
insert into public.jobs (id, case_id, pro_id, status, accepted_at, started_at, work_done_at) values
  ('40000000-0000-0000-0000-0000000000b2', '30000000-0000-0000-0000-0000000000b2', '00000000-0000-0000-0000-0000000000b1', 'work_done', now(), now(), now());

create function pg_temp.act_as(who text) returns void language sql as $$
  select set_config('request.jwt.claims',
    format('{"sub":"00000000-0000-0000-0000-0000000000%s","role":"authenticated","app_metadata":{}}', who), true);
$$;
create function pg_temp.taps(n int) returns jsonb language sql as $$
  select jsonb_build_array(jsonb_build_object(
    'service_id', (select id from public.services where code = 'pl_flush_repair'), 'quantity', n));
$$;
create function pg_temp.tomorrow() returns timestamptz language sql as $$
  select (((now() at time zone 'Asia/Kolkata')::date + 1) + '10:00'::time) at time zone 'Asia/Kolkata'
$$;

set local role authenticated;

-- ---------------------------------------------------------------- an instant booking, searching
select pg_temp.act_as('b0');
select lives_ok(
  $$select public.book_case('30000000-0000-0000-0000-0000000000b1', '20000000-0000-0000-0000-0000000000b0',
      'plumbing', pg_temp.taps(2), null)$$,
  'A customer books an instant fix'
);
select pg_temp.act_as('b1');
select is((public.pro_offers() -> 0 ->> 'priority_paise')::int, 0, 'An offer starts with no priority fee');

select pg_temp.act_as('b0');
select lives_ok($$select public.add_priority('30000000-0000-0000-0000-0000000000b1', 2000)$$, 'The customer adds Rs 20 extra');
select is((select priority_paise from public.cases where id = '30000000-0000-0000-0000-0000000000b1'), 2000, 'The fee is saved on the booking');
select pg_temp.act_as('b1');
select is((public.pro_offers() -> 0 ->> 'priority_paise')::int, 2000, 'Experts see the fee on the offer');

select pg_temp.act_as('b0');
select throws_ok($$select public.add_priority('30000000-0000-0000-0000-0000000000b1', 1000)$$,
  'P0001', 'invalid_amount', 'The fee can only go up');
select throws_ok($$select public.add_priority('30000000-0000-0000-0000-0000000000b1', 2050)$$,
  'P0001', 'invalid_amount', 'Whole rupees only');
select throws_ok($$select public.add_priority('30000000-0000-0000-0000-0000000000b1', 12000)$$,
  'P0001', 'invalid_amount', 'Rs 100 is the most');
select pg_temp.act_as('b2');
select throws_ok($$select public.add_priority('30000000-0000-0000-0000-0000000000b1', 3000)$$,
  'P0001', 'not_found', 'Nobody else can add a fee to this booking');
select pg_temp.act_as('b0');
select lives_ok($$select public.add_priority('30000000-0000-0000-0000-0000000000b1', 3000)$$, 'The customer raises it to Rs 30');

-- ---------------------------------------------------------------- moved to a slot
select lives_ok($$select public.move_now_to_slot('30000000-0000-0000-0000-0000000000b1', pg_temp.tomorrow())$$,
  'The booking moves to a time slot');
select is((select priority_paise from public.cases where id = '30000000-0000-0000-0000-0000000000b1'), 0, 'and its fee goes');
select throws_ok($$select public.add_priority('30000000-0000-0000-0000-0000000000b1', 1000)$$,
  'P0001', 'invalid_step', 'A slot booking cannot take a priority fee');

-- ---------------------------------------------------------------- billing
select pg_temp.act_as('b1');
select is(public.collect_cash('40000000-0000-0000-0000-0000000000b2') ->> 'total_paise', '19800', 'The bill is the price plus the fee');
select is(
  (select pro_paise || '/' || fixzeo_paise || '/' || priority_paise from public.job_payments where case_id = '30000000-0000-0000-0000-0000000000b2'),
  '16240/3560/2000', 'The expert gets 80% of labour plus the whole fee; Fixzeo gets nothing of it');

select * from finish();
rollback;
