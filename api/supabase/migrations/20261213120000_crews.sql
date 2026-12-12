-- Crews: a leader and the Fixzeo pros who work with him.
--
-- Everyone in a crew is a registered Fixzeo pro who passed the same four checks (ID, selfie,
-- background, skill). There are no workers without the app.
--
-- A crew is one leader (an active pro) and up to 20 members. The leader invites members by phone;
-- they accept in their own app. A pro is in at most one crew (as leader or member).
--
-- Jobs still go to one expert: the leader gets the alert and accepts, as before. Then, for a job
-- he holds, the leader can ask a member:
--   join     - "come with me": the member goes along as a partner (up to 3 per job). The leader
--              stays responsible, drives the steps and is paid for the job; he pays his partners
--              himself, as today. The customer sees every person who comes, each verified.
--   transfer - "take this job": the job moves to the member (jobs.pro_id), with the normal code,
--              tracking, steps and payout. jobs.crew_id remembers the crew. The member can hand it
--              back ("Can't go") until he sets off.
-- The member must accept each request in his own app; until then nothing changes.
--
-- Every request, answer and change is kept in crew_job_events.
-- Apps read crew data only through the functions below; the tables have no direct grants.

-- ---------------------------------------------------------------------------
-- Schema
-- ---------------------------------------------------------------------------
create table public.crews (
  id uuid primary key default gen_random_uuid(),
  leader_id uuid not null unique references public.pros (id) on delete cascade,
  name text not null check (char_length(name) between 2 and 60),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create trigger crews_updated_at before update on public.crews
  for each row execute function private.set_updated_at();

create table public.crew_members (
  crew_id uuid not null references public.crews (id) on delete cascade,
  pro_id uuid not null references public.pros (id) on delete cascade,
  status text not null default 'active' check (status in ('active', 'left', 'removed')),
  joined_at timestamptz not null default now(),
  ended_at timestamptz,
  primary key (crew_id, pro_id)
);
create unique index crew_members_one_crew on public.crew_members (pro_id) where status = 'active';

create table public.crew_invites (
  id uuid primary key default gen_random_uuid(),
  crew_id uuid not null references public.crews (id) on delete cascade,
  phone text not null check (phone ~ '^\+91[6-9][0-9]{9}$'),
  status text not null default 'pending' check (status in ('pending', 'accepted', 'declined', 'cancelled')),
  created_at timestamptz not null default now(),
  decided_at timestamptz
);
create unique index crew_invites_one_pending on public.crew_invites (crew_id, phone) where status = 'pending';
create index crew_invites_phone on public.crew_invites (phone) where status = 'pending';

-- A leader's request to a member about one job. The member answers in his own app.
create table public.crew_job_requests (
  id uuid primary key default gen_random_uuid(),
  job_id uuid not null references public.jobs (id) on delete cascade,
  crew_id uuid not null references public.crews (id) on delete cascade,
  from_pro uuid not null references public.pros (id),
  to_pro uuid not null references public.pros (id),
  kind text not null check (kind in ('join', 'transfer')),
  status text not null default 'pending' check (status in ('pending', 'accepted', 'declined', 'cancelled')),
  created_at timestamptz not null default now(),
  decided_at timestamptz
);
create unique index crew_job_requests_one_pending on public.crew_job_requests (job_id, to_pro) where status = 'pending';
create index crew_job_requests_to on public.crew_job_requests (to_pro) where status = 'pending';

-- Members going along on a job (the job's own expert is jobs.pro_id).
create table public.job_partners (
  job_id uuid not null references public.jobs (id) on delete cascade,
  pro_id uuid not null references public.pros (id),
  crew_id uuid references public.crews (id) on delete set null,
  status text not null default 'active' check (status in ('active', 'left', 'removed')),
  added_at timestamptz not null default now(),
  ended_at timestamptz,
  primary key (job_id, pro_id)
);
create index job_partners_pro on public.job_partners (pro_id) where status = 'active';

create table public.crew_job_events (
  id uuid primary key default gen_random_uuid(),
  job_id uuid not null references public.jobs (id) on delete cascade,
  crew_id uuid references public.crews (id) on delete set null,
  actor uuid references public.profiles (id),
  kind text not null check (kind in ('asked_join', 'asked_transfer', 'declined', 'cancelled', 'joined',
                                     'transferred', 'handed_back', 'partner_left', 'partner_removed')),
  pro_id uuid references public.pros (id),
  created_at timestamptz not null default now()
);
create index crew_job_events_job on public.crew_job_events (job_id, created_at);

alter table public.jobs add column crew_id uuid references public.crews (id);
create index jobs_crew_idx on public.jobs (crew_id, status) where crew_id is not null;

alter table public.crews enable row level security;
alter table public.crew_members enable row level security;
alter table public.crew_invites enable row level security;
alter table public.crew_job_requests enable row level security;
alter table public.job_partners enable row level security;
alter table public.crew_job_events enable row level security;
revoke all on public.crews, public.crew_members, public.crew_invites, public.crew_job_requests,
  public.job_partners, public.crew_job_events from anon, authenticated;

-- ---------------------------------------------------------------------------
-- Private helpers
-- ---------------------------------------------------------------------------

-- '98765 43210', '+91 98765-43210', '919876543210' -> '+919876543210'; anything else -> null.
create function private.normalize_phone(p_phone text)
returns text
language sql
immutable
set search_path = ''
as $$
  select case
           when d ~ '^[6-9][0-9]{9}$' then '+91' || d
           when d ~ '^91[6-9][0-9]{9}$' then '+' || d
         end
    from (select regexp_replace(coalesce(p_phone, ''), '[^0-9]', '', 'g') as d) x;
$$;

-- The crew the signed-in person leads, or null.
create function private.my_led_crew()
returns uuid
language sql
stable
security definer
set search_path = ''
as $$
  select id from public.crews where leader_id = auth.uid();
$$;

-- Is this pro free for a job at this slot (null slot = now)? Same rule as matching: no live visit,
-- and no other booked visit at the same slot, as the job's expert or as a partner.
create function private.pro_free(p_pro uuid, p_job uuid, p_slot timestamptz)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select not exists (
    select 1 from public.jobs j join public.cases c on c.id = j.case_id
     where j.id is distinct from p_job
       and (j.pro_id = p_pro
            or exists (select 1 from public.job_partners jp
                        where jp.job_id = j.id and jp.pro_id = p_pro and jp.status = 'active'))
       and (j.status in ('en_route', 'arrived', 'started')
            or (j.status = 'accepted'
                and coalesce(j.next_visit_start, case when c.requested_now then null else c.slot_start end)
                    is not distinct from p_slot))
  );
$$;

-- A member leaves or is removed: his booked jobs from the crew go back to the leader, he stops
-- going along on the crew's jobs that have not set off, and open requests to him are cancelled.
create function private.crew_member_gone(p_crew uuid, p_member uuid)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_leader uuid := (select leader_id from public.crews where id = p_crew);
  v_job record;
begin
  for v_job in
    select id from public.jobs where crew_id = p_crew and pro_id = p_member and status = 'accepted' for update
  loop
    update public.jobs set pro_id = v_leader where id = v_job.id;
    insert into public.crew_job_events (job_id, crew_id, actor, kind, pro_id)
    values (v_job.id, p_crew, auth.uid(), 'handed_back', p_member);
  end loop;
  for v_job in
    select jp.job_id from public.job_partners jp join public.jobs j on j.id = jp.job_id
     where jp.crew_id = p_crew and jp.pro_id = p_member and jp.status = 'active' and j.status = 'accepted'
  loop
    update public.job_partners set status = 'removed', ended_at = now()
     where job_id = v_job.job_id and pro_id = p_member;
    insert into public.crew_job_events (job_id, crew_id, actor, kind, pro_id)
    values (v_job.job_id, p_crew, auth.uid(), 'partner_removed', p_member);
  end loop;
  update public.crew_job_requests set status = 'cancelled', decided_at = now()
   where crew_id = p_crew and to_pro = p_member and status = 'pending';
end;
$$;

revoke all on function private.normalize_phone(text), private.my_led_crew(),
  private.pro_free(uuid, uuid, timestamptz), private.crew_member_gone(uuid, uuid)
from public, anon, authenticated;

-- Pro photos: also the customer's partners on his jobs, and a leader's members.
create or replace function private.can_read_pro_photo(p_name text)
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
         )
      or exists (
           select 1
             from public.jobs j
             join public.cases c on c.id = j.case_id
             join public.job_partners jp on jp.job_id = j.id and jp.status = 'active'
             join public.pros p on p.id = jp.pro_id
            where c.customer_id = (select auth.uid())
              and p.photo_path = p_name
         )
      or exists (
           select 1
             from public.crews cr
             join public.crew_members m on m.crew_id = cr.id and m.status = 'active'
             join public.pros p on p.id = m.pro_id
            where cr.leader_id = (select auth.uid())
              and p.photo_path = p_name
         );
$$;

-- ---------------------------------------------------------------------------
-- Crew and members
-- ---------------------------------------------------------------------------

-- Start a crew. Errors: not_active, in_a_crew, crew_exists, invalid_name.
create function public.crew_create(p_name text)
returns uuid
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_name text := btrim(coalesce(p_name, ''));
  v_id uuid;
begin
  -- Lock this pro so joining and starting a crew can't both pass at once.
  perform 1 from public.pros where id = auth.uid() for update;
  if not exists (select 1 from public.pros where id = auth.uid() and status = 'active') then
    raise exception using errcode = 'P0001', message = 'not_active';
  end if;
  if exists (select 1 from public.crews where leader_id = auth.uid()) then
    raise exception using errcode = 'P0001', message = 'crew_exists';
  end if;
  if exists (select 1 from public.crew_members where pro_id = auth.uid() and status = 'active') then
    raise exception using errcode = 'P0001', message = 'in_a_crew';
  end if;
  if char_length(v_name) not between 2 and 60 then
    raise exception using errcode = 'P0001', message = 'invalid_name';
  end if;
  insert into public.crews (leader_id, name) values (auth.uid(), v_name) returning id into v_id;
  return v_id;
end;
$$;

-- Invite a pro by phone. He accepts in his own app (now, or after he signs up as a pro).
-- Errors: not_a_leader, invalid_phone, own_phone, already_member, too_many_invites.
create function public.crew_invite(p_phone text)
returns uuid
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_crew uuid := private.my_led_crew();
  v_phone text := private.normalize_phone(p_phone);
  v_id uuid;
begin
  if v_crew is null then
    raise exception using errcode = 'P0001', message = 'not_a_leader';
  end if;
  if v_phone is null then
    raise exception using errcode = 'P0001', message = 'invalid_phone';
  end if;
  if v_phone = (select phone from public.profiles where id = auth.uid()) then
    raise exception using errcode = 'P0001', message = 'own_phone';
  end if;
  if exists (select 1 from public.crew_members m join public.profiles pr on pr.id = m.pro_id
              where m.crew_id = v_crew and m.status = 'active' and pr.phone = v_phone) then
    raise exception using errcode = 'P0001', message = 'already_member';
  end if;
  select id into v_id from public.crew_invites where crew_id = v_crew and phone = v_phone and status = 'pending';
  if v_id is not null then
    return v_id;
  end if;
  if (select count(*) from public.crew_invites where crew_id = v_crew and status = 'pending')
     + (select count(*) from public.crew_members where crew_id = v_crew and status = 'active') >= 20 then
    raise exception using errcode = 'P0001', message = 'too_many_invites';
  end if;
  insert into public.crew_invites (crew_id, phone) values (v_crew, v_phone) returning id into v_id;
  return v_id;
end;
$$;

create function public.crew_cancel_invite(p_invite uuid)
returns void
language plpgsql
security definer
set search_path = ''
as $$
begin
  update public.crew_invites set status = 'cancelled', decided_at = now()
   where id = p_invite and crew_id = private.my_led_crew() and status = 'pending';
  if not found then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
end;
$$;

-- The invited pro answers in his own app. Errors: not_found, not_a_pro, in_a_crew.
create function public.crew_respond_invite(p_invite uuid, p_accept boolean)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_invite public.crew_invites;
begin
  select i.* into v_invite from public.crew_invites i
   where i.id = p_invite and i.status = 'pending'
     and i.phone = (select phone from public.profiles where id = auth.uid())
   for update;
  if not found then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  if p_accept is not true then
    update public.crew_invites set status = 'declined', decided_at = now() where id = p_invite;
    return;
  end if;
  -- Lock this pro so joining and starting a crew can't both pass at once.
  perform 1 from public.pros where id = auth.uid() for update;
  if not exists (select 1 from public.pros where id = auth.uid()) then
    raise exception using errcode = 'P0001', message = 'not_a_pro';
  end if;
  if exists (select 1 from public.crews where leader_id = auth.uid())
     or exists (select 1 from public.crew_members where pro_id = auth.uid() and status = 'active') then
    raise exception using errcode = 'P0001', message = 'in_a_crew';
  end if;
  insert into public.crew_members (crew_id, pro_id) values (v_invite.crew_id, auth.uid())
  on conflict (crew_id, pro_id) do update set status = 'active', joined_at = now(), ended_at = null;
  update public.crew_invites set status = 'accepted', decided_at = now() where id = p_invite;
end;
$$;

create function public.crew_leave()
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_crew uuid;
begin
  update public.crew_members set status = 'left', ended_at = now()
   where pro_id = auth.uid() and status = 'active'
  returning crew_id into v_crew;
  if v_crew is null then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  perform private.crew_member_gone(v_crew, auth.uid());
end;
$$;

create function public.crew_remove_member(p_pro uuid)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_crew uuid := private.my_led_crew();
begin
  update public.crew_members set status = 'removed', ended_at = now()
   where crew_id = v_crew and pro_id = p_pro and status = 'active';
  if not found then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  perform private.crew_member_gone(v_crew, p_pro);
end;
$$;

-- What the pro app shows on the team screen and the home screen: the crew he leads (members,
-- invites, jobs he gave to members), the crew he is in, invites and job requests waiting for him.
create function public.my_crew()
returns jsonb
language sql
stable
security definer
set search_path = ''
as $$
  select jsonb_build_object(
    'led', (
      select jsonb_build_object(
        'id', cr.id,
        'name', cr.name,
        'members', (select coalesce(jsonb_agg(jsonb_build_object(
                      'pro_id', p.id,
                      'name', p.full_name,
                      'photo_path', p.photo_path,
                      'trades', p.trades,
                      'level', p.level,
                      'active', p.status = 'active',
                      'verified', private.pro_is_verified(p.id),
                      'busy', not private.pro_free(p.id, null, null)
                    ) order by p.full_name), '[]'::jsonb)
                      from public.crew_members m join public.pros p on p.id = m.pro_id
                     where m.crew_id = cr.id and m.status = 'active'),
        'invites', (select coalesce(jsonb_agg(jsonb_build_object('id', i.id, 'phone_last4', right(i.phone, 4), 'created_at', i.created_at)
                      order by i.created_at desc), '[]'::jsonb)
                      from public.crew_invites i where i.crew_id = cr.id and i.status = 'pending'),
        'jobs_out', (select coalesce(jsonb_agg(jsonb_build_object(
                       'job_id', j.id, 'status', j.status, 'trade', c.trade, 'member_name', p.full_name,
                       'slot_start', coalesce(j.next_visit_start, c.slot_start), 'requested_now', c.requested_now
                     ) order by j.accepted_at), '[]'::jsonb)
                       from public.jobs j join public.cases c on c.id = j.case_id join public.pros p on p.id = j.pro_id
                      where j.crew_id = cr.id and j.pro_id <> cr.leader_id
                        and j.status in ('accepted', 'en_route', 'arrived', 'started'))
      )
        from public.crews cr where cr.leader_id = auth.uid()
    ),
    'member_of', (
      select jsonb_build_object('crew_id', cr.id, 'name', cr.name, 'leader_name', lp.full_name)
        from public.crew_members m
        join public.crews cr on cr.id = m.crew_id
        join public.pros lp on lp.id = cr.leader_id
       where m.pro_id = auth.uid() and m.status = 'active'
    ),
    'invites_for_me', (
      select coalesce(jsonb_agg(jsonb_build_object('id', i.id, 'crew_name', cr.name, 'leader_name', lp.full_name)
               order by i.created_at desc), '[]'::jsonb)
        from public.crew_invites i
        join public.crews cr on cr.id = i.crew_id
        join public.pros lp on lp.id = cr.leader_id
       where i.status = 'pending' and i.phone = (select phone from public.profiles where id = auth.uid())
    ),
    -- Before he accepts, the member sees the area only, not the full address.
    'requests_for_me', (
      select coalesce(jsonb_agg(jsonb_build_object(
               'id', r.id,
               'kind', r.kind,
               'leader_name', lp.full_name,
               'crew_name', cr.name,
               'trade', c.trade,
               'job_type', c.job_type,
               'requested_now', c.requested_now and j.next_visit_start is null,
               'slot_start', coalesce(j.next_visit_start, c.slot_start),
               'area', concat_ws(' - ', nullif(h.landmark, ''), h.pincode),
               'estimate_paise', case when r.kind = 'transfer' then c.estimate_paise end,
               'items', (select coalesce(jsonb_agg(jsonb_build_object(
                           'name_en', s.name_en, 'name_hi', s.name_hi, 'quantity', ci.quantity) order by s.sort_order), '[]'::jsonb)
                           from public.case_items ci join public.services s on s.id = ci.service_id
                          where ci.case_id = c.id),
               'created_at', r.created_at
             ) order by r.created_at), '[]'::jsonb)
        from public.crew_job_requests r
        join public.jobs j on j.id = r.job_id
        join public.cases c on c.id = j.case_id
        join public.homes h on h.id = c.home_id
        join public.crews cr on cr.id = r.crew_id
        join public.pros lp on lp.id = r.from_pro
       where r.to_pro = auth.uid() and r.status = 'pending'
         and j.pro_id = r.from_pro
         and j.sos_hold_at is null
         and (j.status = 'accepted' or (r.kind = 'join' and j.status in ('en_route', 'arrived', 'started')))
    )
  );
$$;

-- ---------------------------------------------------------------------------
-- Leader asks a member about a job
-- ---------------------------------------------------------------------------

-- kind 'join': "come with me" (while the job is booked, on the way, at the door or started).
-- kind 'transfer': "take this job" (only while it is booked, before setting off).
-- Errors: not_found, invalid_step, job_on_hold, not_in_crew, not_verified, wrong_trade,
-- person_busy, already_on_job, too_many_partners.
create function public.crew_request(p_job_id uuid, p_member uuid, p_kind text)
returns uuid
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_crew public.crews;
  v_job public.jobs;
  v_case public.cases;
  v_id uuid;
begin
  select * into v_crew from public.crews where leader_id = auth.uid();
  if not found then
    raise exception using errcode = 'P0001', message = 'not_a_leader';
  end if;
  select * into v_job from public.jobs where id = p_job_id and pro_id = auth.uid() for update;
  if not found then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  if p_kind not in ('join', 'transfer')
     or (p_kind = 'transfer' and v_job.status <> 'accepted')
     or (p_kind = 'join' and v_job.status not in ('accepted', 'en_route', 'arrived', 'started')) then
    raise exception using errcode = 'P0001', message = 'invalid_step';
  end if;
  if v_job.sos_hold_at is not null then
    raise exception using errcode = 'P0001', message = 'job_on_hold';
  end if;
  if not exists (select 1 from public.pros where id = auth.uid() and status = 'active') then
    raise exception using errcode = 'P0001', message = 'not_active';
  end if;
  if not exists (select 1 from public.crew_members where crew_id = v_crew.id and pro_id = p_member and status = 'active') then
    raise exception using errcode = 'P0001', message = 'not_in_crew';
  end if;
  select * into v_case from public.cases where id = v_job.case_id;
  if not exists (select 1 from public.pros where id = p_member and status = 'active')
     or not private.pro_is_verified(p_member) then
    raise exception using errcode = 'P0001', message = 'not_verified';
  end if;
  if not exists (select 1 from public.pros where id = p_member and v_case.trade = any (trades)) then
    raise exception using errcode = 'P0001', message = 'wrong_trade';
  end if;
  if exists (select 1 from public.job_partners where job_id = p_job_id and pro_id = p_member and status = 'active') then
    raise exception using errcode = 'P0001', message = 'already_on_job';
  end if;

  select id into v_id from public.crew_job_requests
   where job_id = p_job_id and to_pro = p_member and status = 'pending';
  if v_id is not null then
    if (select kind from public.crew_job_requests where id = v_id) = p_kind then
      return v_id;
    end if;
    update public.crew_job_requests set status = 'cancelled', decided_at = now() where id = v_id;
  end if;

  if p_kind = 'join'
     and (select count(*) from public.job_partners where job_id = p_job_id and status = 'active')
       + (select count(*) from public.crew_job_requests where job_id = p_job_id and kind = 'join' and status = 'pending') >= 3 then
    raise exception using errcode = 'P0001', message = 'too_many_partners';
  end if;
  if not private.pro_free(p_member, p_job_id,
           case when v_job.status <> 'accepted' then null
                else coalesce(v_job.next_visit_start, case when v_case.requested_now then null else v_case.slot_start end) end) then
    raise exception using errcode = 'P0001', message = 'person_busy';
  end if;
  -- One "take this job" at a time: a new one replaces the old.
  if p_kind = 'transfer' then
    update public.crew_job_requests set status = 'cancelled', decided_at = now()
     where job_id = p_job_id and kind = 'transfer' and status = 'pending';
  end if;

  insert into public.crew_job_requests (job_id, crew_id, from_pro, to_pro, kind)
  values (p_job_id, v_crew.id, auth.uid(), p_member, p_kind)
  returning id into v_id;
  insert into public.crew_job_events (job_id, crew_id, actor, kind, pro_id)
  values (p_job_id, v_crew.id, auth.uid(), case p_kind when 'join' then 'asked_join' else 'asked_transfer' end, p_member);
  return v_id;
end;
$$;

create function public.crew_cancel_request(p_request uuid)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_req public.crew_job_requests;
begin
  update public.crew_job_requests set status = 'cancelled', decided_at = now()
   where id = p_request and from_pro = auth.uid() and status = 'pending'
  returning * into v_req;
  if not found then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  insert into public.crew_job_events (job_id, crew_id, actor, kind, pro_id)
  values (v_req.job_id, v_req.crew_id, auth.uid(), 'cancelled', v_req.to_pro);
end;
$$;

-- The member answers. Everything is checked again: the job may have moved on since.
-- Errors: not_found, invalid_step, job_on_hold, not_in_crew, not_verified, person_busy, too_many_partners.
create function public.crew_answer_request(p_request uuid, p_accept boolean)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_req public.crew_job_requests;
  v_job public.jobs;
  v_case public.cases;
begin
  select * into v_req from public.crew_job_requests
   where id = p_request and to_pro = auth.uid() and status = 'pending'
   for update;
  if not found then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  if p_accept is not true then
    update public.crew_job_requests set status = 'declined', decided_at = now() where id = p_request;
    insert into public.crew_job_events (job_id, crew_id, actor, kind, pro_id)
    values (v_req.job_id, v_req.crew_id, auth.uid(), 'declined', auth.uid());
    return;
  end if;

  -- One answer at a time per member, so the "is he free" check below can't pass twice.
  perform pg_advisory_xact_lock(hashtextextended('crew_person:' || auth.uid()::text, 0));
  select * into v_job from public.jobs where id = v_req.job_id for update;
  if v_job.pro_id <> v_req.from_pro
     or (v_req.kind = 'transfer' and v_job.status <> 'accepted')
     or (v_req.kind = 'join' and v_job.status not in ('accepted', 'en_route', 'arrived', 'started')) then
    -- (A stale request is hidden from the member by my_crew; raising here would undo any update.)
    raise exception using errcode = 'P0001', message = 'invalid_step';
  end if;
  if v_job.sos_hold_at is not null then
    raise exception using errcode = 'P0001', message = 'job_on_hold';
  end if;
  if not exists (select 1 from public.crew_members where crew_id = v_req.crew_id and pro_id = auth.uid() and status = 'active') then
    raise exception using errcode = 'P0001', message = 'not_in_crew';
  end if;
  if not exists (select 1 from public.pros where id = auth.uid() and status = 'active')
     or not private.pro_is_verified(auth.uid()) then
    raise exception using errcode = 'P0001', message = 'not_verified';
  end if;
  select * into v_case from public.cases where id = v_job.case_id;
  if not private.pro_free(auth.uid(), v_job.id,
           case when v_job.status <> 'accepted' then null
                else coalesce(v_job.next_visit_start, case when v_case.requested_now then null else v_case.slot_start end) end) then
    raise exception using errcode = 'P0001', message = 'person_busy';
  end if;

  if v_req.kind = 'join' then
    if (select count(*) from public.job_partners where job_id = v_job.id and status = 'active') >= 3 then
      raise exception using errcode = 'P0001', message = 'too_many_partners';
    end if;
    insert into public.job_partners (job_id, pro_id, crew_id) values (v_job.id, auth.uid(), v_req.crew_id)
    on conflict (job_id, pro_id) do update set status = 'active', crew_id = excluded.crew_id, added_at = now(), ended_at = null;
    insert into public.crew_job_events (job_id, crew_id, actor, kind, pro_id)
    values (v_job.id, v_req.crew_id, auth.uid(), 'joined', auth.uid());
  else
    update public.jobs set pro_id = auth.uid(), crew_id = v_req.crew_id where id = v_job.id;
    -- He no longer goes along as a partner: he is the job's expert now.
    update public.job_partners set status = 'left', ended_at = now()
     where job_id = v_job.id and pro_id = auth.uid() and status = 'active';
    update public.crew_job_requests set status = 'cancelled', decided_at = now()
     where job_id = v_job.id and kind = 'transfer' and status = 'pending' and id <> p_request;
    insert into public.crew_job_events (job_id, crew_id, actor, kind, pro_id)
    values (v_job.id, v_req.crew_id, auth.uid(), 'transferred', auth.uid());
  end if;
  update public.crew_job_requests set status = 'accepted', decided_at = now() where id = p_request;
end;
$$;

-- A member who took a job can't go after all: it goes back to the leader (before setting off).
create function public.crew_return_job(p_job_id uuid)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_job public.jobs;
  v_leader uuid;
begin
  select * into v_job from public.jobs where id = p_job_id and pro_id = auth.uid() and crew_id is not null for update;
  if not found then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  select leader_id into v_leader from public.crews where id = v_job.crew_id;
  if v_leader is null or v_leader = auth.uid() then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  if v_job.status <> 'accepted' then
    raise exception using errcode = 'P0001', message = 'invalid_step';
  end if;
  update public.jobs set pro_id = v_leader where id = p_job_id;
  insert into public.crew_job_events (job_id, crew_id, actor, kind, pro_id)
  values (p_job_id, v_job.crew_id, auth.uid(), 'handed_back', auth.uid());
end;
$$;

-- A partner stops going along (himself, or the job's expert takes him off), until the work is done.
-- Errors: not_found, invalid_step.
create function public.crew_partner_off(p_job_id uuid, p_pro uuid)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_job public.jobs;
  v_crew uuid;
begin
  select * into v_job from public.jobs where id = p_job_id for update;
  if not found or (auth.uid() <> p_pro and auth.uid() <> v_job.pro_id) then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  if v_job.status not in ('accepted', 'en_route', 'arrived', 'started') then
    raise exception using errcode = 'P0001', message = 'invalid_step';
  end if;
  update public.job_partners
     set status = case when auth.uid() = p_pro then 'left' else 'removed' end, ended_at = now()
   where job_id = p_job_id and pro_id = p_pro and status = 'active'
  returning crew_id into v_crew;
  if not found then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  insert into public.crew_job_events (job_id, crew_id, actor, kind, pro_id)
  values (p_job_id, v_crew, auth.uid(), case when auth.uid() = p_pro then 'partner_left' else 'partner_removed' end, p_pro);
end;
$$;

-- ---------------------------------------------------------------------------
-- Matching: a pro going along as a partner is busy, the same as on his own job.
-- ---------------------------------------------------------------------------
create or replace function private.match_job(p_job_id uuid)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_job public.jobs;
  v_trade public.trade;
  v_customer uuid;
  v_zone uuid;
  v_location extensions.geography;
  v_now boolean;
  v_slot timestamptz;
  v_radius_m integer;
  v_window interval;
begin
  select * into v_job from public.jobs where id = p_job_id for update;
  if not found then
    return;
  end if;

  update public.job_offers
     set status = 'expired', responded_at = now()
   where job_id = p_job_id and status = 'pending' and expires_at <= now();

  if v_job.status <> 'requested' then
    return;
  end if;
  if exists (select 1 from public.job_offers where job_id = p_job_id and status = 'pending') then
    return;
  end if;

  select c.trade, c.customer_id, c.requested_now and v_job.next_visit_start is null,
         coalesce(v_job.next_visit_start, c.slot_start),
         coalesce(h.zone_id, (select z.id from public.zones z where z.is_active order by z.created_at limit 1)),
         h.location
    into v_trade, v_customer, v_now, v_slot, v_zone, v_location
    from public.cases c
    join public.homes h on h.id = c.home_id
   where c.id = v_job.case_id;

  if v_now and now() - v_job.search_started_at
                > make_interval(mins => (select value::int from private.settings where key = 'now_search_minutes')) then
    return;
  end if;

  v_radius_m := case when now() - v_job.search_started_at > interval '60 seconds' then 10000 else 5000 end;
  v_window := case when v_now then interval '45 seconds'
                   else make_interval(mins => (select value::int from private.settings where key = 'scheduled_offer_minutes'))
              end;

  insert into public.job_offers (job_id, pro_id, round, expires_at)
  select p_job_id, p.id, v_job.search_round + 1, now() + v_window
    from public.pros p
   where p.status = 'active'
     and p.is_online
     and v_trade = any (p.trades)
     and p.id <> v_customer
     and (p.home_zone_id is null or p.home_zone_id = v_zone)
     and not exists (select 1 from public.job_offers o where o.job_id = p_job_id and o.pro_id = p.id)
     -- "Now": only pros with the app open, not on a live visit or with a next visit within 3 hours
     -- (their own, or one they go along on).
     and (not v_now or (
       p.last_seen_at > now() - interval '2 minutes'
       and not exists (
         select 1 from public.jobs j
          where (j.pro_id = p.id
                 or exists (select 1 from public.job_partners jp
                             where jp.job_id = j.id and jp.pro_id = p.id and jp.status = 'active'))
            and (j.status in ('en_route', 'arrived', 'started')
                 or (j.status = 'accepted' and (j.next_visit_start is null or j.next_visit_start < now() + interval '3 hours')))
       )
     ))
     -- Scheduled: not if the pro already has a visit in that slot.
     and (v_now or v_slot is null or not exists (
       select 1 from public.jobs j join public.cases c2 on c2.id = j.case_id
        where (j.pro_id = p.id
               or exists (select 1 from public.job_partners jp
                           where jp.job_id = j.id and jp.pro_id = p.id and jp.status = 'active'))
          and j.status in ('accepted', 'en_route', 'arrived', 'started')
          and coalesce(j.next_visit_start, c2.slot_start) = v_slot
     ))
     and (v_location is null or p.last_location is null
          or extensions.st_dwithin(p.last_location, v_location, v_radius_m))
   order by case when v_location is not null and p.last_location is not null
                 then extensions.st_distance(p.last_location, v_location) end nulls last,
            p.level desc,
            random()
   limit 3;

  if found then
    update public.jobs set search_round = search_round + 1 where id = p_job_id;
  end if;
end;
$$;

-- ---------------------------------------------------------------------------
-- Pro jobs: as in multi_day_jobs, plus jobs he goes along on (role 'partner': details and the
-- address, no payout - the leader pays him), the partners on each job, requests the leader sent,
-- and who gave him a job.
-- ---------------------------------------------------------------------------
create or replace function public.pro_jobs()
returns jsonb
language sql
security definer
set search_path = ''
as $$
  select coalesce(jsonb_agg(jsonb_build_object(
           'job_id', j.id,
           'role', case when j.pro_id = auth.uid() then 'lead' else 'partner' end,
           'status', j.status,
           'trade', c.trade,
           'job_type', c.job_type,
           'case_status', c.status,
           'requested_now', c.requested_now and j.next_visit_start is null,
           'slot_start', coalesce(j.next_visit_start, c.slot_start),
           'estimate_paise', case when j.pro_id = auth.uid() then c.estimate_paise end,
           'description', c.description,
           'customer_name', split_part(coalesce(pr.full_name, ''), ' ', 1),
           'address', h.address_line || coalesce(', ' || h.landmark, '') || ' - ' || h.pincode,
           'items', (select coalesce(jsonb_agg(jsonb_build_object(
                       'name_en', s.name_en, 'name_hi', s.name_hi, 'quantity', ci.quantity) order by s.sort_order), '[]'::jsonb)
                       from public.case_items ci join public.services s on s.id = ci.service_id
                      where ci.case_id = c.id),
           'quote_total_paise', case when j.pro_id = auth.uid() then c.quote_total_paise end,
           'quote_note', c.quote_note,
           'quote', (select coalesce(jsonb_agg(jsonb_build_object(
                       'service_id', qi.service_id, 'name_en', s.name_en, 'name_hi', s.name_hi,
                       'quantity', qi.quantity, 'unit_price_paise', qi.unit_price_paise) order by s.sort_order), '[]'::jsonb)
                       from public.quote_items qi join public.services s on s.id = qi.service_id
                      where qi.case_id = c.id and j.pro_id = auth.uid()),
           'visit_no', j.visit_no,
           'next_visit_end', j.next_visit_end,
           'extension', (select jsonb_build_object('id', e.id, 'status', e.status, 'slot_start', e.slot_start)
                           from public.job_extensions e
                          where e.job_id = j.id and e.for_visit = j.visit_no and e.status in ('pending', 'declined')
                            and j.pro_id = auth.uid()
                          order by e.created_at desc limit 1),
           'handover', (select jsonb_build_object('done', e.done_note, 'left', e.left_note)
                          from public.job_extensions e
                         where e.case_id = c.id and e.status = 'approved'
                         order by e.created_at desc limit 1),
           'lead_name', lp.full_name,
           'can_ask', j.pro_id = auth.uid() and exists (select 1 from public.crews cr where cr.leader_id = auth.uid()),
           'sent_by', (select jsonb_build_object('crew_name', cr.name, 'leader_name', clp.full_name)
                         from public.crews cr join public.pros clp on clp.id = cr.leader_id
                        where cr.id = j.crew_id and cr.leader_id <> j.pro_id),
           'partners', (select coalesce(jsonb_agg(jsonb_build_object(
                          'pro_id', pp.id, 'name', pp.full_name, 'photo_path', pp.photo_path) order by jp.added_at), '[]'::jsonb)
                          from public.job_partners jp join public.pros pp on pp.id = jp.pro_id
                         where jp.job_id = j.id and jp.status = 'active'),
           'requests', (select coalesce(jsonb_agg(jsonb_build_object(
                          'id', r.id, 'kind', r.kind, 'status', r.status, 'pro_id', rp.id, 'name', rp.full_name)
                          order by r.created_at), '[]'::jsonb)
                          from public.crew_job_requests r join public.pros rp on rp.id = r.to_pro
                         where r.job_id = j.id and r.from_pro = auth.uid() and j.pro_id = auth.uid()
                           and (r.status = 'pending' or (r.status = 'declined' and r.decided_at > now() - interval '1 day')))
         ) order by j.accepted_at), '[]'::jsonb)
    from public.jobs j
    join public.cases c on c.id = j.case_id
    join public.homes h on h.id = c.home_id
    join public.pros lp on lp.id = j.pro_id
    left join public.profiles pr on pr.id = c.customer_id
   where (j.pro_id = auth.uid()
          or exists (select 1 from public.job_partners jp
                      where jp.job_id = j.id and jp.pro_id = auth.uid() and jp.status = 'active'))
     and j.status in ('accepted', 'en_route', 'arrived', 'started');
$$;

-- ---------------------------------------------------------------------------
-- Customer live status: as in pro_verification, plus the crew and every partner coming along.
-- ---------------------------------------------------------------------------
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
           'crew', (select jsonb_build_object('name', cr.name, 'leader_name', lp.full_name)
                      from public.crews cr join public.pros lp on lp.id = cr.leader_id
                     where j.status <> 'requested'
                       and cr.id = coalesce(j.crew_id, (select x.id from public.crews x where x.leader_id = j.pro_id))),
           'partners', (select coalesce(jsonb_agg(jsonb_build_object(
                          'name', pp.full_name,
                          'level', pp.level,
                          'photo_path', pp.photo_path,
                          'verified', private.pro_is_verified(pp.id)) order by jp.added_at), '[]'::jsonb)
                          from public.job_partners jp join public.pros pp on pp.id = jp.pro_id
                         where jp.job_id = j.id and jp.status = 'active'),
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

-- ---------------------------------------------------------------------------
-- Grants
-- ---------------------------------------------------------------------------
revoke all on function
  public.crew_create(text), public.crew_invite(text), public.crew_cancel_invite(uuid),
  public.crew_respond_invite(uuid, boolean), public.crew_leave(), public.crew_remove_member(uuid),
  public.my_crew(), public.crew_request(uuid, uuid, text), public.crew_cancel_request(uuid),
  public.crew_answer_request(uuid, boolean), public.crew_return_job(uuid), public.crew_partner_off(uuid, uuid)
from public, anon;
grant execute on function
  public.crew_create(text), public.crew_invite(text), public.crew_cancel_invite(uuid),
  public.crew_respond_invite(uuid, boolean), public.crew_leave(), public.crew_remove_member(uuid),
  public.my_crew(), public.crew_request(uuid, uuid, text), public.crew_cancel_request(uuid),
  public.crew_answer_request(uuid, boolean), public.crew_return_job(uuid), public.crew_partner_off(uuid, uuid)
to authenticated;
