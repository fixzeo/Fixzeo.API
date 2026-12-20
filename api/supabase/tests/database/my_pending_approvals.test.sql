-- Proves public.my_pending_approvals():
--   * it lists MY bookings that wait for MY approval of a material, with the number of lines, and nothing else
--   * "waiting" is exactly approval_needed of the booking's materials card (case_materials), never the notification state
--   * approving, declining, a re-proposal, extra lines, closed requests and cancelled bookings move it as they should
--   * another customer, an expert, a shop owner and signed-out callers never see someone else's bookings
--   * ownership, search_path and execute rights are as intended
-- Run with: npx supabase test db
begin;
create extension if not exists pgtap with schema extensions;
select plan(80);

-- ---------------------------------------------------------------- setup (as postgres)
delete from public.shops;
update public.pros set is_online = false;
insert into auth.users (id, phone, aud, role) select ('00000000-0000-0000-0000-0000000000b' || n)::uuid, '9191234019' || n || '0', 'authenticated', 'authenticated'
  from generate_series(0, 6) n;
-- b0 customer (cases 1 to 5); b1 expert on b0's cases and also a customer (case 7); b2 owns Alpha; b3 owns Beta and is also a
-- customer (case 6); b4 a stranger; b5 the expert on case 7; b6 unused
insert into public.homes (id, owner_id, address_line, pincode, location)
select ('20000000-0000-0000-0000-0000000000b' || n)::uuid, ('00000000-0000-0000-0000-0000000000b' || n)::uuid, 'Flat ' || n || ', Pending Test', '500001',
       extensions.st_setsrid(extensions.st_makepoint(78.4800, 17.3800), 4326)::extensions.geography
  from generate_series(0, 4) n;
insert into public.pros (id, full_name, trades, status, level, is_online, last_seen_at, last_location, last_location_at)
select ('00000000-0000-0000-0000-0000000000b' || n)::uuid, 'Pending Expert ' || n, '{electrical}', 'active', 3, true, now(),
       extensions.st_setsrid(extensions.st_makepoint(78.4820, 17.3820), 4326)::extensions.geography, now()
  from unnest(array[1, 5]) n;
insert into public.shops (id, name, address, pincode, location, phone, abilities, status, owner_name, service_radius_m, delivers) values
  ('50000000-0000-0000-0000-0000000000b2', 'Alpha Shop', 'Main Road', '500001',
   extensions.st_setsrid(extensions.st_makepoint(78.4810, 17.3810), 4326)::extensions.geography, '9123401902', '{parts}', 'active', 'A', 6000, false),
  ('50000000-0000-0000-0000-0000000000b3', 'Beta Shop', 'Mid Road', '500001',
   extensions.st_setsrid(extensions.st_makepoint(78.4900, 17.3900), 4326)::extensions.geography, '9123401903', '{parts}', 'active', 'B', 6000, false);
insert into public.shop_members (shop_id, user_id, role) values
  ('50000000-0000-0000-0000-0000000000b2', '00000000-0000-0000-0000-0000000000b2', 'owner'),
  ('50000000-0000-0000-0000-0000000000b3', '00000000-0000-0000-0000-0000000000b3', 'owner');
insert into public.cases (id, customer_id, home_id, trade, job_type, status, title, city_tier, estimate_paise)
select ('30000000-0000-0000-0000-0000000000b' || n)::uuid,
       case n when 6 then '00000000-0000-0000-0000-0000000000b3' when 7 then '00000000-0000-0000-0000-0000000000b1'
              else '00000000-0000-0000-0000-0000000000b0' end::uuid,
       case n when 6 then '20000000-0000-0000-0000-0000000000b3' when 7 then '20000000-0000-0000-0000-0000000000b1'
              else '20000000-0000-0000-0000-0000000000b0' end::uuid,
       'electrical', 'quick_fix', 'in_progress', 'Pending test ' || n, 1, 17800
  from generate_series(1, 7) n;
insert into public.jobs (id, case_id, pro_id, status, accepted_at, started_at)
select ('40000000-0000-0000-0000-0000000000b' || n)::uuid, ('30000000-0000-0000-0000-0000000000b' || n)::uuid,
       case n when 7 then '00000000-0000-0000-0000-0000000000b5' else '00000000-0000-0000-0000-0000000000b1' end::uuid, 'started', now(), now()
  from generate_series(1, 7) n;

create function pg_temp.act_as(who text, roles text default '') returns void language sql as $$
  select set_config('request.jwt.claims',
    format('{"sub":"00000000-0000-0000-0000-0000000000%s","role":"authenticated","app_metadata":{"roles":[%s]}}', who, roles), true);
$$;
create function pg_temp.pid(c text) returns uuid language sql security definer as $$ select id from public.parts where code = c $$;
create function pg_temp.sid(n text) returns uuid language sql security definer as $$ select id from public.shops where name = n $$;
create function pg_temp.case_of(n int) returns uuid language sql as $$ select ('30000000-0000-0000-0000-0000000000b' || n)::uuid $$;
create function pg_temp.job_of(n int) returns uuid language sql as $$ select ('40000000-0000-0000-0000-0000000000b' || n)::uuid $$;
create function pg_temp.req(n int) returns uuid language sql security definer as $$
  select id from public.material_requests where case_id = pg_temp.case_of(n) $$;
-- the line of a case for a part code (any status, so a cancelled line can still be looked at)
create function pg_temp.it(n int, c text) returns uuid language sql security definer as $$
  select i.id from public.material_request_items i join public.material_requests r on r.id = i.request_id
   where r.case_id = pg_temp.case_of(n) and i.part_id = pg_temp.pid(c) order by i.created_at desc, i.id limit 1 $$;
create function pg_temp.fld(i uuid, col text) returns text language plpgsql security definer as $$
declare r text;
begin execute format('select %I::text from public.material_request_items where id = $1', col) into r using i; return r; end $$;
create function pg_temp.need(c text, q numeric) returns jsonb language sql as $$
  select jsonb_build_object('part_id', pg_temp.pid(c), 'qty', q) $$;
-- the caller's list, sorted by case so the tests do not depend on the order
create function pg_temp.pend() returns jsonb language sql as $$
  select coalesce(jsonb_agg(e order by e ->> 'case_id'), '[]'::jsonb) from jsonb_array_elements(public.my_pending_approvals()) e $$;
create function pg_temp.entry(n int) returns jsonb language sql as $$
  select e from jsonb_array_elements(public.my_pending_approvals()) e where e ->> 'case_id' = pg_temp.case_of(n)::text $$;
-- how many lines the booking's own materials card marks approval_needed (the logic this function must match)
create function pg_temp.card(n int) returns integer language sql as $$
  select count(*)::integer from jsonb_array_elements(public.case_materials(pg_temp.case_of(n)) -> 'items') e where (e ->> 'approval_needed')::boolean $$;
create function pg_temp.row(n int, c int) returns jsonb language sql as $$
  select jsonb_build_object('case_id', pg_temp.case_of(n), 'count', c, 'has_local', false) $$;

-- ================================================================ 1. Ownership and rights
select is((select p.proowner::regrole::text from pg_proc p where p.oid = 'public.my_pending_approvals()'::regprocedure), 'postgres', 'The function is owned by postgres');
select is((select p.prosecdef from pg_proc p where p.oid = 'public.my_pending_approvals()'::regprocedure), true, 'It is SECURITY DEFINER');
select is((select p.proconfig from pg_proc p where p.oid = 'public.my_pending_approvals()'::regprocedure), array['search_path=""'], 'with an empty search_path');
select is((select p.provolatile from pg_proc p where p.oid = 'public.my_pending_approvals()'::regprocedure), 's', 'It only reads (STABLE)');
select is((select count(*)::int from pg_proc p, lateral aclexplode(p.proacl) a where p.oid = 'public.my_pending_approvals()'::regprocedure and a.grantee = 0), 0,
  'PUBLIC has no execute right');
select is(has_function_privilege('anon', 'public.my_pending_approvals()', 'execute'), false, 'anon cannot execute it');
select is(has_function_privilege('authenticated', 'public.my_pending_approvals()', 'execute'), true, 'signed-in users can');

-- ================================================================ 2. Products and needs
set local role authenticated;
select pg_temp.act_as('b2');
select lives_ok($$select public.shop_save_product(pg_temp.sid('Alpha Shop'), null, pg_temp.pid('el_p_fan_regulator'), 'Havells 5-step regulator',
  'Havells', 'R5', '{"steps":"5"}', null, 17000, 20)$$, 'Alpha lists a regulator');
select pg_temp.act_as('b3');
select lives_ok($$select public.shop_save_product(pg_temp.sid('Beta Shop'), null, pg_temp.pid('el_p_fan_regulator'), 'Havells 5-step regulator',
  'Havells', 'R5', '{"steps":"5"}', null, 18000, 20)$$, 'Beta lists a regulator');
select lives_ok($$select public.shop_save_product(pg_temp.sid('Beta Shop'), null, pg_temp.pid('el_p_fan_capacitor'), 'Fan capacitor 2.5uF',
  null, null, '{}', null, 6000, 20)$$, 'and a fan capacitor');
select pg_temp.act_as('b1');
select lives_ok($$select public.pro_request_materials(pg_temp.job_of(1), jsonb_build_array(pg_temp.need('el_p_fan_regulator', 2)))$$, 'Case 1: the expert lists a regulator');
select lives_ok($$select public.pro_request_materials(pg_temp.job_of(2), jsonb_build_array(pg_temp.need('el_p_fan_regulator', 2), pg_temp.need('el_p_fan_capacitor', 1)))$$,
  'Case 2: a regulator and a capacitor');
select lives_ok($$select public.pro_request_materials(pg_temp.job_of(3), jsonb_build_array(pg_temp.need('el_p_fan_regulator', 1)))$$, 'Case 3: a regulator');
select lives_ok($$select public.pro_request_materials(pg_temp.job_of(4), jsonb_build_array(pg_temp.need('el_p_fan_regulator', 1)))$$, 'Case 4: a regulator');
select lives_ok($$select public.pro_request_materials(pg_temp.job_of(5), jsonb_build_array(pg_temp.need('el_p_fan_regulator', 1)))$$, 'Case 5: a regulator');
select lives_ok($$select public.pro_request_materials(pg_temp.job_of(6), jsonb_build_array(pg_temp.need('el_p_fan_regulator', 1)))$$, 'Case 6 (a shop owner''s own booking): a regulator');
select pg_temp.act_as('b5');
select lives_ok($$select public.pro_request_materials(pg_temp.job_of(7), jsonb_build_array(pg_temp.need('el_p_fan_regulator', 1)))$$, 'Case 7 (the first expert''s own booking): a regulator');

-- ================================================================ 3. Listed is not proposed
select pg_temp.act_as('b0');
select is(pg_temp.pend(), '[]'::jsonb, 'Lines the expert has listed but not proposed are not waiting for the customer');
select is(pg_temp.card(1), 0, '(the materials card agrees)');

-- ================================================================ 4. A proposal, the inbox, approve and decline
select pg_temp.act_as('b1');
select lives_ok($$select public.pro_propose_shop(pg_temp.req(1), pg_temp.sid('Beta Shop'))$$, 'The expert proposes Beta for case 1');
select pg_temp.act_as('b0');
select is(pg_temp.pend(), jsonb_build_array(pg_temp.row(1, 1)), 'The proposal is a pending approval: case 1, one line, not local');
select is((select array_agg(k order by k) from jsonb_object_keys(pg_temp.entry(1)) k), array['case_id', 'count', 'has_local'], 'and carries nothing but those three fields');
select is(pg_temp.card(1), 1, 'The materials card marks the same line');
select is((select (public.my_notification_counts() ->> 'unread')::int from (select 1) s) >= 1, true, 'The customer has an unread alert');
select is(public.notifications_mark_read(null) >= 1, true, 'Marking the inbox read changes the alerts');
select is((public.my_notification_counts() ->> 'unread')::int, 0, 'nothing is unread any more');
select is(pg_temp.pend(), jsonb_build_array(pg_temp.row(1, 1)), 'but the approval is still pending: read state is not approval state');
select lives_ok($$select public.customer_decide_material(pg_temp.it(1, 'el_p_fan_regulator'), false)$$, 'The customer declines it');
select is(pg_temp.pend(), '[]'::jsonb, 'A decline clears the pending approval');
select is(pg_temp.card(1), 0, '(the card agrees)');
select pg_temp.act_as('b1');
select lives_ok($$select public.pro_propose_shop(pg_temp.req(1), pg_temp.sid('Alpha Shop'))$$, 'The expert proposes another shop for the same line');
select pg_temp.act_as('b0');
select is(pg_temp.pend(), jsonb_build_array(pg_temp.row(1, 1)), 'A re-proposal after a decline is pending again');
select lives_ok($$select public.customer_approve_materials(pg_temp.case_of(1), null, 'pickup', 34000)$$, 'The customer approves it');
select is(pg_temp.pend(), '[]'::jsonb, 'An approval clears the pending approval');
select is(pg_temp.card(1), 0, '(the card agrees)');

-- ================================================================ 5. Several lines, several bookings
select pg_temp.act_as('b1');
select lives_ok($$select public.pro_propose_shop(pg_temp.req(2), pg_temp.sid('Beta Shop'))$$, 'Case 2: Beta is proposed for both lines');
select pg_temp.act_as('b0');
select is(pg_temp.pend(), jsonb_build_array(pg_temp.row(2, 2)), 'Two lines of one booking are one entry with count 2');
select is(pg_temp.card(2), 2, 'The card marks the same two lines');
select pg_temp.act_as('b1');
select lives_ok($$select public.pro_propose_shop(pg_temp.req(3), pg_temp.sid('Beta Shop'))$$, 'Case 3: Beta is proposed');
select pg_temp.act_as('b0');
select is(pg_temp.pend(), jsonb_build_array(pg_temp.row(2, 2), pg_temp.row(3, 1)), 'Two bookings are two entries');
select is(pg_temp.card(3), 1, 'Case 3 agrees with its card');

-- ================================================================ 6. Who can see what
select pg_temp.act_as('b4');
select is(public.my_pending_approvals(), '[]'::jsonb, 'Another customer sees none of them');
select pg_temp.act_as('b5');
select is(public.my_pending_approvals(), '[]'::jsonb, 'An expert on other bookings sees none of them');
select pg_temp.act_as('b3');
select is(public.my_pending_approvals(), '[]'::jsonb, 'A shop owner sees none of them');
select pg_temp.act_as('b5');
select lives_ok($$select public.pro_propose_shop(pg_temp.req(7), pg_temp.sid('Alpha Shop'))$$, 'The other expert proposes on case 7, whose customer is the first expert');
select pg_temp.act_as('b1');
select is(pg_temp.pend(), jsonb_build_array(pg_temp.row(7, 1)),
  'The first expert, as a customer, sees only his own booking and not the ones he works on');
select pg_temp.act_as('b0');
select is(pg_temp.entry(7), null, 'and the first customer does not see his booking');
select pg_temp.act_as('b5');
select is(public.my_pending_approvals(), '[]'::jsonb, 'The expert on case 7 is not its customer, so sees nothing');
select pg_temp.act_as('b0');
select lives_ok($$select public.customer_approve_materials(pg_temp.case_of(2), null, 'pickup', 42000)$$, 'The customer approves case 2 (Beta now has an order)');
select is(pg_temp.pend(), jsonb_build_array(pg_temp.row(3, 1)), 'Approval clears every line of that booking and leaves the others');
select pg_temp.act_as('b3');
select is(public.my_pending_approvals(), '[]'::jsonb, 'The shop that now holds an order still sees no booking of the customers');
-- no sign-in, and the anon role
select set_config('request.jwt.claims', '{"role":"authenticated"}', true);
select is(public.my_pending_approvals(), '[]'::jsonb, 'A caller with no user id gets an empty list');
select set_config('request.jwt.claims', '', true);
set local role anon;
select throws_ok($$select public.my_pending_approvals()$$, '42501', null, 'A signed-out caller cannot run it');
set local role authenticated;

-- ================================================================ 7. Extra lines (added after the approval)
select pg_temp.act_as('b1');
select lives_ok($$select public.pro_propose_shop(pg_temp.req(4), pg_temp.sid('Beta Shop'))$$, 'Case 4: Beta is proposed');
select pg_temp.act_as('b0');
select lives_ok($$select public.customer_approve_materials(pg_temp.case_of(4), null, 'pickup', 18000)$$, 'and approved');
select is(pg_temp.entry(4), null, 'Nothing is pending on case 4');
-- A line becomes "extra" (approval needed again) when the quote flow adds it after the approval, or when a shop's price is above
-- what the customer approved. The tests put a line in that state directly, then use the customer's own functions.
reset role;
update public.material_request_items set extra = true, approved_qty = null where id = pg_temp.it(4, 'el_p_fan_regulator');
set local role authenticated;
select pg_temp.act_as('b0');
select is(pg_temp.entry(4), pg_temp.row(4, 1), 'An approved line that needs approval again (extra) is pending, even though it is with the shop');
select is(pg_temp.card(4), 1, 'The card marks the same line');
select lives_ok($$select public.customer_decide_material(pg_temp.it(4, 'el_p_fan_regulator'), true)$$, 'The customer approves it');
select is(pg_temp.entry(4), null, 'Approving an extra line clears it');
select is(pg_temp.card(4), 0, '(the card agrees)');
select pg_temp.act_as('b1');
select lives_ok($$select public.pro_request_materials(pg_temp.job_of(4), jsonb_build_array(pg_temp.need('el_p_fan_capacitor', 1), pg_temp.need('el_p_switch_6a', 1)))$$,
  'The expert lists two more materials');
select pg_temp.act_as('b0');
select is(pg_temp.entry(4), null, 'Listed lines that are not extra and not proposed are not pending');
reset role;
update public.material_request_items set extra = true where id in (pg_temp.it(4, 'el_p_fan_capacitor'), pg_temp.it(4, 'el_p_switch_6a'));
set local role authenticated;
select pg_temp.act_as('b0');
select is(pg_temp.entry(4), pg_temp.row(4, 2), 'Two extra lines are one entry with count 2');
select is(pg_temp.card(4), 2, '(the card agrees)');
select lives_ok($$select public.customer_decide_material(pg_temp.it(4, 'el_p_fan_capacitor'), true)$$, 'The customer approves one');
select is(pg_temp.entry(4), pg_temp.row(4, 1), 'and one is left');
select lives_ok($$select public.customer_decide_material(pg_temp.it(4, 'el_p_switch_6a'), false)$$, 'The customer declines the other');
select is(pg_temp.fld(pg_temp.it(4, 'el_p_switch_6a'), 'status'), 'cancelled', 'which cancels it');
select is(pg_temp.entry(4), null, 'Declining an extra line clears it');
select is(pg_temp.card(4), 0, '(the card agrees)');

-- ================================================================ 8. Closed requests, cancelled bookings, local lines
select pg_temp.act_as('b1');
select lives_ok($$select public.pro_propose_shop(pg_temp.req(5), pg_temp.sid('Beta Shop'))$$, 'Case 5: a proposal is made');
select pg_temp.act_as('b0');
select is(pg_temp.entry(5), pg_temp.row(5, 1), 'and is pending');
reset role;
update public.material_requests set status = 'closed', closed_at = now() where case_id = '30000000-0000-0000-0000-0000000000b5';
set local role authenticated;
select pg_temp.act_as('b0');
select is(pg_temp.entry(5), null, 'Once its request is closed it is no longer listed');
select pg_temp.act_as('b1');
select lives_ok($$select public.pro_propose_shop(pg_temp.req(6), pg_temp.sid('Beta Shop'))$$, 'Case 6 (a shop owner''s own booking): a proposal is made');
select pg_temp.act_as('b3');
select is(public.my_pending_approvals(), jsonb_build_array(pg_temp.row(6, 1)), 'The shop owner, as a customer, sees his own booking');
reset role;
update public.cases set status = 'cancelled', cancelled_at = now() where id = '30000000-0000-0000-0000-0000000000b6';
set local role authenticated;
select pg_temp.act_as('b3');
select is(public.my_pending_approvals(), '[]'::jsonb, 'A cancelled booking is no longer listed');
select pg_temp.act_as('b0');
select is(pg_temp.entry(3), pg_temp.row(3, 1), 'Case 3 is still pending after all of that');
reset role;
update public.material_request_items set source = 'local', local_shop_name = 'Gupta Hardware', local_product = 'Regulator'
 where id = pg_temp.it(3, 'el_p_fan_regulator');
set local role authenticated;
select pg_temp.act_as('b0');
select is(pg_temp.entry(3), jsonb_build_object('case_id', pg_temp.case_of(3), 'count', 1, 'has_local', true), 'A local-purchase line is flagged has_local');
select is(pg_temp.card(3), 1, 'and the card still marks it');

select * from finish();
rollback;
