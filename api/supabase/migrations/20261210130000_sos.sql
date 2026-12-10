-- SOS: either side of a live job can ask for help.
--
-- The apps always offer "Call 112" first (works with no data). This is the extra layer: the
-- Fixzeo safety team sees who, which job, where, and calls back. Raising an SOS:
--   * records the event with the job's address and map point (and the phone's position if sent),
--   * puts the job on hold: no further steps until staff release it (cancelling still works),
--   * takes the job's pro offline, and keeps them offline until every SOS on their jobs is resolved.

create type public.sos_status as enum ('open', 'acknowledged', 'resolved');

create table public.sos_events (
  id uuid primary key default gen_random_uuid(),
  job_id uuid not null references public.jobs (id) on delete cascade,
  case_id uuid not null references public.cases (id) on delete cascade,
  raised_by uuid not null references public.profiles (id),
  raised_by_role text not null check (raised_by_role in ('customer', 'pro')),
  -- Snapshot of the job site, so the safety team needs nothing else to act.
  site_address text not null,
  site_location extensions.geography (point, 4326),
  -- The phone's own position, when the app could read it.
  device_location extensions.geography (point, 4326),
  device_accuracy_m integer check (device_accuracy_m between 0 and 100000),
  status public.sos_status not null default 'open',
  created_at timestamptz not null default now(),
  acknowledged_at timestamptz,
  acknowledged_by uuid references public.profiles (id),
  resolved_at timestamptz,
  resolved_by uuid references public.profiles (id),
  outcome text check (char_length(outcome) <= 1000)
);

create index sos_events_open on public.sos_events (created_at desc) where status <> 'resolved';
create index sos_events_job on public.sos_events (job_id);

alter table public.sos_events enable row level security;
-- Staff see everything; the person who raised it sees their own. All changes go through the functions below.
create policy sos_events_read on public.sos_events for select to authenticated
  using (private.is_staff() or raised_by = (select auth.uid()));
grant select on public.sos_events to authenticated;

alter table public.jobs add column sos_hold_at timestamptz;

-- A held job cannot move on (only staff release it); cancelling is still allowed.
create function private.jobs_sos_hold() returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if old.sos_hold_at is not null and new.sos_hold_at is not null
     and new.status is distinct from old.status and new.status <> 'cancelled' then
    raise exception using errcode = 'P0001', message = 'job_on_hold';
  end if;
  return new;
end;
$$;
create trigger jobs_sos_hold before update of status on public.jobs
  for each row execute function private.jobs_sos_hold();

-- A pro with an unresolved SOS on any of their jobs stays offline.
create function private.pros_sos_offline() returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if new.is_online and not old.is_online and exists (
    select 1 from public.sos_events s join public.jobs j on j.id = s.job_id
     where j.pro_id = new.id and s.status <> 'resolved'
  ) then
    raise exception using errcode = 'P0001', message = 'sos_open';
  end if;
  return new;
end;
$$;
create trigger pros_sos_offline before update of is_online on public.pros
  for each row execute function private.pros_sos_offline();

-- Raise an SOS on a live job: from "on the way" until 30 minutes after "work done".
-- Pressing again within 2 minutes returns the same event instead of creating another.
create function public.raise_sos(
  p_job_id uuid,
  p_lat double precision default null,
  p_lng double precision default null,
  p_accuracy_m integer default null
) returns uuid
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_uid uuid := auth.uid();
  v_job public.jobs%rowtype;
  v_case public.cases%rowtype;
  v_home public.homes%rowtype;
  v_role text;
  v_id uuid;
begin
  select * into v_job from public.jobs where id = p_job_id;
  if not found then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  select * into v_case from public.cases where id = v_job.case_id;
  v_role := case when v_case.customer_id = v_uid then 'customer'
                 when v_job.pro_id = v_uid then 'pro' end;
  if v_uid is null or v_role is null then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  if not (v_job.status in ('en_route', 'arrived', 'started')
          or (v_job.status = 'work_done' and v_job.work_done_at > now() - interval '30 minutes')) then
    raise exception using errcode = 'P0001', message = 'sos_not_live';
  end if;

  select id into v_id from public.sos_events
   where job_id = p_job_id and raised_by = v_uid and created_at > now() - interval '2 minutes'
   order by created_at desc limit 1;
  if v_id is not null then
    return v_id;
  end if;

  select * into v_home from public.homes where id = v_case.home_id;
  insert into public.sos_events (job_id, case_id, raised_by, raised_by_role, site_address, site_location,
                                 device_location, device_accuracy_m)
  values (p_job_id, v_case.id, v_uid, v_role,
          concat_ws(', ', v_home.address_line, v_home.landmark, v_home.pincode),
          v_home.location,
          case when p_lat between -90 and 90 and p_lng between -180 and 180
               then extensions.st_setsrid(extensions.st_makepoint(p_lng, p_lat), 4326)::extensions.geography end,
          case when p_lat is not null then least(greatest(p_accuracy_m, 0), 100000) end)
  returning id into v_id;

  update public.jobs set sos_hold_at = coalesce(sos_hold_at, now()) where id = p_job_id;
  update public.pros set is_online = false where id = v_job.pro_id and is_online;
  return v_id;
end;
$$;

-- Staff: the safety queue, newest first, with everything needed to call both people.
create function public.staff_sos_events(p_include_resolved boolean default false)
returns table (
  id uuid, status public.sos_status, created_at timestamptz, acknowledged_at timestamptz, resolved_at timestamptz,
  outcome text, raised_by_role text, job_id uuid, job_status public.job_status, job_on_hold boolean,
  trade public.trade, site_address text, site_lat double precision, site_lng double precision,
  device_lat double precision, device_lng double precision, device_accuracy_m integer,
  customer_name text, customer_phone text, pro_name text, pro_phone text
)
language plpgsql
security definer
set search_path = ''
as $$
begin
  if not private.is_staff() then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  return query
  select s.id, s.status, s.created_at, s.acknowledged_at, s.resolved_at, s.outcome, s.raised_by_role,
         j.id, j.status, j.sos_hold_at is not null, c.trade, s.site_address,
         extensions.st_y(s.site_location::extensions.geometry), extensions.st_x(s.site_location::extensions.geometry),
         extensions.st_y(s.device_location::extensions.geometry), extensions.st_x(s.device_location::extensions.geometry),
         s.device_accuracy_m,
         cp.full_name, cp.phone, pp.full_name, pp.phone
    from public.sos_events s
    join public.jobs j on j.id = s.job_id
    join public.cases c on c.id = s.case_id
    left join public.profiles cp on cp.id = c.customer_id
    left join public.profiles pp on pp.id = j.pro_id
   where p_include_resolved or s.status <> 'resolved'
   order by (s.status = 'open') desc, s.created_at desc
   limit 200;
end;
$$;

-- Staff: "I'm on it" (stops the alarm for other staff).
create function public.acknowledge_sos(p_id uuid) returns void
language plpgsql
security definer
set search_path = ''
as $$
begin
  if not private.is_staff() then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  update public.sos_events set status = 'acknowledged', acknowledged_at = now(), acknowledged_by = auth.uid()
   where id = p_id and status = 'open';
  if not found then
    raise exception using errcode = 'P0001', message = 'invalid_step';
  end if;
end;
$$;

-- Staff: close it with what happened. p_release_job lets the job continue (false keeps it held,
-- e.g. to cancel it). The pro may go online again once nothing else is open on their jobs.
create function public.resolve_sos(p_id uuid, p_outcome text, p_release_job boolean) returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_job uuid;
begin
  if not private.is_staff() then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  if char_length(coalesce(trim(p_outcome), '')) not between 3 and 1000 then
    raise exception using errcode = 'P0001', message = 'outcome_required';
  end if;
  update public.sos_events
     set status = 'resolved', resolved_at = now(), resolved_by = auth.uid(), outcome = trim(p_outcome),
         acknowledged_at = coalesce(acknowledged_at, now()), acknowledged_by = coalesce(acknowledged_by, auth.uid())
   where id = p_id and status <> 'resolved'
  returning job_id into v_job;
  if v_job is null then
    raise exception using errcode = 'P0001', message = 'invalid_step';
  end if;
  if p_release_job and not exists (select 1 from public.sos_events where job_id = v_job and status <> 'resolved') then
    update public.jobs set sos_hold_at = null where id = v_job;
  end if;
end;
$$;

revoke execute on function public.raise_sos(uuid, double precision, double precision, integer) from public, anon;
revoke execute on function public.staff_sos_events(boolean) from public, anon;
revoke execute on function public.acknowledge_sos(uuid) from public, anon;
revoke execute on function public.resolve_sos(uuid, text, boolean) from public, anon;
grant execute on function public.raise_sos(uuid, double precision, double precision, integer) to authenticated;
grant execute on function public.staff_sos_events(boolean) to authenticated;
grant execute on function public.acknowledge_sos(uuid) to authenticated;
grant execute on function public.resolve_sos(uuid, text, boolean) to authenticated;
revoke execute on function private.jobs_sos_hold() from public, anon, authenticated;
revoke execute on function private.pros_sos_offline() from public, anon, authenticated;
