-- Proves teams: a leader and verified Fixzeo experts. Anyone in a team can take a teammate along
-- on a job they hold, or give it to a teammate before setting off; each teammate must say yes.
-- Run with: npx supabase test db
begin;
create extension if not exists pgtap with schema extensions;
select plan(40);

-- ---------------------------------------------------------------- setup (as postgres)
-- c0 customer, c1 leader, c2 member A, c3 member B, c4 unverified member, c5 plumber member,
-- c6 outsider (verified, in no team).
insert into auth.users (id, phone, aud, role) values
  ('00000000-0000-0000-0000-0000000000c0', '919123400030', 'authenticated', 'authenticated'),
  ('00000000-0000-0000-0000-0000000000c1', '919123400031', 'authenticated', 'authenticated'),
  ('00000000-0000-0000-0000-0000000000c2', '919123400032', 'authenticated', 'authenticated'),
  ('00000000-0000-0000-0000-0000000000c3', '919123400033', 'authenticated', 'authenticated'),
  ('00000000-0000-0000-0000-0000000000c4', '919123400034', 'authenticated', 'authenticated'),
  ('00000000-0000-0000-0000-0000000000c5', '919123400035', 'authenticated', 'authenticated'),
  ('00000000-0000-0000-0000-0000000000c6', '919123400036', 'authenticated', 'authenticated');
insert into public.pros (id, full_name, trades, status, photo_path) values
  ('00000000-0000-0000-0000-0000000000c1', 'Ramesh Leader', '{electrical}', 'active', '00000000-0000-0000-0000-0000000000c1/s.jpg'),
  ('00000000-0000-0000-0000-0000000000c2', 'Member A', '{electrical}', 'active', '00000000-0000-0000-0000-0000000000c2/s.jpg'),
  ('00000000-0000-0000-0000-0000000000c3', 'Member B', '{electrical}', 'active', '00000000-0000-0000-0000-0000000000c3/s.jpg'),
  ('00000000-0000-0000-0000-0000000000c4', 'Unverified U', '{electrical}', 'active', null),
  ('00000000-0000-0000-0000-0000000000c5', 'Plumber P', '{plumbing}', 'active', '00000000-0000-0000-0000-0000000000c5/s.jpg'),
  ('00000000-0000-0000-0000-0000000000c6', 'Outsider O', '{electrical}', 'active', '00000000-0000-0000-0000-0000000000c6/s.jpg');
-- Everyone but U passed all four checks.
insert into public.pro_verifications (pro_id, check_type, status, id_document, id_last4, consent_at, photo_path)
select p::uuid, c::public.verification_check, 'passed',
       case when c = 'identity' then 'pan' end, case when c = 'identity' then 'AB12' end,
       case when c = 'identity' then now() end, case when c = 'selfie' then p || '/s.jpg' end
  from unnest(array['00000000-0000-0000-0000-0000000000c1', '00000000-0000-0000-0000-0000000000c2',
                    '00000000-0000-0000-0000-0000000000c3', '00000000-0000-0000-0000-0000000000c5',
                    '00000000-0000-0000-0000-0000000000c6']) p,
       unnest(array['identity', 'selfie', 'background', 'skill']) c;

insert into public.homes (id, owner_id, address_line, landmark, pincode) values
  ('20000000-0000-0000-0000-0000000000c0', '00000000-0000-0000-0000-0000000000c0', 'Flat 9, Team Test', 'Near City Hospital', '500081');
-- Booked electrical jobs: j1 (leader, 10:00), j2 (A, 15:00), j3 (A, 10:00), j4 (outsider, 18:00).
insert into public.cases (id, customer_id, home_id, trade, job_type, title, status, requested_now, slot_start, estimate_paise)
select ('30000000-0000-0000-0000-0000000000c' || n)::uuid, '00000000-0000-0000-0000-0000000000c0',
       '20000000-0000-0000-0000-0000000000c0', 'electrical', 'quick_fix', 'Team test ' || n, 'scheduled', false,
       date_trunc('day', now()) + interval '1 day' + make_interval(hours => h), 39900
  from (values (1, 10), (2, 15), (3, 10), (4, 18)) v(n, h);
-- Booking a time slot opens a job for matching; replace it with the accepted job each test needs.
delete from public.jobs where case_id::text like '30000000-0000-0000-0000-0000000000c_';
insert into public.jobs (id, case_id, pro_id, status, accepted_at) values
  ('40000000-0000-0000-0000-0000000000c1', '30000000-0000-0000-0000-0000000000c1', '00000000-0000-0000-0000-0000000000c1', 'accepted', now()),
  ('40000000-0000-0000-0000-0000000000c2', '30000000-0000-0000-0000-0000000000c2', '00000000-0000-0000-0000-0000000000c2', 'accepted', now()),
  ('40000000-0000-0000-0000-0000000000c3', '30000000-0000-0000-0000-0000000000c3', '00000000-0000-0000-0000-0000000000c2', 'accepted', now()),
  ('40000000-0000-0000-0000-0000000000c4', '30000000-0000-0000-0000-0000000000c4', '00000000-0000-0000-0000-0000000000c6', 'accepted', now());

-- Ids returned by the functions, kept between steps.
create temp table ids (name text primary key, id uuid);
grant all on ids to authenticated;

create function pg_temp.act_as(who text) returns void language sql as $$
  select set_config('request.jwt.claims',
    format('{"sub":"00000000-0000-0000-0000-0000000000%s","role":"authenticated","app_metadata":{}}', who), true);
$$;
create function pg_temp.id(n text) returns uuid language sql as $$ select id from ids where name = n $$;
-- One job from pro_jobs() of the signed-in pro.
create function pg_temp.my_job(n int) returns jsonb language sql as $$
  select e from jsonb_array_elements(public.pro_jobs()) e
   where e->>'job_id' = '40000000-0000-0000-0000-0000000000c' || n
$$;
create function pg_temp.job_pro(n int) returns uuid language sql security definer as $$
  select pro_id from public.jobs where id = ('40000000-0000-0000-0000-0000000000c' || n)::uuid
$$;
grant execute on all functions in schema pg_temp to authenticated;

set local role authenticated;

-- ---------------------------------------------------------------- the team
select pg_temp.act_as('c1');
select lives_ok($$select public.crew_create('Ramesh Electricals')$$, 'An active expert can start a team');
select throws_ok($$select public.crew_create('Again')$$, 'P0001', 'crew_exists', 'One team per leader');
select throws_ok($$select public.crew_invite('12345')$$, 'P0001', 'invalid_phone', 'Invites need a valid mobile number');
select throws_ok($$select count(*) from public.crews$$, '42501', null, 'Apps cannot read the team tables directly');
insert into ids select 'inv_' || p, public.crew_invite('91234000' || p) from unnest(array['32', '33', '34', '35']) p;

select pg_temp.act_as('c6');
select throws_ok($$select public.crew_respond_invite(pg_temp.id('inv_32'), true)$$, 'P0001', 'not_found',
  'An invite can only be accepted by the phone it was sent to');
select pg_temp.act_as('c2'); select public.crew_respond_invite(pg_temp.id('inv_32'), true);
select pg_temp.act_as('c3'); select public.crew_respond_invite(pg_temp.id('inv_33'), true);
select pg_temp.act_as('c4'); select public.crew_respond_invite(pg_temp.id('inv_34'), true);
select pg_temp.act_as('c5'); select public.crew_respond_invite(pg_temp.id('inv_35'), true);
select pg_temp.act_as('c2');
select throws_ok($$select public.crew_create('Mine')$$, 'P0001', 'in_a_crew', 'A member cannot also lead a team');

select pg_temp.act_as('c1');
select is(jsonb_array_length(public.my_crew()->'led'->'members'), 4, 'The leader sees his 4 members');

-- ---------------------------------------------------------------- who can be asked
select throws_ok($$select public.crew_request('40000000-0000-0000-0000-0000000000c1', '00000000-0000-0000-0000-0000000000c4', 'join')$$,
  'P0001', 'not_verified', 'A member who has not passed all checks cannot be asked');
select throws_ok($$select public.crew_request('40000000-0000-0000-0000-0000000000c1', '00000000-0000-0000-0000-0000000000c5', 'join')$$,
  'P0001', 'wrong_trade', 'A member who does not do this trade cannot be asked');
select throws_ok($$select public.crew_request('40000000-0000-0000-0000-0000000000c1', '00000000-0000-0000-0000-0000000000c6', 'join')$$,
  'P0001', 'not_in_crew', 'Someone outside the team cannot be asked');

-- ---------------------------------------------------------------- leader takes B along
insert into ids values ('req_b_j1', public.crew_request('40000000-0000-0000-0000-0000000000c1', '00000000-0000-0000-0000-0000000000c3', 'join'));
select is(public.crew_request('40000000-0000-0000-0000-0000000000c1', '00000000-0000-0000-0000-0000000000c3', 'join'),
  pg_temp.id('req_b_j1'), 'Asking twice gives the same request');

select pg_temp.act_as('c3');
select ok((public.my_crew()->'requests_for_me'->0 ? 'area') and not (public.my_crew()->'requests_for_me'->0 ? 'address'),
  'Before saying yes, the teammate sees the area, not the address');
select is(public.my_crew()->'requests_for_me'->0->'estimate_paise', 'null'::jsonb, 'A come-along request shows no job pay');
select is(jsonb_array_length(public.pro_jobs()), 0, 'Nothing is on his jobs before he says yes');
select lives_ok($$select public.crew_answer_request(pg_temp.id('req_b_j1'), true)$$, 'The teammate says yes');
select is(pg_temp.my_job(1)->>'role', 'partner', 'He now goes along as a partner');
select is(pg_temp.my_job(1)->'estimate_paise', 'null'::jsonb, 'A partner does not see the job pay');
select throws_ok($$select public.advance_job('40000000-0000-0000-0000-0000000000c1', 'en_route', null)$$,
  'P0001', null, 'A partner cannot move the job along');

select pg_temp.act_as('c0');
select is(public.booking_live_status('30000000-0000-0000-0000-0000000000c1')->'crew'->>'name', 'Ramesh Electricals',
  'The customer sees the team');
select is(jsonb_array_length(public.booking_live_status('30000000-0000-0000-0000-0000000000c1')->'partners'), 1,
  'The customer sees who is coming along');
select is(public.booking_live_status('30000000-0000-0000-0000-0000000000c4')->'crew', 'null'::jsonb,
  'No team is shown on a solo job');
reset role;
select ok(private.can_read_pro_photo('00000000-0000-0000-0000-0000000000c3/s.jpg'), 'The customer can see the partner''s photo');
select pg_temp.act_as('c6');
select ok(not private.can_read_pro_photo('00000000-0000-0000-0000-0000000000c3/s.jpg'), 'An outsider cannot see a team member''s photo');
select pg_temp.act_as('c2');
select ok(private.can_read_pro_photo('00000000-0000-0000-0000-0000000000c3/s.jpg'), 'Teammates can see each other''s photos');
set local role authenticated;

-- ---------------------------------------------------------------- member A asks teammates about his own orders
select pg_temp.act_as('c2');
select ok((pg_temp.my_job(2)->>'can_ask')::boolean and (pg_temp.my_job(2)->>'can_give')::boolean,
  'A member can take along or give away his own order');
insert into ids values ('req_l_j2', public.crew_request('40000000-0000-0000-0000-0000000000c2', '00000000-0000-0000-0000-0000000000c1', 'join'));
select pg_temp.act_as('c1');
select is(public.my_crew()->'requests_for_me'->0->>'from_name', 'Member A', 'The leader sees who asked him');
select public.crew_answer_request(pg_temp.id('req_l_j2'), true);
select is(pg_temp.my_job(2)->>'role', 'partner', 'The leader goes along on the member''s order');

select pg_temp.act_as('c2');
select throws_ok($$select public.crew_request('40000000-0000-0000-0000-0000000000c3', '00000000-0000-0000-0000-0000000000c3', 'join')$$,
  'P0001', 'person_busy', 'A teammate already booked at that time cannot be asked');

-- A gives his order to B; B can't go; it comes back to A.
select public.crew_partner_off('40000000-0000-0000-0000-0000000000c2', '00000000-0000-0000-0000-0000000000c1');
insert into ids values ('req_b_j2', public.crew_request('40000000-0000-0000-0000-0000000000c2', '00000000-0000-0000-0000-0000000000c3', 'transfer'));
select pg_temp.act_as('c3');
select isnt(public.my_crew()->'requests_for_me'->0->'estimate_paise', 'null'::jsonb, 'A take-this-job request shows the pay');
select public.crew_answer_request(pg_temp.id('req_b_j2'), true);
select is(pg_temp.my_job(2)->'sent_by'->>'giver_name', 'Member A', 'B now holds the job and sees who gave it');
select throws_ok($$select public.crew_request('40000000-0000-0000-0000-0000000000c2', '00000000-0000-0000-0000-0000000000c1', 'transfer')$$,
  'P0001', 'job_was_given', 'A job a teammate gave you cannot be passed on');
select pg_temp.act_as('c2');
select is(jsonb_array_length(public.my_crew()->'jobs_out'), 1, 'A sees the job he gave away');
select pg_temp.act_as('c3');
select public.crew_return_job('40000000-0000-0000-0000-0000000000c2');
select is(pg_temp.job_pro(2), '00000000-0000-0000-0000-0000000000c2'::uuid, '"Can''t go" hands the job back to whoever gave it');

-- Once on the way, the job can no longer be given away.
reset role;
update public.jobs set status = 'en_route', en_route_at = now() where id = '40000000-0000-0000-0000-0000000000c3';
set local role authenticated;
select pg_temp.act_as('c2');
select throws_ok($$select public.crew_request('40000000-0000-0000-0000-0000000000c3', '00000000-0000-0000-0000-0000000000c3', 'transfer')$$,
  'P0001', 'invalid_step', 'A job on the way cannot be given away');

-- ---------------------------------------------------------------- leaving and removal
-- A gives j2 to B again; the leader removes B: j2 goes back to A and B stops going along on j1.
insert into ids values ('req_b_j2b', public.crew_request('40000000-0000-0000-0000-0000000000c2', '00000000-0000-0000-0000-0000000000c3', 'transfer'));
select pg_temp.act_as('c3'); select public.crew_answer_request(pg_temp.id('req_b_j2b'), true);
select pg_temp.act_as('c1'); select public.crew_remove_member('00000000-0000-0000-0000-0000000000c3');
select is(pg_temp.job_pro(2), '00000000-0000-0000-0000-0000000000c2'::uuid, 'A removed member''s given job goes back to the giver');
select pg_temp.act_as('c3');
select is(jsonb_array_length(public.pro_jobs()), 0, 'A removed member no longer goes along on team jobs');

-- A leaves: his own orders stay his, and he can no longer ask anyone.
select pg_temp.act_as('c2');
insert into ids values ('req_l_j2b', public.crew_request('40000000-0000-0000-0000-0000000000c2', '00000000-0000-0000-0000-0000000000c1', 'join'));
select public.crew_leave();
select is(pg_temp.job_pro(2), '00000000-0000-0000-0000-0000000000c2'::uuid, 'A member who leaves keeps his own orders');
select is((pg_temp.my_job(2)->>'can_ask')::boolean, false, 'Out of the team, he can no longer ask teammates');
select throws_ok($$select public.crew_request('40000000-0000-0000-0000-0000000000c2', '00000000-0000-0000-0000-0000000000c1', 'join')$$,
  'P0001', 'not_in_crew', 'A pro in no team cannot ask anyone');
select pg_temp.act_as('c1');
select is(jsonb_array_length(public.my_crew()->'requests_for_me'), 0, 'His open requests are cancelled when he leaves');

select * from finish();
rollback;
