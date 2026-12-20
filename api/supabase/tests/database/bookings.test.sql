-- Proves the booking rules in book_case() and cancel_case(). Run with: npx supabase test db
-- Uses the launch rate card (Hyderabad pilot zone, tier 2): pl_flush_repair Rs 89, el_bulb_replace Rs 39,
-- pl_inspection_visit Rs 99. Homes use a 500xxx pincode so they are inside the pilot zone.
begin;
create extension if not exists pgtap with schema extensions;
select plan(22);
-- Slot rules for Direct Service are proven in direct_service.test.sql; here the days and coverage are opened up.
update private.settings set value = '1' where key = 'direct_slot_days_ahead';
update private.settings set value = 'false' where key = 'slot_coverage_required';


-- ---------------------------------------------------------------- setup (as postgres)
insert into auth.users (id, phone, aud, role) values
  ('00000000-0000-0000-0000-0000000000d1', '919123400011', 'authenticated', 'authenticated'),
  ('00000000-0000-0000-0000-0000000000d2', '919123400012', 'authenticated', 'authenticated');
insert into public.homes (id, owner_id, address_line, pincode) values
  ('20000000-0000-0000-0000-0000000000d1', '00000000-0000-0000-0000-0000000000d1', 'Flat 1, Booking Test', '500001'),
  ('20000000-0000-0000-0000-0000000000d2', '00000000-0000-0000-0000-0000000000d2', 'Flat 2, Booking Test', '500001');

-- Helpers: a valid slot tomorrow 10:00 IST, and item lists.
create function pg_temp.slot(days int default 1, hhmm text default '10:00') returns timestamptz
language sql as $$
  select (((now() at time zone 'Asia/Kolkata')::date + days) + hhmm::time) at time zone 'Asia/Kolkata'
$$;
create function pg_temp.items(variadic pairs text[]) returns jsonb
language sql as $$
  select coalesce(jsonb_agg(jsonb_build_object(
           'service_id', (select id from public.services where code = pairs[i]),
           'quantity', pairs[i + 1]::int)), '[]'::jsonb)
    from generate_subscripts(pairs, 1) i
   where i % 2 = 1
$$;

-- ---------------------------------------------------------------- customer D1
set local role authenticated;
select set_config('request.jwt.claims',
  '{"sub":"00000000-0000-0000-0000-0000000000d1","role":"authenticated","app_metadata":{}}', true);

select lives_ok(
  $$select public.book_case('30000000-0000-0000-0000-0000000000d1', '20000000-0000-0000-0000-0000000000d1',
      'plumbing', pg_temp.items('pl_flush_repair', '2'), pg_temp.slot(), 'Kitchen tap drips')$$,
  'A customer can book a Quick Fix from the rate card'
);
select is(
  (select estimate_paise from public.cases where id = '30000000-0000-0000-0000-0000000000d1'),
  17800,
  'The price comes from the rate card for the zone tier (2 x Rs 89)'
);
select is(
  (select job_type::text || '/' || status::text || '/' || city_tier from public.cases
    where id = '30000000-0000-0000-0000-0000000000d1'),
  'quick_fix/new/2',
  'The booking is a new Quick Fix case in tier 2'
);
select is(
  (select slot_end - slot_start from public.cases where id = '30000000-0000-0000-0000-0000000000d1'),
  interval '2 hours',
  'The slot is a 2-hour window'
);
select is(
  (select quantity || 'x' || unit_price_paise from public.case_items
    where case_id = '30000000-0000-0000-0000-0000000000d1'),
  '2x8900',
  'Each line keeps its quantity and its price at booking time'
);
select is(
  public.book_case('30000000-0000-0000-0000-0000000000d1', '20000000-0000-0000-0000-0000000000d1',
    'plumbing', pg_temp.items('pl_flush_repair', '2'), pg_temp.slot(), null),
  '30000000-0000-0000-0000-0000000000d1'::uuid,
  'Sending the same booking again returns it without booking twice'
);
select is((select count(*)::int from public.cases), 1, 'Still only one case after the retry');

select throws_ok(
  $$select public.book_case(gen_random_uuid(), '20000000-0000-0000-0000-0000000000d1',
      'plumbing', pg_temp.items('pl_flush_repair', '1'), pg_temp.slot(), null)$$,
  'P0001', 'below_minimum', 'A Quick Fix below Rs 149 is refused'
);
select throws_ok(
  $$select public.book_case(gen_random_uuid(), '20000000-0000-0000-0000-0000000000d1',
      'plumbing', pg_temp.items('pl_flush_repair', '1', 'el_bulb_replace', '1'), pg_temp.slot(), null)$$,
  'P0001', 'invalid_items', 'Items from another trade are refused'
);
select throws_ok(
  $$select public.book_case(gen_random_uuid(), '20000000-0000-0000-0000-0000000000d1',
      'plumbing', pg_temp.items('pl_flush_repair', '11'), pg_temp.slot(), null)$$,
  'P0001', 'invalid_items', 'A quantity above 10 is refused'
);
select throws_ok(
  $$select public.book_case(gen_random_uuid(), '20000000-0000-0000-0000-0000000000d1',
      'plumbing', pg_temp.items('pl_flush_repair', '2'), pg_temp.slot(1, '09:00'), null)$$,
  'P0001', 'invalid_slot', 'A start time that is not a slot is refused'
);
select throws_ok(
  $$select public.book_case(gen_random_uuid(), '20000000-0000-0000-0000-0000000000d1',
      'plumbing', pg_temp.items('pl_flush_repair', '2'), pg_temp.slot(-1), null)$$,
  'P0001', 'slot_unavailable', 'A slot in the past is refused'
);
select throws_ok(
  $$select public.book_case(gen_random_uuid(), '20000000-0000-0000-0000-0000000000d1',
      'plumbing', pg_temp.items('pl_flush_repair', '2'), pg_temp.slot(31), null)$$,
  'P0001', 'slot_unavailable', 'A slot more than 30 days ahead is refused'
);
select throws_ok(
  $$select public.book_case(gen_random_uuid(), '20000000-0000-0000-0000-0000000000d1',
      'plumbing', pg_temp.items('pl_flush_repair', '2'), pg_temp.slot(2), null)$$,
  'P0001', 'slot_unavailable', 'A customer cannot book a slot two days away: today or tomorrow only'
);
select lives_ok(
  $$select public.book_case(gen_random_uuid(), '20000000-0000-0000-0000-0000000000d1',
      'plumbing', pg_temp.items('pl_flush_repair', '2'), pg_temp.slot(1, '14:00'), null)$$,
  'but tomorrow is fine'
);
select throws_ok(
  $$select public.book_case(gen_random_uuid(), '20000000-0000-0000-0000-0000000000d2',
      'plumbing', pg_temp.items('pl_flush_repair', '2'), pg_temp.slot(), null)$$,
  'P0001', 'home_not_found', 'Nobody can book for someone else''s home'
);
select throws_ok(
  $$select public.book_case(gen_random_uuid(), '20000000-0000-0000-0000-0000000000d1',
      'plumbing', pg_temp.items('pl_inspection_visit', '1'), pg_temp.slot(), 'leak')$$,
  'P0001', 'description_required', 'A diagnosis visit needs a short description of the problem'
);
select lives_ok(
  $$select public.book_case('30000000-0000-0000-0000-0000000000d3', '20000000-0000-0000-0000-0000000000d1',
      'plumbing', pg_temp.items('pl_inspection_visit', '1'), pg_temp.slot(1, '16:00'),
      'Damp patch on the bedroom wall after rain')$$,
  'A customer can book a diagnosis visit by describing the problem'
);
select is(
  (select job_type::text || '/' || estimate_paise from public.cases where id = '30000000-0000-0000-0000-0000000000d3'),
  'diagnose_and_fix/9900',
  'The diagnosis visit is priced from the rate card'
);

-- ---------------------------------------------------------------- customer D2
select set_config('request.jwt.claims',
  '{"sub":"00000000-0000-0000-0000-0000000000d2","role":"authenticated","app_metadata":{}}', true);
select is((select count(*)::int from public.case_items), 0, 'Customers cannot see other people''s booked items');
select throws_ok(
  $$select public.cancel_case('30000000-0000-0000-0000-0000000000d1')$$,
  'P0001', 'cannot_cancel', 'Customers cannot cancel other people''s bookings'
);

-- ---------------------------------------------------------------- customer D1 cancels
select set_config('request.jwt.claims',
  '{"sub":"00000000-0000-0000-0000-0000000000d1","role":"authenticated","app_metadata":{}}', true);
select public.cancel_case('30000000-0000-0000-0000-0000000000d1');
select is(
  (select status::text from public.cases where id = '30000000-0000-0000-0000-0000000000d1'),
  'cancelled',
  'A customer can cancel their own new booking'
);

select * from finish();
rollback;
