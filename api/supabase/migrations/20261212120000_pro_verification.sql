-- Pro verification: every pro must pass four checks before staff can make them active.
--
--   identity   - ID document checked. The pro gives only the document type and its last 4
--                characters, and consents; staff (later a KYC provider) confirm it. Full ID
--                numbers and ID card images are never stored.
--   selfie     - live photo taken in the Pro app. Once staff pass it, it becomes the photo
--                customers see before the pro arrives.
--   background - criminal / court record or police verification, recorded by staff.
--   skill      - practical skill test, recorded by staff.
--
-- Photos live in the private "pro-photos" bucket under <pro id>/. A pro uploads only into
-- their own folder; staff can view all; a customer can view only the approved photo of a pro
-- assigned to one of their bookings.

create type public.verification_check as enum ('identity', 'selfie', 'background', 'skill');
create type public.verification_status as enum ('submitted', 'passed', 'failed');

-- Current state of each check (one row per pro and check).
create table public.pro_verifications (
  pro_id uuid not null references public.pros (id) on delete cascade,
  check_type public.verification_check not null,
  status public.verification_status not null default 'submitted',
  id_document text check (id_document in ('aadhaar', 'pan', 'driving_licence', 'voter_id', 'passport')),
  id_last4 text check (id_last4 ~ '^[0-9A-Z]{4}$'),
  photo_path text check (char_length(photo_path) <= 300),
  provider text check (char_length(provider) <= 80),
  provider_ref text check (char_length(provider_ref) <= 120),
  note text check (char_length(note) <= 500),
  consent_at timestamptz,
  submitted_at timestamptz not null default now(),
  reviewed_at timestamptz,
  reviewed_by uuid references public.profiles (id),
  expires_at timestamptz,
  primary key (pro_id, check_type),
  constraint pro_verifications_identity_fields check (
    check_type <> 'identity' or (id_document is not null and id_last4 is not null and consent_at is not null)
  ),
  constraint pro_verifications_selfie_photo check (check_type <> 'selfie' or photo_path is not null)
);

-- Every submission and decision, for accountability.
create table public.pro_verification_events (
  id uuid primary key default gen_random_uuid(),
  pro_id uuid not null references public.pros (id) on delete cascade,
  check_type public.verification_check not null,
  status public.verification_status not null,
  note text check (char_length(note) <= 500),
  changed_by uuid not null references public.profiles (id),
  created_at timestamptz not null default now()
);
create index pro_verification_events_pro_idx on public.pro_verification_events (pro_id, created_at desc);

alter table public.pro_verifications enable row level security;
alter table public.pro_verification_events enable row level security;
create policy "Pros read own checks; staff read all" on public.pro_verifications
  for select to authenticated using (pro_id = (select auth.uid()) or (select private.is_staff()));
create policy "Staff read check history" on public.pro_verification_events
  for select to authenticated using ((select private.is_staff()));
-- Reviewer and provider details are for staff only (they read them through staff_pros).
grant select (pro_id, check_type, status, id_document, id_last4, note, submitted_at, reviewed_at, expires_at)
  on public.pro_verifications to authenticated;
grant select on public.pro_verification_events to authenticated;

-- The photo customers see: set by the server when staff pass the selfie check.
alter table public.pros add column photo_path text check (char_length(photo_path) <= 300);

-- ---------------------------------------------------------------------------
-- Helpers
-- ---------------------------------------------------------------------------

-- All four checks passed and none has expired.
create function private.pro_is_verified(p_pro uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select count(*) = 4
    from public.pro_verifications v
   where v.pro_id = p_pro
     and v.status = 'passed'
     and (v.expires_at is null or v.expires_at > now());
$$;
revoke all on function private.pro_is_verified(uuid) from public, anon, authenticated;

-- Storage rule: may the signed-in person read this pro photo?
create function private.can_read_pro_photo(p_name text)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select private.is_staff()
      or split_part(p_name, '/', 1) = (select auth.uid())::text
      or exists (
           select 1
             from public.jobs j
             join public.cases c on c.id = j.case_id
             join public.pros p on p.id = j.pro_id
            where c.customer_id = (select auth.uid())
              and p.photo_path = p_name
         );
$$;
revoke all on function private.can_read_pro_photo(text) from public, anon;
grant execute on function private.can_read_pro_photo(text) to authenticated;

-- ---------------------------------------------------------------------------
-- Photo storage
-- ---------------------------------------------------------------------------

insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('pro-photos', 'pro-photos', false, 5242880, array['image/jpeg', 'image/png', 'image/webp'])
on conflict (id) do nothing;

create policy "Pros upload photos into their own folder" on storage.objects
  for insert to authenticated
  with check (
    bucket_id = 'pro-photos'
    and (storage.foldername(name))[1] = (select auth.uid())::text
    and exists (select 1 from public.pros where id = (select auth.uid()))
  );
create policy "Read pro photos you are allowed to see" on storage.objects
  for select to authenticated
  using (bucket_id = 'pro-photos' and (select private.can_read_pro_photo(name)));

-- ---------------------------------------------------------------------------
-- Pro side
-- ---------------------------------------------------------------------------

-- Send ID details for review. Allowed again after a failed check, not after a pass.
create function public.submit_identity(p_document text, p_last4 text, p_consent boolean)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_last4 text := upper(btrim(coalesce(p_last4, '')));
begin
  if not exists (select 1 from public.pros where id = auth.uid()) then
    raise exception using errcode = 'P0001', message = 'not_a_pro';
  end if;
  if p_consent is not true then
    raise exception using errcode = 'P0001', message = 'consent_required';
  end if;
  if p_document is null or p_document not in ('aadhaar', 'pan', 'driving_licence', 'voter_id', 'passport') then
    raise exception using errcode = 'P0001', message = 'invalid_document';
  end if;
  if v_last4 !~ '^[0-9A-Z]{4}$' then
    raise exception using errcode = 'P0001', message = 'invalid_last4';
  end if;
  if exists (select 1 from public.pro_verifications
              where pro_id = auth.uid() and check_type = 'identity' and status = 'passed') then
    raise exception using errcode = 'P0001', message = 'check_already_passed';
  end if;

  insert into public.pro_verifications (pro_id, check_type, status, id_document, id_last4, consent_at, submitted_at)
  values (auth.uid(), 'identity', 'submitted', p_document, v_last4, now(), now())
  on conflict (pro_id, check_type) do update
     set status = 'submitted', id_document = excluded.id_document, id_last4 = excluded.id_last4,
         consent_at = excluded.consent_at, submitted_at = excluded.submitted_at, note = null,
         reviewed_at = null, reviewed_by = null, provider = null, provider_ref = null, expires_at = null;
  insert into public.pro_verification_events (pro_id, check_type, status, changed_by)
  values (auth.uid(), 'identity', 'submitted', auth.uid());
end;
$$;

-- Send a selfie the app has just uploaded to pro-photos/<pro id>/. A new selfie can replace a
-- failed or pending one, or a passed one (the new photo is then reviewed before customers see it).
create function public.submit_selfie(p_path text)
returns void
language plpgsql
security definer
set search_path = ''
as $$
begin
  if not exists (select 1 from public.pros where id = auth.uid()) then
    raise exception using errcode = 'P0001', message = 'not_a_pro';
  end if;
  if p_path is null or split_part(p_path, '/', 1) <> auth.uid()::text
     or not exists (select 1 from storage.objects where bucket_id = 'pro-photos' and name = p_path) then
    raise exception using errcode = 'P0001', message = 'photo_not_found';
  end if;

  insert into public.pro_verifications (pro_id, check_type, status, photo_path, submitted_at)
  values (auth.uid(), 'selfie', 'submitted', p_path, now())
  on conflict (pro_id, check_type) do update
     set status = 'submitted', photo_path = excluded.photo_path, submitted_at = excluded.submitted_at,
         note = null, reviewed_at = null, reviewed_by = null, expires_at = null;
  insert into public.pro_verification_events (pro_id, check_type, status, changed_by)
  values (auth.uid(), 'selfie', 'submitted', auth.uid());
end;
$$;

-- ---------------------------------------------------------------------------
-- Staff side
-- ---------------------------------------------------------------------------

-- Pass or fail a check. Identity and selfie need the pro's submission first; background and
-- skill are recorded by staff directly. Failing needs a reason the pro will see. Passing the
-- selfie makes it the photo customers see; failing the current photo removes it.
-- p_valid_months sets when the check must be done again (background: 24 months by default).
create function public.staff_review_check(
  p_pro uuid,
  p_check public.verification_check,
  p_status public.verification_status,
  p_note text default null,
  p_provider text default null,
  p_provider_ref text default null,
  p_valid_months integer default null
)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_note text := nullif(btrim(p_note), '');
  v_row public.pro_verifications;
  v_months integer := coalesce(p_valid_months, case when p_check = 'background' then 24 end);
begin
  if not private.is_staff() then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  if not exists (select 1 from public.pros where id = p_pro) then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  if p_status not in ('passed', 'failed') then
    raise exception using errcode = 'P0001', message = 'invalid_status';
  end if;
  if p_status = 'failed' and (v_note is null or char_length(v_note) < 3) then
    raise exception using errcode = 'P0001', message = 'reason_required';
  end if;
  if char_length(v_note) > 500 then
    raise exception using errcode = 'P0001', message = 'note_too_long';
  end if;
  if v_months is not null and (v_months < 1 or v_months > 60) then
    raise exception using errcode = 'P0001', message = 'invalid_validity';
  end if;

  select * into v_row from public.pro_verifications where pro_id = p_pro and check_type = p_check for update;
  if p_check in ('identity', 'selfie') and not found then
    raise exception using errcode = 'P0001', message = 'nothing_submitted';
  end if;

  insert into public.pro_verifications (pro_id, check_type, status, provider, provider_ref, note, submitted_at, reviewed_at, reviewed_by, expires_at)
  values (p_pro, p_check, p_status, nullif(btrim(p_provider), ''), nullif(btrim(p_provider_ref), ''), v_note, now(), now(), auth.uid(),
          case when p_status = 'passed' and v_months is not null then now() + make_interval(months => v_months) end)
  on conflict (pro_id, check_type) do update
     set status = excluded.status,
         provider = coalesce(excluded.provider, public.pro_verifications.provider),
         provider_ref = coalesce(excluded.provider_ref, public.pro_verifications.provider_ref),
         note = excluded.note,
         reviewed_at = excluded.reviewed_at,
         reviewed_by = excluded.reviewed_by,
         expires_at = excluded.expires_at;

  if p_check = 'selfie' then
    update public.pros
       set photo_path = case when p_status = 'passed' then v_row.photo_path
                             when photo_path = v_row.photo_path then null
                             else photo_path end
     where id = p_pro;
  end if;

  insert into public.pro_verification_events (pro_id, check_type, status, note, changed_by)
  values (p_pro, p_check, p_status, v_note, auth.uid());
end;
$$;

-- The customer's live booking also shows the pro's approved photo and whether every check passed.
create or replace function public.booking_live_status(p_case_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_job public.jobs;
  v_result jsonb;
  v_limit interval := make_interval(mins => (select value::int from private.settings where key = 'now_search_minutes'));
begin
  if not exists (select 1 from public.cases where id = p_case_id and customer_id = auth.uid()) then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;

  select * into v_job from public.jobs
   where case_id = p_case_id
   order by (status = 'cancelled'), created_at desc
   limit 1;
  if not found then
    return null;
  end if;

  if v_job.status = 'requested' then
    perform private.match_job(v_job.id);
  end if;

  select jsonb_build_object(
           'job_id', j.id,
           'status', j.status,
           'search_started_at', j.search_started_at,
           'pros_alerted', (select count(*) from public.job_offers o where o.job_id = j.id),
           'accepted_at', j.accepted_at,
           'en_route_at', j.en_route_at,
           'arrived_at', j.arrived_at,
           'started_at', j.started_at,
           'work_done_at', j.work_done_at,
           'start_code', case when j.status in ('accepted', 'en_route', 'arrived') then j.start_code end,
           'pro', case when p.id is null then null else jsonb_build_object(
                    'name', p.full_name,
                    'level', p.level,
                    'jobs_done', (select count(*) from public.jobs d where d.pro_id = p.id and d.status in ('work_done', 'paid', 'closed')),
                    'photo_path', p.photo_path,
                    'verified', private.pro_is_verified(p.id)
                  ) end,
           'visit_no', j.visit_no,
           'next_visit_start', j.next_visit_start,
           'next_visit_end', j.next_visit_end,
           'late', j.status = 'accepted' and j.next_visit_start is not null
                   and now() > j.next_visit_start + interval '30 minutes',
           'search_expired', j.status = 'requested' and c.requested_now and j.next_visit_start is null
                             and now() - j.search_started_at > v_limit
                             and not exists (select 1 from public.job_offers o where o.job_id = j.id and o.status = 'pending'),
           'extension', (select jsonb_build_object(
                           'id', e.id, 'reason', e.reason, 'done', e.done_note, 'left', e.left_note,
                           'slot_start', e.slot_start, 'slot_end', e.slot_end)
                           from public.job_extensions e
                          where e.job_id = j.id and e.for_visit = j.visit_no and e.status = 'pending'
                            and j.status = 'started')
         )
    into v_result
    from public.jobs j
    join public.cases c on c.id = j.case_id
    left join public.pros p on p.id = j.pro_id
   where j.id = v_job.id;
  return v_result;
end;
$$;

-- staff_pros gains each pro's checks and photo, so staff can review from the list.
drop function public.staff_pros(public.pro_status);
create function public.staff_pros(p_status public.pro_status default null)
returns table (
  id uuid,
  full_name text,
  phone text,
  trades public.trade[],
  status public.pro_status,
  level smallint,
  is_online boolean,
  created_at timestamptz,
  jobs_done bigint,
  live_job boolean,
  last_note text,
  last_changed_at timestamptz,
  photo_path text,
  verified boolean,
  checks jsonb
)
language plpgsql
stable
security definer
set search_path = ''
as $$
begin
  if not private.is_staff() then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  return query
  select p.id, p.full_name, pr.phone, p.trades, p.status, p.level, p.is_online, p.created_at,
         (select count(*) from public.jobs j where j.pro_id = p.id and j.status in ('work_done', 'paid', 'closed')),
         exists (select 1 from public.jobs j where j.pro_id = p.id and j.status in ('accepted', 'en_route', 'arrived', 'started')),
         e.note, e.created_at,
         p.photo_path,
         private.pro_is_verified(p.id),
         coalesce((select jsonb_agg(jsonb_build_object(
                     'check', v.check_type, 'status', v.status, 'id_document', v.id_document,
                     'id_last4', v.id_last4, 'photo_path', v.photo_path, 'provider', v.provider,
                     'provider_ref', v.provider_ref, 'note', v.note, 'submitted_at', v.submitted_at,
                     'reviewed_at', v.reviewed_at, 'expires_at', v.expires_at) order by v.check_type)
                     from public.pro_verifications v where v.pro_id = p.id), '[]'::jsonb)
    from public.pros p
    left join public.profiles pr on pr.id = p.id
    left join lateral (
      select ev.note, ev.created_at from public.pro_status_events ev
       where ev.pro_id = p.id order by ev.created_at desc limit 1
    ) e on true
   where p_status is null or p.status = p_status
   order by (p.status in ('applied', 'verifying', 'training')) desc, p.created_at desc
   limit 500;
end;
$$;

-- Same steps as before, plus: a pro can be made active only when all four checks have passed.
create or replace function public.staff_set_pro_status(p_id uuid, p_status public.pro_status, p_note text default null)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_from public.pro_status;
  v_note text := nullif(btrim(p_note), '');
begin
  if not private.is_staff() then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  select status into v_from from public.pros where id = p_id for update;
  if not found then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  if v_from = p_status then
    return;
  end if;
  if not (
       (v_from = 'applied' and p_status in ('verifying', 'training', 'active', 'rejected'))
    or (v_from = 'verifying' and p_status in ('training', 'active', 'rejected'))
    or (v_from = 'training' and p_status in ('active', 'rejected'))
    or (v_from = 'active' and p_status in ('paused', 'suspended'))
    or (v_from = 'paused' and p_status in ('active', 'suspended'))
    or (v_from = 'suspended' and p_status in ('active', 'rejected'))
    or (v_from = 'rejected' and p_status = 'applied')
  ) then
    raise exception using errcode = 'P0001', message = 'status_change_not_allowed';
  end if;
  if p_status = 'active' and not private.pro_is_verified(p_id) then
    raise exception using errcode = 'P0001', message = 'checks_incomplete';
  end if;
  if p_status in ('rejected', 'paused', 'suspended') then
    if v_note is null or char_length(v_note) < 3 then
      raise exception using errcode = 'P0001', message = 'reason_required';
    end if;
    if exists (select 1 from public.jobs where pro_id = p_id and status in ('accepted', 'en_route', 'arrived', 'started')) then
      raise exception using errcode = 'P0001', message = 'pro_has_live_job';
    end if;
  end if;
  if char_length(v_note) > 500 then
    raise exception using errcode = 'P0001', message = 'note_too_long';
  end if;

  update public.pros
     set status = p_status,
         is_online = case when p_status = 'active' then is_online else false end
   where id = p_id;
  insert into public.pro_status_events (pro_id, from_status, to_status, note, changed_by)
  values (p_id, v_from, p_status, v_note, auth.uid());
end;
$$;

revoke all on function public.submit_identity(text, text, boolean) from public, anon;
revoke all on function public.submit_selfie(text) from public, anon;
revoke all on function public.staff_review_check(uuid, public.verification_check, public.verification_status, text, text, text, integer) from public, anon;
revoke all on function public.staff_pros(public.pro_status) from public, anon;
grant execute on function public.submit_identity(text, text, boolean) to authenticated;
grant execute on function public.submit_selfie(text) to authenticated;
grant execute on function public.staff_review_check(uuid, public.verification_check, public.verification_status, text, text, text, integer) to authenticated;
grant execute on function public.staff_pros(public.pro_status) to authenticated;
