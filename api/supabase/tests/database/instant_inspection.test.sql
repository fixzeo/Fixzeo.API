-- Proves instant booking for a described problem: Describe -> Instant -> an expert is alerted -> accepts ->
-- the inspection visit goes on as usual. Appliance-list bookings stay slot-only.
-- Run with: npx supabase test db
begin;
create extension if not exists pgtap with schema extensions;
select plan(6);

update private.settings set value = '0' where key = 'now_start_hour';
update private.settings set value = '24' where key = 'now_end_hour';

insert into auth.users (id, phone, aud, role) values
  ('00000000-0000-0000-0000-0000000000c0', '919123400070', 'authenticated', 'authenticated'),
  ('00000000-0000-0000-0000-0000000000c1', '919123400071', 'authenticated', 'authenticated');
update public.pros set is_online = false where id::text not like '00000000-0000-0000-0000-0000000000c_';
insert into public.pros (id, full_name, trades, status, level, is_online, last_seen_at) values
  ('00000000-0000-0000-0000-0000000000c1', 'Inspect Pro', '{plumbing}', 'active', 3, true, now());
insert into public.homes (id, owner_id, address_line, pincode) values
  ('20000000-0000-0000-0000-0000000000c0', '00000000-0000-0000-0000-0000000000c0', 'Flat 3, Inspect Test', '500001');

create function pg_temp.act_as(who text) returns void language sql as $$
  select set_config('request.jwt.claims',
    format('{"sub":"00000000-0000-0000-0000-0000000000%s","role":"authenticated","app_metadata":{}}', who), true);
$$;
create function pg_temp.visit() returns jsonb language sql as $$
  select jsonb_build_array(jsonb_build_object(
    'service_id', (select id from public.services where code = 'pl_inspection_visit'), 'quantity', 1));
$$;

set local role authenticated;
select pg_temp.act_as('c0');

select lives_ok(
  $$select public.book_case('30000000-0000-0000-0000-0000000000c1', '20000000-0000-0000-0000-0000000000c0',
      'plumbing', pg_temp.visit(), null, 'Damp patch on the bedroom wall')$$,
  'A described problem can be booked for now'
);
select is(
  (select job_type::text || '/' || requested_now::text from public.cases where id = '30000000-0000-0000-0000-0000000000c1'),
  'diagnose_and_fix/true',
  'It is an inspection visit, requested now'
);
select is(
  (select count(*)::int from public.jobs where case_id = '30000000-0000-0000-0000-0000000000c1' and status = 'requested'),
  1,
  'A job is open for experts'
);
select pg_temp.act_as('c1');
select is(jsonb_array_length(public.pro_offers()), 1, 'The online expert is alerted');
select lives_ok(
  $$select public.accept_offer((public.pro_offers() -> 0 ->> 'job_id')::uuid)$$,
  'The expert accepts the inspection visit'
);
select pg_temp.act_as('c0');
select throws_ok(
  $$select public.book_case(gen_random_uuid(), '20000000-0000-0000-0000-0000000000c0', 'plumbing', pg_temp.visit(), null, 'Short')$$,
  'P0001', 'description_required', 'A description is still required'
);

select * from finish();
rollback;
