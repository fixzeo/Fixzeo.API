-- Proves shop sign-up from the app: register, documents, submit, what an owner may change, and the
-- owner-only appliance link (only the workshop's owner links himself; staff approve).
-- Run with: npx supabase test db
begin;
create extension if not exists pgtap with schema extensions;
select plan(24);

insert into auth.users (id, phone, aud, role) values
  ('00000000-0000-0000-0000-0000000000f1', '919123400091', 'authenticated', 'authenticated'),
  ('00000000-0000-0000-0000-0000000000f2', '919123400092', 'authenticated', 'authenticated'),
  ('00000000-0000-0000-0000-0000000000f3', '919123400093', 'authenticated', 'authenticated'),
  ('00000000-0000-0000-0000-0000000000f4', '919123400094', 'authenticated', 'authenticated');
insert into public.pros (id, full_name, trades, status, level) values
  ('00000000-0000-0000-0000-0000000000f3', 'Fridge Pro', '{appliances}', 'active', 3),
  ('00000000-0000-0000-0000-0000000000f2', 'Owner Pro', '{appliances}', 'active', 3);
insert into public.pro_appliances (pro_id, appliance_type) values
  ('00000000-0000-0000-0000-0000000000f3', 'fridge'), ('00000000-0000-0000-0000-0000000000f2', 'fridge');

create function pg_temp.act_as(who text, roles text default '') returns void language sql as $$
  select set_config('request.jwt.claims',
    format('{"sub":"00000000-0000-0000-0000-0000000000%s","role":"authenticated","app_metadata":{"roles":[%s]}}', who, roles), true);
$$;
create function pg_temp.shop() returns jsonb language sql as $$
  select jsonb_build_object('name', 'ABC Hardware', 'phone', '9123400091', 'address', 'Main Road, Test Town',
    'pincode', '500001', 'lat', 17.38, 'lng', 78.48, 'abilities', jsonb_build_array('parts'),
    'owner_name', 'Asha Rao', 'email', 'abc@example.com', 'gst_no', '36ABCDE1234F1Z5', 'delivers', true,
    'service_radius_m', 6000, 'payout_upi', 'abc@upi',
    'schedule', jsonb_build_array(jsonb_build_object('weekday', 1, 'opens', '09:00', 'closes', '20:00')),
    'pincodes', jsonb_build_array('500001', '500002'))
$$;

create function pg_temp.shop_id() returns uuid language sql security definer as $$
  select id from public.shops where name = 'ABC Hardware' $$;
create function pg_temp.link_id() returns uuid language sql security definer as $$
  select id from public.shop_links limit 1 $$;
create function pg_temp.doc_id(k text) returns uuid language sql security definer as $$
  select id from public.shop_documents where kind = k limit 1 $$;

set local role authenticated;
select pg_temp.act_as('f1');

select lives_ok($$select public.shop_register(pg_temp.shop())$$, 'An owner registers a shop');
select is((select status || '/' || self_registered::text from public.shops where name = 'ABC Hardware'), 'applied/true',
  'It starts as applied and self-registered');
select is((select role from public.shop_members where user_id = '00000000-0000-0000-0000-0000000000f1'), 'owner',
  'The registering user is the owner');
select is(jsonb_array_length(public.my_shops() -> 0 -> 'pincodes'), 2, 'Coverage pincodes were saved');
select is((public.my_shops() -> 0 ->> 'service_radius_m')::int, 6000, 'The coverage radius was saved');
select throws_ok($$select public.shop_register(pg_temp.shop() || '{"phone": "123", "name": "Other Hardware"}')$$, 'P0001', 'invalid_shop',
  'A bad phone number is refused');
select throws_ok($$select public.shop_register(pg_temp.shop() || '{"gst_no": "nope", "name": "Third Hardware"}')$$, 'P0001', 'invalid_shop',
  'A bad GST number is refused');

-- submit needs the papers
select throws_ok($$select public.shop_submit((public.my_shops() -> 0 ->> 'id')::uuid)$$, 'P0001', 'documents_missing',
  'Submitting without documents is refused');
select throws_ok(
  $$select public.shop_add_document((public.my_shops() -> 0 ->> 'id')::uuid, 'licence', 'someone-else/file.jpg')$$,
  'P0001', 'invalid_document', 'A document must sit in the shop''s own folder');
select lives_ok($$
  select public.shop_add_document(s, k, s::text || '/' || k || '.jpg')
    from (select (public.my_shops() -> 0 ->> 'id')::uuid as s) x,
         unnest(array['id_proof', 'address_proof', 'shopfront']) k$$, 'The three basic documents are added');
select lives_ok($$select public.shop_submit((public.my_shops() -> 0 ->> 'id')::uuid)$$, 'It can be submitted now');
select isnt((select submitted_at from public.shops where name = 'ABC Hardware'), null, 'The submit time is recorded');

-- someone else cannot touch it
select pg_temp.act_as('f4');
select is(public.my_shops(), '[]'::jsonb, 'A stranger sees no shops');
select throws_ok($$select public.shop_update(pg_temp.shop_id(), '{"phone": "9123400099"}')$$,
  'P0001', 'not_found', 'A stranger cannot change the shop');

-- staff review a document
select pg_temp.act_as('f4', '"ops"');
select lives_ok($$select public.staff_review_document(
  pg_temp.doc_id('shopfront'), 'rejected', 'Photo is blurred')$$, 'Staff reject a document with a note');
select throws_ok($$select public.staff_review_document(
  pg_temp.doc_id('id_proof'), 'rejected')$$,
  'P0001', 'invalid_step', 'A rejection needs a note');

-- once active, only day-to-day fields may change (set by staff in the real flow)
reset role;
update public.shops set status = 'active', appliances = '{fridge}', abilities = '{parts,workshop}' where name = 'ABC Hardware';
set local role authenticated;
select pg_temp.act_as('f1');
select throws_ok($$select public.shop_update((public.my_shops() -> 0 ->> 'id')::uuid, '{"name": "New Name"}')$$,
  'P0001', 'invalid_step', 'An active shop cannot rename itself');
select throws_ok($$select public.shop_update((public.my_shops() -> 0 ->> 'id')::uuid, '{"payout_upi": "other@upi"}')$$,
  'P0001', 'invalid_step', 'An active shop cannot change its payout details itself');
select lives_ok($$select public.shop_update((public.my_shops() -> 0 ->> 'id')::uuid, '{"phone": "9123400077", "delivers": false}')$$,
  'An active shop can change its phone and delivery');

-- appliance repair is for the owner of the workshop only
select pg_temp.act_as('f3');
select is(jsonb_array_length(public.pro_appliance_setup() -> 'shops'), 0, 'An expert is not offered workshops he does not own');
select throws_ok($$select public.pro_request_link(pg_temp.shop_id(), array['fridge'])$$,
  'P0001', 'not_owner', 'An expert cannot link to a workshop he does not own');
reset role;
update public.shop_members set user_id = '00000000-0000-0000-0000-0000000000f3' where shop_id = pg_temp.shop_id() and role = 'owner';
set local role authenticated;
select pg_temp.act_as('f3');
select is(jsonb_array_length(public.pro_appliance_setup() -> 'shops'), 1, 'An owner is offered his own workshop');
select lives_ok($$select public.pro_request_link(pg_temp.shop_id(), array['fridge'])$$,
  'The owner links himself to his workshop');
select pg_temp.act_as('f4', '"ops"');
select lives_ok($$select public.staff_decide_link(pg_temp.link_id(), 'approved')$$,
  'Staff approve the link, and no one else needs to');

select * from finish();
rollback;
