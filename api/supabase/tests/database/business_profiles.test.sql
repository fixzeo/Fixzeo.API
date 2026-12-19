-- Proves one personal account can hold several businesses: an individual provider alone, an individual who adds
-- a material shop and/or an appliance repair workshop later, someone with no expert profile registering a business,
-- the one-type rule, duplicate and cap checks, and what a pending, approved or rejected business may do.
-- Users: c1 individual provider only, c2 provider who adds businesses, c3 no expert profile (material shop),
-- c4 no expert profile (workshop), c5 stranger, c6 staff.
begin;
create extension if not exists pgtap with schema extensions;
select plan(39);

insert into auth.users (id, phone, aud, role)
select ('00000000-0000-0000-0000-0000000000c' || n)::uuid, '91912340070' || n, 'authenticated', 'authenticated' from generate_series(1, 6) n;
insert into public.pros (id, full_name, trades, status, level) values
  ('00000000-0000-0000-0000-0000000000c1', 'Solo Electrician', '{electrical}', 'active', 3),
  ('00000000-0000-0000-0000-0000000000c2', 'Plumber Owner', '{plumbing}', 'active', 3);
delete from public.shops;
insert into public.pro_appliances (pro_id, appliance_type) values ('00000000-0000-0000-0000-0000000000c2', 'fridge');

create function pg_temp.act_as(who text, roles text default '') returns void language sql as $$
  select set_config('request.jwt.claims',
    format('{"sub":"00000000-0000-0000-0000-0000000000%s","role":"authenticated","app_metadata":{"roles":[%s]}}', who, roles), true);
$$;
-- a business to register: name, type, pincode
create function pg_temp.biz(n text, kind text, pin text default '500001') returns jsonb language sql as $$
  select jsonb_build_object('name', n, 'phone', '9123400701', 'address', 'Main Road, Test Town', 'pincode', pin,
    'lat', 17.38, 'lng', 78.48, 'abilities', jsonb_build_array(kind), 'owner_name', 'Owner', 'payout_upi', 'x@upi',
    'appliances', case when kind = 'workshop' then jsonb_build_array('fridge') else '[]'::jsonb end,
    'schedule', jsonb_build_array(jsonb_build_object('weekday', 1, 'opens', '09:00', 'closes', '20:00')))
$$;
create function pg_temp.sid(n text) returns uuid language sql security definer as $$ select id from public.shops where name = n order by created_at limit 1 $$;
create function pg_temp.types(u text) returns text language sql security definer as $$
  select coalesce(string_agg(array_to_string(s.abilities, '+') || ':' || s.status, ',' order by s.created_at, array_to_string(s.abilities, '+'), s.status), '')
    from public.shops s join public.shop_members m on m.shop_id = s.id
   where m.user_id = ('00000000-0000-0000-0000-0000000000' || u)::uuid and m.role = 'owner' $$;

set local role authenticated;

-- ---------------------------------------------------------------- individual only
select pg_temp.act_as('c1');
select is(jsonb_array_length(public.my_shops()), 0, 'An individual provider starts with no business');
select is((select count(*)::int from public.pros where id = '00000000-0000-0000-0000-0000000000c1'), 1, 'and has their personal provider profile');

-- ---------------------------------------------------------------- a provider adds a material shop later
select pg_temp.act_as('c2');
select lives_ok($$select public.shop_register(pg_temp.biz('Pipe Mart', 'parts'))$$, 'A provider adds a material shop to the account');
select is(pg_temp.types('c2'), 'parts:applied', 'It is a material shop, waiting for review');
-- and then a workshop
select lives_ok($$select public.shop_register(pg_temp.biz('Cool Care', 'workshop', '500002'))$$, 'The same account adds an appliance workshop');
select is(pg_temp.types('c2'), 'parts:applied,workshop:applied', 'Both businesses sit under the one account');
select is(jsonb_array_length(public.my_shops()), 2, 'and the account lists both');
select is((select count(*)::int from public.profiles where id = '00000000-0000-0000-0000-0000000000c2'), 1, 'No second personal account was made');
select is((select count(*)::int from public.pros where id = '00000000-0000-0000-0000-0000000000c2'), 1, 'and the personal provider profile is untouched');
select is((select count(distinct shop_id)::int from public.shop_members where user_id = '00000000-0000-0000-0000-0000000000c2' and role = 'owner'), 2,
  'The person owns each business as a separate record');

-- ---------------------------------------------------------------- no expert profile needed
select pg_temp.act_as('c3');
select lives_ok($$select public.shop_register(pg_temp.biz('Solo Hardware', 'parts'))$$, 'Someone with no expert profile registers a material shop');
select is((select count(*)::int from public.pros where id = '00000000-0000-0000-0000-0000000000c3'), 0, 'without becoming a provider');
select pg_temp.act_as('c4');
select lives_ok($$select public.shop_register(pg_temp.biz('Fix Workshop', 'workshop', '500003'))$$, 'and a workshop owner registers without an expert profile');

-- ---------------------------------------------------------------- one type, appliances, duplicates, cap
select pg_temp.act_as('c5');
select throws_ok($$select public.shop_register(pg_temp.biz('Both Shop', 'parts') || '{"abilities": ["parts", "workshop"]}')$$, 'P0001', 'invalid_shop',
  'A new business cannot be two types at once');
select throws_ok($$select public.shop_register(pg_temp.biz('None Shop', 'parts') || '{"abilities": []}')$$, 'P0001', 'invalid_shop', 'A business needs a type');
select throws_ok($$select public.shop_register(pg_temp.biz('Odd Shop', 'parts') || '{"abilities": ["bakery"]}')$$, 'P0001', 'invalid_shop', 'and a known one');
select throws_ok($$select public.shop_register(pg_temp.biz('Empty Workshop', 'workshop') || '{"appliances": []}')$$, 'P0001', 'workshop_needs_appliances',
  'A workshop must list the appliances it repairs');
select throws_ok($$select public.shop_register(pg_temp.biz('Pipe Mart', 'parts'))$$, 'P0001', 'duplicate_shop', 'The same business cannot be registered twice, even by another person');
select throws_ok($$select public.shop_register(pg_temp.biz('  PIPE mart ', 'parts'))$$, 'P0001', 'duplicate_shop', 'whatever its capital letters or spaces');
select lives_ok($$select public.shop_register(pg_temp.biz('Pipe Mart', 'parts', '500009'))$$, 'The same name in another pincode is a different business');
select lives_ok($$select public.shop_register(pg_temp.biz('Pipe Mart', 'workshop'))$$, 'and a workshop may share a name with a material shop');
select pg_temp.act_as('c2');
select lives_ok($$select public.shop_register(pg_temp.biz('Plumber Spares', 'parts', '500004'))$$, 'A third business is allowed');
select throws_ok($$select public.shop_register(pg_temp.biz('Fourth One', 'parts', '500005'))$$, 'P0001', 'too_many_shops', 'but not a fourth');

-- ---------------------------------------------------------------- an owner cannot make a business two-type
select throws_ok($$select public.shop_update(pg_temp.sid('Pipe Mart'), '{"abilities": ["parts", "workshop"]}')$$,
  'P0001', 'invalid_shop', 'Editing cannot turn a business into two types');
select pg_temp.act_as('c6', '"ops"');
reset role;
select pg_temp.act_as('c6', '"ops"');
update public.shops set abilities = '{parts,workshop}' where id = pg_temp.sid('Plumber Spares');
select is(pg_temp.types('c2') ~ 'parts\+workshop', true, 'Staff can still make one shop do both');
select pg_temp.act_as('c2');
update public.shops set abilities = '{parts}' where id = pg_temp.sid('Plumber Spares');
set local role authenticated;

-- ---------------------------------------------------------------- states: pending, approved, rejected
select pg_temp.act_as('c2');
select throws_ok($$select public.shop_set_stock(pg_temp.sid('Pipe Mart'), (select id from public.parts limit 1), 5000, 3)$$, 'P0001', 'invalid_step',
  'A pending business cannot manage stock yet');
select throws_ok($$select public.pro_request_link(pg_temp.sid('Cool Care'), array['fridge'])$$, 'P0001', 'not_found',
  'or take appliance bookings (it cannot be linked until approved)');
reset role;
update public.shops set status = 'active', visited_at = now(), licence_note = 'ok', owner_id_last4 = '1234', deposit_paise = 100000,
  address_proof_kind = 'licence' where id in (pg_temp.sid('Pipe Mart'), pg_temp.sid('Cool Care'));
update public.shops set status = 'rejected', note = 'Photo unclear' where name = 'Plumber Spares';
update public.shops set appliances = '{fridge}' where name = 'Cool Care';
set local role authenticated;
select pg_temp.act_as('c2');
select is(pg_temp.types('c2'), 'parts:active,parts:rejected,workshop:active', 'The account shows approved and rejected businesses with their status');
select is((select s ->> 'note' from jsonb_array_elements(public.my_shops()) s where s ->> 'name' = 'Plumber Spares'), 'Photo unclear',
  'A rejected business shows the reason');
select lives_ok($$select public.shop_set_stock(pg_temp.sid('Pipe Mart'), (select id from public.parts limit 1), 5000, 3)$$, 'An approved material shop manages its stock');
select lives_ok($$select public.pro_request_link(pg_temp.sid('Cool Care'), array['fridge'])$$, 'An approved workshop can take appliance work');
select throws_ok($$select public.shop_set_stock(pg_temp.sid('Cool Care'), (select id from public.parts limit 1), 5000, 3)$$, 'P0001', 'invalid_step',
  'A workshop has no material catalogue');
select throws_ok($$select public.shop_update(pg_temp.sid('Plumber Spares'), '{"phone": "9123400799"}')$$, 'P0001', 'invalid_step', 'A rejected business cannot be edited');
select lives_ok($$select public.shop_register(pg_temp.biz('Plumber Spares', 'parts', '500004'))$$, 'but the same business can be registered again after a rejection');

-- ---------------------------------------------------------------- one business never sees another's data
select pg_temp.act_as('c3');
select is(jsonb_array_length(public.my_shops()), 1, 'Another account sees only its own business');
select throws_ok($$select public.shop_update(pg_temp.sid('Pipe Mart'), '{"phone": "9123400798"}')$$, 'P0001', 'not_found', 'and cannot change someone else''s');
select throws_ok($$select public.shop_availability(pg_temp.sid('Pipe Mart'))$$, 'P0001', 'not_found', 'or read its hours');
select pg_temp.act_as('c2');
select is(jsonb_array_length(public.shop_availability(pg_temp.sid('Pipe Mart')) -> 'schedule'), 1, 'Each business keeps its own hours');
select is(jsonb_array_length(public.shop_availability(pg_temp.sid('Cool Care')) -> 'schedule'), 1, 'and its own hours are separate');

select * from finish();
rollback;
