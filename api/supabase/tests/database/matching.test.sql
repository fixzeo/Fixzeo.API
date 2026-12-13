-- Proves live matching: book now -> 3 pros alerted -> first to accept wins -> code to start.
-- Run with: npx supabase test db
begin;
create extension if not exists pgtap with schema extensions;
select plan(22);

-- ---------------------------------------------------------------- setup (as postgres)
update private.settings set value = '0' where key = 'now_start_hour';
update private.settings set value = '24' where key = 'now_end_hour';

insert into auth.users (id, phone, aud, role) values
  ('00000000-0000-0000-0000-0000000000e0', '919123400020', 'authenticated', 'authenticated'),
  ('00000000-0000-0000-0000-0000000000e1', '919123400021', 'authenticated', 'authenticated'),
  ('00000000-0000-0000-0000-0000000000e2', '919123400022', 'authenticated', 'authenticated'),
  ('00000000-0000-0000-0000-0000000000e3', '919123400023', 'authenticated', 'authenticated'),
  ('00000000-0000-0000-0000-0000000000e4', '919123400024', 'authenticated', 'authenticated');
insert into public.homes (id, owner_id, address_line, pincode) values
  ('20000000-0000-0000-0000-0000000000e0', '00000000-0000-0000-0000-0000000000e0', 'Flat 9, Matching Test', '500001');
-- Four online plumbers with different levels, so the order is predictable (level 4 first).
-- "Now" jobs go only to pros whose app is open, so each was seen just now.
insert into public.pros (id, full_name, trades, status, level, is_online, last_seen_at) values
  ('00000000-0000-0000-0000-0000000000e1', 'Pro One', '{plumbing}', 'active', 4, true, now()),
  ('00000000-0000-0000-0000-0000000000e2', 'Pro Two', '{plumbing}', 'active', 3, true, now()),
  ('00000000-0000-0000-0000-0000000000e3', 'Pro Three', '{plumbing}', 'active', 2, true, now()),
  ('00000000-0000-0000-0000-0000000000e4', 'Pro Four', '{plumbing,electrical}', 'active', 1, true, now());
-- Nobody else may be online for these tests.
update public.pros set is_online = false where id::text not like '00000000-0000-0000-0000-0000000000e_';

create function pg_temp.act_as(who text) returns void language sql as $$
  select set_config('request.jwt.claims',
    format('{"sub":"00000000-0000-0000-0000-0000000000%s","role":"authenticated","app_metadata":{}}', who), true);
$$;
create function pg_temp.taps(n int) returns jsonb language sql as $$
  select jsonb_build_array(jsonb_build_object(
    'service_id', (select id from public.services where code = 'pl_flush_repair'), 'quantity', n));
$$;

-- ---------------------------------------------------------------- customer books now
set local role authenticated;
select pg_temp.act_as('e0');
select lives_ok(
  $$select public.book_case('30000000-0000-0000-0000-0000000000e1', '20000000-0000-0000-0000-0000000000e0',
      'plumbing', pg_temp.taps(2), null)$$,
  'A customer can book a Quick Fix for now'
);
select is(
  (public.booking_live_status('30000000-0000-0000-0000-0000000000e1') ->> 'status'),
  'requested',
  'The job is waiting for a pro'
);
select is(
  (public.booking_live_status('30000000-0000-0000-0000-0000000000e1') ->> 'pros_alerted')::int,
  3,
  'Exactly 3 pros are alerted at once'
);
select is(
  (public.booking_live_status('30000000-0000-0000-0000-0000000000e1') -> 'start_code'),
  'null'::jsonb,
  'No start code before a pro accepts'
);
select throws_ok(
  $$select public.book_case(gen_random_uuid(), '20000000-0000-0000-0000-0000000000e0', 'plumbing',
      jsonb_build_array(jsonb_build_object('service_id', (select id from public.services where code = 'pl_inspection_visit'), 'quantity', 1)),
      null, 'Damp patch on the bedroom wall')$$,
  'P0001', 'now_unavailable', 'Only fixed-price Quick Fixes can be booked for now'
);

-- ---------------------------------------------------------------- pros see and race for it
select pg_temp.act_as('e4');
select is(jsonb_array_length(public.pro_offers()), 0, 'The 4th pro is not alerted in the first round');
select pg_temp.act_as('e2');
select is(jsonb_array_length(public.pro_offers()), 1, 'An alerted pro sees the offer');
select ok(
  (public.pro_offers() -> 0 ->> 'area') is not null and (public.pro_offers() -> 0 ->> 'address') is null,
  'An offer shows the area but not the full address'
);
select lives_ok($$select public.accept_offer((public.pro_offers() -> 0 ->> 'job_id')::uuid)$$,
  'The first pro to accept gets the job');
select pg_temp.act_as('e1');
select throws_ok($$select public.accept_offer((select job_id from public.job_offers where pro_id = auth.uid() limit 1))$$,
  'P0001', 'offer_taken', 'A second pro cannot take the same job');
select is(jsonb_array_length(public.pro_offers()), 0, 'Other pros lose the offer once it is taken');

select pg_temp.act_as('e0');
select is(
  (public.booking_live_status('30000000-0000-0000-0000-0000000000e1') -> 'pro' ->> 'name'),
  'Pro Two',
  'The customer sees who is coming'
);
select ok(
  (public.booking_live_status('30000000-0000-0000-0000-0000000000e1') ->> 'start_code') ~ '^[0-9]{4}$',
  'The customer gets a 4-digit start code'
);

-- ---------------------------------------------------------------- pro runs the job
reset role;
select set_config('test.code', (select start_code from public.jobs where case_id = '30000000-0000-0000-0000-0000000000e1'), true);
select set_config('test.job', (select id::text from public.jobs where case_id = '30000000-0000-0000-0000-0000000000e1'), true);
set local role authenticated;
select pg_temp.act_as('e2');
select throws_ok('select start_code from public.jobs', '42501', null, 'Pros cannot read the start code');
select is((public.pro_jobs() -> 0 ->> 'address') like 'Flat 9%', true, 'After accepting, the pro sees the full address');
select lives_ok($$select public.advance_job(current_setting('test.job')::uuid, 'en_route')$$, 'The pro sets off');
select throws_ok($$select public.advance_job(current_setting('test.job')::uuid, 'work_done')$$,
  'P0001', 'invalid_step', 'Steps cannot be skipped');
select lives_ok($$select public.advance_job(current_setting('test.job')::uuid, 'arrived')$$, 'The pro arrives');
select throws_ok($$select public.advance_job(current_setting('test.job')::uuid, 'started', '0000x')$$,
  'P0001', 'wrong_code', 'Work cannot start without the customer''s code');
select lives_ok($$select public.advance_job(current_setting('test.job')::uuid, 'started', current_setting('test.code'))$$,
  'Work starts with the right code');

-- ---------------------------------------------------------------- decline moves on; cancel withdraws
select pg_temp.act_as('e0');
select public.book_case('30000000-0000-0000-0000-0000000000e2', '20000000-0000-0000-0000-0000000000e0',
  'plumbing', pg_temp.taps(2), null);
-- Pro Two is busy on the first job, so the next round goes to One, Three and Four.
select pg_temp.act_as('e1');
select public.decline_offer((public.pro_offers() -> 0 ->> 'job_id')::uuid);
select pg_temp.act_as('e0');
select public.cancel_case('30000000-0000-0000-0000-0000000000e2');
reset role;
select is(
  (select count(*)::int from public.job_offers o join public.jobs j on j.id = o.job_id
    where j.case_id = '30000000-0000-0000-0000-0000000000e2' and o.status = 'pending'),
  0,
  'Cancelling withdraws every pending alert'
);
select is(
  (select status::text from public.jobs where case_id = '30000000-0000-0000-0000-0000000000e2'),
  'cancelled',
  'The job is cancelled with the booking'
);

select * from finish();
rollback;
