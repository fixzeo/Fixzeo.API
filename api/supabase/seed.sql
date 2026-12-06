-- Local development seed. Runs on `supabase db reset` (local only, never on hosted projects).
-- Holds test-only data: the fake SMS outbox, two test pros and round-the-clock "book now".
-- The zone, services and prices are real data and live in migrations/20261209100000_launch_catalog.sql.

-- ---------------------------------------------------------------------------
-- Local "SMS": the Send SMS hook (config.jsonc) writes OTPs here instead of sending them.
-- Read the latest code with:  select phone, otp from private.dev_sms_outbox order by id desc limit 1;
-- Test numbers in config.jsonc (99999 00001-00005) always use 123456 and skip this.
-- ---------------------------------------------------------------------------
create table private.dev_sms_outbox (
  id bigint generated always as identity primary key,
  phone text not null,
  otp text not null,
  created_at timestamptz not null default now()
);

create function private.dev_send_sms(event jsonb)
returns jsonb
language plpgsql
set search_path = ''
as $$
begin
  insert into private.dev_sms_outbox (phone, otp)
  values (event -> 'user' ->> 'phone', event -> 'sms' ->> 'otp');
  return '{}'::jsonb;
end;
$$;

grant usage on schema private to supabase_auth_admin;
grant execute on function private.dev_send_sms(jsonb) to supabase_auth_admin;
grant insert on private.dev_sms_outbox to supabase_auth_admin;
revoke execute on function private.dev_send_sms(jsonb) from public, anon, authenticated;
revoke all on private.dev_sms_outbox from anon, authenticated;

-- ---------------------------------------------------------------------------
-- Two active test pros for live matching (log in to the Pro app with these test numbers,
-- OTP 123456). Local only: test numbers never exist on a hosted project.
-- ---------------------------------------------------------------------------
insert into auth.users (
  instance_id, id, aud, role, phone, phone_confirmed_at, created_at, updated_at,
  raw_app_meta_data, raw_user_meta_data,
  confirmation_token, recovery_token, email_change_token_new, email_change,
  phone_change, phone_change_token, email_change_token_current, reauthentication_token
)
select '00000000-0000-0000-0000-000000000000', gen_random_uuid(), 'authenticated', 'authenticated',
       t.phone, now(), now(), now(),
       '{"provider":"phone","providers":["phone"]}', '{}',
       '', '', '', '', '', '', '', ''
  from (values ('919999900002'), ('919999900003')) as t (phone)
 where not exists (select 1 from auth.users u where u.phone = t.phone);

update public.profiles p
   set full_name = t.name
  from (values ('+919999900002', 'Ramesh Kumar'), ('+919999900003', 'Suresh Yadav')) as t (phone, name)
 where p.phone = t.phone and p.full_name is null;

insert into public.pros (id, full_name, trades, home_zone_id, status, level)
select p.id, p.full_name, '{plumbing,electrical,carpentry,waterproofing}', (select id from public.zones where code = 'pilot-1'),
       'active', t.level
  from public.profiles p
  join (values ('+919999900002', 3), ('+919999900003', 2)) as t (phone, level) on t.phone = p.phone
on conflict (id) do nothing;

-- Local development: allow "book now" at any hour so live matching can be tried at night.
update private.settings set value = '0' where key = 'now_start_hour';
update private.settings set value = '24' where key = 'now_end_hour';
