-- Proves notifications: booking offers reach only the experts who were offered the booking (never a shop
-- owner as such), nothing is duplicated, people see only their own, read state and counts work, shop members
-- are told when a business is decided, and the push queue only takes devices that were registered.
-- Run with: npx supabase test db
begin;
create extension if not exists pgtap with schema extensions;
select plan(32);

-- ---------------------------------------------------------------- setup (as postgres)
update private.settings set value = '0' where key = 'now_start_hour';
update private.settings set value = '24' where key = 'now_end_hour';
insert into auth.users (id, phone, aud, role)
select ('00000000-0000-0000-0000-0000000000a' || n)::uuid, '91912340040' || n, 'authenticated', 'authenticated' from generate_series(0, 7) n;
update public.pros set is_online = false;
-- a1 is a plumber who also owns a shop; a2 a plain plumber; a5 an electrician; a3 owns only a material shop;
-- a4 owns only a workshop; a6 is a staff member of a3's shop.
insert into public.pros (id, full_name, trades, status, level, is_online, last_seen_at) values
  ('00000000-0000-0000-0000-0000000000a1', 'Plumber Owner', '{plumbing}', 'active', 4, true, now()),
  ('00000000-0000-0000-0000-0000000000a2', 'Plumber Plain', '{plumbing}', 'active', 3, true, now()),
  ('00000000-0000-0000-0000-0000000000a5', 'Electrician', '{electrical}', 'active', 2, true, now());
insert into public.homes (id, owner_id, address_line, pincode) values
  ('20000000-0000-0000-0000-0000000000a0', '00000000-0000-0000-0000-0000000000a0', 'Flat 5, Notify Test', '500001');
delete from public.shops;
insert into public.shops (id, name, address, pincode, location, phone, abilities, appliances, status) values
  ('50000000-0000-0000-0000-0000000000a1', 'Plumber Owner Shop', 'Main Road', '500001', extensions.st_setsrid(extensions.st_makepoint(78.48, 17.38), 4326)::extensions.geography, '9123400401', '{parts}', '{}', 'active'),
  ('50000000-0000-0000-0000-0000000000a3', 'Parts Shop', 'Side Road', '500001', extensions.st_setsrid(extensions.st_makepoint(78.481, 17.381), 4326)::extensions.geography, '9123400403', '{parts}', '{}', 'applied'),
  ('50000000-0000-0000-0000-0000000000a4', 'Repair Shop', 'Repair Road', '500001', extensions.st_setsrid(extensions.st_makepoint(78.482, 17.382), 4326)::extensions.geography, '9123400404', '{workshop}', '{fridge}', 'applied');
insert into public.shop_members (shop_id, user_id, role) values
  ('50000000-0000-0000-0000-0000000000a1', '00000000-0000-0000-0000-0000000000a1', 'owner'),
  ('50000000-0000-0000-0000-0000000000a3', '00000000-0000-0000-0000-0000000000a3', 'owner'),
  ('50000000-0000-0000-0000-0000000000a3', '00000000-0000-0000-0000-0000000000a6', 'staff'),
  ('50000000-0000-0000-0000-0000000000a4', '00000000-0000-0000-0000-0000000000a4', 'owner');

create function pg_temp.act_as(who text) returns void language sql as $$
  select set_config('request.jwt.claims',
    format('{"sub":"00000000-0000-0000-0000-0000000000%s","role":"authenticated","app_metadata":{}}', who), true);
$$;
create function pg_temp.taps(n int) returns jsonb language sql as $$
  select jsonb_build_array(jsonb_build_object('service_id', (select id from public.services where code = 'pl_flush_repair'), 'quantity', n));
$$;
create function pg_temp.notes(u text, k text) returns integer language sql security definer as $$
  select count(*)::int from public.notifications where user_id = ('00000000-0000-0000-0000-0000000000' || u)::uuid and kind = k $$;
create function pg_temp.nid(u text) returns uuid language sql security definer as $$
  select id from public.notifications where user_id = ('00000000-0000-0000-0000-0000000000' || u)::uuid order by created_at limit 1 $$;
create function pg_temp.outbox(u text) returns integer language sql security definer as $$
  select count(*)::int from public.push_outbox o join public.notifications n on n.id = o.notification_id
   where n.user_id = ('00000000-0000-0000-0000-0000000000' || u)::uuid $$;

-- ---------------------------------------------------------------- booking offers
set local role authenticated;
select pg_temp.act_as('a0');
select lives_ok(
  $$select public.book_case('30000000-0000-0000-0000-0000000000a1', '20000000-0000-0000-0000-0000000000a0', 'plumbing', pg_temp.taps(2), null)$$,
  'A customer books a plumbing job');
select is(pg_temp.notes('a2', 'job_offer'), 1, 'A plain plumber is notified');
select is(pg_temp.notes('a1', 'job_offer'), 1, 'So is the plumber who also owns a shop, as a plumber');
select is(pg_temp.notes('a5', 'job_offer'), 0, 'An electrician is not');
select is(pg_temp.notes('a3', 'job_offer') + pg_temp.notes('a4', 'job_offer') + pg_temp.notes('a6', 'job_offer'), 0,
  'Owners of a material shop or a workshop, and shop staff, are not notified of a booking');
select pg_temp.act_as('a2');
select public.pro_offers();
select public.pro_offers();
select is(pg_temp.notes('a2', 'job_offer'), 1, 'Polling again does not notify twice');
select is((public.my_notifications() -> 0 ->> 'kind') || '/' || (public.my_notifications() -> 0 -> 'params' ->> 'trade'), 'job_offer/plumbing',
  'The notification says what it is about');
select is((select count(*)::int from public.notifications), 1, 'Row-level security: the plumber can read only his own row');
select is((public.my_notification_counts() ->> 'unread')::int || '/' || (public.my_notification_counts() ->> 'offers'), '1/1',
  'The counts show one unread notification and one pending offer');

-- ---------------------------------------------------------------- privacy and read state
select pg_temp.act_as('a5');
select is(jsonb_array_length(public.my_notifications()), 0, 'Someone else sees none of it');
select is(public.notifications_mark_read(array[pg_temp.nid('a2')]), 0, 'And cannot mark another person''s notification as read');
select pg_temp.act_as('a2');
select is(public.notifications_mark_read(), 1, 'A person marks his own as read');
select is((public.my_notification_counts() ->> 'unread')::int, 0, 'The unread count drops to zero');
select is(public.my_notifications() -> 0 -> 'read', 'true'::jsonb, 'It stays in the inbox, marked read');
reset role;
set local role anon;
select throws_ok($$select count(*) from public.notifications$$, '42501', null, 'Signed-out visitors cannot read notifications');
reset role;
set local role authenticated;
select pg_temp.act_as('a2');
select throws_ok($$insert into public.notifications (user_id, kind, dedupe_key) values (auth.uid(), 'job_offer', 'x')$$, '42501', null,
  'Apps cannot write notifications directly');

-- ---------------------------------------------------------------- one event, one notification
reset role;
select private.notify('00000000-0000-0000-0000-0000000000a5', 'business_status', '{}', 'test:once');
select private.notify('00000000-0000-0000-0000-0000000000a5', 'business_status', '{}', 'test:once');
select is(pg_temp.notes('a5', 'business_status'), 1, 'The same event recorded twice gives one notification');

-- ---------------------------------------------------------------- business decisions reach the shop's members
update public.shops set status = 'active' where id = '50000000-0000-0000-0000-0000000000a3';
select is(pg_temp.notes('a3', 'business_status'), 1, 'The owner is told the business was approved');
select is(pg_temp.notes('a6', 'business_status'), 1, 'So is the shop''s staff member');
select is(pg_temp.notes('a4', 'business_status') + pg_temp.notes('a1', 'business_status'), 0, 'Other businesses are not');

-- ---------------------------------------------------------------- push: only registered devices are queued
set local role authenticated;
select pg_temp.act_as('a2');
select throws_ok($$select public.register_push_token('not-a-token', 'android')$$, 'P0001', 'invalid_token', 'A malformed token is refused');
select throws_ok($$select public.register_push_token('ExponentPushToken[abcdefghijklmnopqrstuvwx]', 'web')$$, 'P0001', 'invalid_token', 'A bad platform is refused');
select lives_ok($$select public.register_push_token('ExponentPushToken[abcdefghijklmnopqrstuvwx]', 'android')$$, 'A phone is registered');
reset role;
select private.notify('00000000-0000-0000-0000-0000000000a2', 'business_status', '{"name":"x"}', 'test:push-a2');
select private.notify('00000000-0000-0000-0000-0000000000a1', 'business_status', '{"name":"x"}', 'test:push-a1');
select is(pg_temp.outbox('a2'), 1, 'A user with a registered phone gets a push queued');
select is(pg_temp.outbox('a1'), 0, 'A user without one does not');
set local role authenticated;
select pg_temp.act_as('a2');
select throws_ok($$select public.push_claim(10)$$, '42501', null, 'The apps cannot take push work: it is for the service role');
reset role;
set local role service_role;
select is(jsonb_array_length(public.push_claim(10)), 1, 'The sender takes the queued push');
select is(public.push_claim(10), '[]'::jsonb, 'A push already taken is not handed out twice');
select lives_ok($$select public.push_report(jsonb_build_array(jsonb_build_object('id', (select id from public.push_outbox order by id limit 1), 'ok', true)))$$,
  'The sender reports it delivered');
reset role;
select is((select status from public.push_outbox order by id limit 1), 'sent', 'It is marked sent');
set local role service_role;
select lives_ok($$select public.push_report(jsonb_build_array(jsonb_build_object('id', 0, 'ok', false, 'error', 'DeviceNotRegistered',
  'dead_token', 'ExponentPushToken[abcdefghijklmnopqrstuvwx]')))$$, 'The sender reports a phone that no longer exists');
reset role;
select private.notify('00000000-0000-0000-0000-0000000000a2', 'business_status', '{"name":"y"}', 'test:push-after-dead');
select is(pg_temp.outbox('a2'), 1, 'After that phone is disabled no further push is queued for it');

select * from finish();
rollback;
