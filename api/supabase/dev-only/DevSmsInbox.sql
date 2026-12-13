-- DEV PROJECT ONLY (fixzeo-dev). Never run this on fixzeo-prod.
-- It is deliberately outside migrations/ so `supabase db push` never ships it.
--
-- Until Twilio Verify is set up, the Send SMS auth hook calls private.dev_send_sms, which stores each
-- sign-in code here instead of texting it. Any phone number can sign in; read its code with:
--   select phone, otp, created_at from private.dev_sms_outbox order by id desc limit 5;
--
-- Run once against the linked dev project:
--   (from the Fixzeo.Database folder) npx supabase db query --remote --file supabase/dev-only/DevSmsInbox.sql
-- Then in the dashboard: Authentication -> Auth Hooks -> Send SMS -> Postgres function
-- private.dev_send_sms. To remove it later: disable that hook, then
--   drop function private.dev_send_sms(jsonb); drop table private.dev_sms_outbox;
-- The same objects exist locally through seed.sql.

create table if not exists private.dev_sms_outbox (
  id bigint generated always as identity primary key,
  phone text not null,
  otp text not null,
  created_at timestamptz not null default now()
);

create or replace function private.dev_send_sms(event jsonb)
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
