-- Proves who holds which table privileges, so a new table cannot quietly ship with Supabase's defaults.
-- Run with: npx supabase test db
begin;
create extension if not exists pgtap with schema extensions;
select plan(14);

insert into auth.users (id, phone, aud, role) values
  ('00000000-0000-0000-0000-0000000000a1', '919123400101', 'authenticated', 'authenticated'),
  ('00000000-0000-0000-0000-0000000000a2', '919123400102', 'authenticated', 'authenticated');

-- ---------------------------------------------------------------- the whole schema (as postgres)
select is(
  (select count(*)::int from pg_class c join pg_namespace n on n.oid = c.relnamespace
    where n.nspname = 'public' and c.relkind in ('r', 'p') and not c.relrowsecurity),
  0, 'Every public table has row security on'
);

select is_empty(
  $$select c.relname from pg_class c join pg_namespace n on n.oid = c.relnamespace
     where n.nspname = 'public' and c.relkind in ('r', 'p')
       and has_table_privilege('anon', c.oid, 'SELECT')
       and c.relname not in ('appliance_types', 'rate_card', 'service_categories', 'services', 'zones')$$,
  'anon can read only the public catalogue tables'
);

select is_empty(
  $$select c.relname from pg_class c join pg_namespace n on n.oid = c.relnamespace
     where n.nspname = 'public' and c.relkind in ('r', 'p')
       and has_table_privilege('anon', c.oid, 'INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER')$$,
  'anon can change nothing and hold no structural privilege on any table'
);

select is_empty(
  $$select c.relname from pg_class c join pg_namespace n on n.oid = c.relnamespace
     where n.nspname = 'public' and c.relkind in ('r', 'p')
       and has_table_privilege('authenticated', c.oid, 'TRUNCATE,REFERENCES,TRIGGER')$$,
  'Signed-in users hold no TRUNCATE, REFERENCES or TRIGGER privilege on any table'
);

select is_empty(
  $$select c.relname, p.priv
      from pg_class c join pg_namespace n on n.oid = c.relnamespace
      cross join (values ('INSERT'), ('UPDATE'), ('DELETE')) p(priv)
     where n.nspname = 'public' and c.relkind in ('r', 'p')
       and has_table_privilege('authenticated', c.oid, p.priv)
       and not exists (select 1 from pg_policies pol
                        where pol.schemaname = 'public' and pol.tablename = c.relname
                          and (pol.cmd = 'ALL' or pol.cmd = p.priv)
                          and pol.roles && array['authenticated', 'public']::name[])$$,
  'Signed-in users hold a write privilege only where a policy can allow that write'
);

-- ---------------------------------------------------------------- anonymous visitor
set local role anon;
select set_config('request.jwt.claims', '{"role":"anon"}', true);
select throws_ok('select * from public.sos_events', '42501', null, 'Anonymous visitors cannot read SOS events');
select throws_ok('select * from public.part_rate_card', '42501', null, 'Anonymous visitors cannot read part prices');

-- ---------------------------------------------------------------- customer (not staff)
reset role;
set local role authenticated;
select set_config('request.jwt.claims',
  '{"sub":"00000000-0000-0000-0000-0000000000a1","role":"authenticated","app_metadata":{}}', true);

select throws_ok('truncate public.sos_events', '42501', null, 'A signed-in user cannot truncate SOS events');
select throws_ok('truncate public.pro_verifications', '42501', null, 'A signed-in user cannot truncate expert checks');
select lives_ok('select * from public.sos_events', 'A signed-in user can still query SOS events (own rows only)');
select is((select count(*)::int from public.part_rate_card), 0, 'A customer cannot read the parts price list');
select is((select count(*)::int from public.service_materials), 0, 'A customer cannot read the service material list');

-- ---------------------------------------------------------------- staff (ops)
reset role;
set local role authenticated;
select set_config('request.jwt.claims',
  '{"sub":"00000000-0000-0000-0000-0000000000a2","role":"authenticated","app_metadata":{"roles":["ops"]}}', true);

select ok((select count(*) from public.part_rate_card) > 0, 'Staff can read the parts price list');
select ok((select count(*) from public.service_materials) > 0, 'Staff can read the service material list');

select * from finish();
rollback;
