-- Takes away table privileges that nothing uses (security review finding R1).
--
-- Supabase gives the anon and authenticated roles every privilege on a new public table. The four
-- tables below only ever needed SELECT for signed-in users: row security has a select policy and no
-- other policy, and every change goes through a security-definer function. The extra privileges
-- were harmless to rows (row security refuses them) except TRUNCATE, which ignores row security.
-- Row access is unchanged: signed-in users keep SELECT and the same policies decide which rows.
-- anon loses SELECT too; it never saw a row (the policies are for authenticated only).
revoke all on public.sos_events, public.pro_status_events, public.pro_verifications, public.pro_verification_events
  from anon, authenticated;
grant select on public.sos_events, public.pro_status_events, public.pro_verifications, public.pro_verification_events
  to authenticated;
