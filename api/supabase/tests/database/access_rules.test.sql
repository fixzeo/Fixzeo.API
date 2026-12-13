-- Proves who can read and write what. Run with: npx supabase test db
begin;
create extension if not exists pgtap with schema extensions;
select plan(24);

-- ---------------------------------------------------------------- setup (as postgres)
insert into auth.users (id, phone, aud, role) values
  ('00000000-0000-0000-0000-00000000000a', '919123400001', 'authenticated', 'authenticated'),
  ('00000000-0000-0000-0000-00000000000b', '919123400002', 'authenticated', 'authenticated'),
  ('00000000-0000-0000-0000-00000000000c', '919123400003', 'authenticated', 'authenticated');

insert into public.services (id, code, trade, job_type, name_en, name_hi, is_active) values
  ('10000000-0000-0000-0000-000000000001', 'test_active', 'plumbing', 'quick_fix', 'Active', 'सक्रिय', true),
  ('10000000-0000-0000-0000-000000000002', 'test_hidden', 'plumbing', 'quick_fix', 'Hidden', 'छुपा', false);

select is(
  (select phone from public.profiles where id = '00000000-0000-0000-0000-00000000000a'),
  '+919123400001',
  'A profile is created automatically with the phone in +91 format'
);

-- ---------------------------------------------------------------- anonymous visitor
set local role anon;
select set_config('request.jwt.claims', '{"role":"anon"}', true);

select ok(
  exists (select 1 from public.services where code = 'test_active'),
  'Anyone can see active services'
);
select ok(
  not exists (select 1 from public.services where code = 'test_hidden'),
  'Nobody outside staff sees inactive services'
);
select throws_ok('select * from public.profiles', '42501', null, 'Anonymous visitors cannot read profiles');
select throws_ok('select * from public.homes', '42501', null, 'Anonymous visitors cannot read homes');

-- ---------------------------------------------------------------- customer A
reset role;
set local role authenticated;
select set_config('request.jwt.claims',
  '{"sub":"00000000-0000-0000-0000-00000000000a","role":"authenticated","app_metadata":{}}', true);

select is((select count(*)::int from public.profiles), 1, 'A customer sees only their own profile');
select lives_ok(
  $$update public.profiles set full_name = 'Asha', preferred_language = 'hi' where id = auth.uid()$$,
  'A customer can change their name and language'
);
select throws_ok(
  $$update public.profiles set phone = '+919999999999' where id = auth.uid()$$,
  '42501', null, 'A customer cannot change their verified phone'
);
select lives_ok(
  $$insert into public.homes (id, address_line, pincode)
    values ('20000000-0000-0000-0000-00000000000a', 'Flat 101, Test Apartments', '500001')$$,
  'A customer can add a home'
);
select is(
  (select owner_id from public.homes where id = '20000000-0000-0000-0000-00000000000a'),
  '00000000-0000-0000-0000-00000000000a'::uuid,
  'The new home belongs to the person who added it'
);
select lives_ok(
  $$insert into public.cases (id, home_id, trade, job_type, title)
    values ('30000000-0000-0000-0000-00000000000a', '20000000-0000-0000-0000-00000000000a',
            'plumbing', 'quick_fix', 'Kitchen tap leaking')$$,
  'A customer can open a case for their own home'
);
select is(
  (select status::text from public.cases where id = '30000000-0000-0000-0000-00000000000a'),
  'new',
  'A new case always starts as new'
);
select throws_ok(
  $$update public.cases set status = 'completed' where id = '30000000-0000-0000-0000-00000000000a'$$,
  '42501', null, 'A customer cannot change case status'
);
select throws_ok(
  $$insert into public.cases (home_id, trade, job_type, title)
    values ('20000000-0000-0000-0000-00000000000a', 'plumbing', 'project', 'Full bathroom redo')$$,
  '42501', null, 'Customers cannot open project or business cases directly'
);

-- A also applies to be a pro
select lives_ok(
  $$insert into public.pros (full_name, trades) values ('Asha Pro', array['plumbing']::public.trade[])$$,
  'A person can apply to become a pro'
);
select throws_ok(
  $$insert into public.pros (full_name, trades, status) values ('Fake', array['plumbing']::public.trade[], 'active')$$,
  '42501', null, 'Nobody can make themselves an active pro'
);
update public.pros set is_online = true where id = auth.uid();
select is(
  (select is_online from public.pros where id = auth.uid()),
  false,
  'A pro who is not yet active cannot go online'
);

-- ---------------------------------------------------------------- customer B
reset role;
set local role authenticated;
select set_config('request.jwt.claims',
  '{"sub":"00000000-0000-0000-0000-00000000000b","role":"authenticated","app_metadata":{}}', true);

select is((select count(*)::int from public.homes), 0, 'Another customer cannot see A''s homes');
select is((select count(*)::int from public.cases), 0, 'Another customer cannot see A''s cases');
select is((select count(*)::int from public.pros), 0, 'Another person cannot see A''s pro record');
update public.profiles set full_name = 'Hacked' where id = '00000000-0000-0000-0000-00000000000a';
select throws_ok(
  $$insert into public.cases (home_id, trade, job_type, title)
    values ('20000000-0000-0000-0000-00000000000a', 'plumbing', 'quick_fix', 'Not my home')$$,
  '42501', null, 'Nobody can open a case on someone else''s home'
);
select throws_ok(
  $$insert into public.homes (owner_id, address_line, pincode)
    values ('00000000-0000-0000-0000-00000000000a', 'Somewhere else 1', '500001')$$,
  '42501', null, 'Nobody can add a home in someone else''s name'
);

-- ---------------------------------------------------------------- staff (ops)
reset role;
set local role authenticated;
select set_config('request.jwt.claims',
  '{"sub":"00000000-0000-0000-0000-00000000000c","role":"authenticated","app_metadata":{"roles":["ops"]}}', true);

select is((select count(*)::int from public.cases where id = '30000000-0000-0000-0000-00000000000a'), 1,
  'Ops staff can see other people''s cases');

reset role;
select is(
  (select full_name from public.profiles where id = '00000000-0000-0000-0000-00000000000a'),
  'Asha',
  'Another customer''s attempt to rename A changed nothing'
);

select * from finish();
rollback;
