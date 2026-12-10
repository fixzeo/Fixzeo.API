-- Multi-day jobs ("Needs another day").
--
-- A job can take more than one visit. On a started job the pro asks for another day: what is done,
-- what is left, why, and a slot for the next visit. The customer approves or declines in the app.
--
--   approve: the visit is recorded in job_visits and the same job goes back to 'accepted' for the
--            next visit, with a new door code. The quote (the bill) does not change; if the work
--            itself changed the pro sends a revised quote, which the customer approves as before.
--   decline: nothing changes; the pro finishes today or marks the work done.
--
-- Safeguards:
--   * The next visit's slot is reserved: the pro gets no offers that clash with it, and "now"
--     offers only when the next visit is more than 3 hours away.
--   * A pro may have only one unfinished multi-day job at a time, and a job at most 5 visits.
--   * "On the way" for a later visit opens 2 hours before its slot. If the pro has not left
--     30 minutes after the slot starts, the visit shows as late to the customer and to staff.
--   * Staff can hand a late or stuck job to another expert (staff_reassign_job); a late pro gets
--     a no-show strike. The new expert sees what was done and what is left.
--   * Expert location is shared only while on the way (for every visit).

-- ---------------------------------------------------------------------------
-- Schema
-- ---------------------------------------------------------------------------
create type public.extension_reason as enum (
  'more_work_found', 'waiting_for_material', 'bigger_than_quoted', 'drying_time', 'other'
);
create type public.extension_status as enum ('pending', 'approved', 'declined', 'expired');

alter table public.jobs
  add column visit_no smallint not null default 1 check (visit_no between 1 and 10),
  add column next_visit_start timestamptz,
  add column next_visit_end timestamptz;

alter table public.pros add column no_show_count integer not null default 0 check (no_show_count >= 0);

-- One row per finished visit (each day on site), for history and disputes.
create table public.job_visits (
  job_id uuid not null references public.jobs (id) on delete cascade,
  visit_no smallint not null,
  pro_id uuid not null references public.pros (id),
  en_route_at timestamptz,
  arrived_at timestamptz,
  started_at timestamptz,
  ended_at timestamptz not null default now(),
  primary key (job_id, visit_no)
);

create table public.job_extensions (
  id uuid primary key default gen_random_uuid(),
  job_id uuid not null references public.jobs (id) on delete cascade,
  case_id uuid not null references public.cases (id) on delete cascade,
  pro_id uuid not null references public.pros (id),
  -- The visit this request was made on; the next visit is for_visit + 1.
  for_visit smallint not null,
  reason public.extension_reason not null,
  done_note text not null check (char_length(done_note) between 3 and 500),
  left_note text not null check (char_length(left_note) between 3 and 500),
  slot_start timestamptz not null,
  slot_end timestamptz not null,
  status public.extension_status not null default 'pending',
  created_at timestamptz not null default now(),
  decided_at timestamptz
);
create unique index job_extensions_one_pending on public.job_extensions (job_id) where status = 'pending';
create index job_extensions_case_idx on public.job_extensions (case_id, created_at desc);

alter table public.job_visits enable row level security;
alter table public.job_extensions enable row level security;
revoke all on public.job_visits, public.job_extensions from anon, authenticated;
grant select on public.job_visits, public.job_extensions to authenticated;

create policy "Customer, pro and staff read visits" on public.job_visits
  for select to authenticated
  using (
    (select private.is_staff())
    or pro_id = (select auth.uid())
    or exists (select 1 from public.jobs j join public.cases c on c.id = j.case_id
                where j.id = job_visits.job_id and c.customer_id = (select auth.uid()))
  );
create policy "Customer, pro and staff read extension requests" on public.job_extensions
  for select to authenticated
  using (
    (select private.is_staff())
    or pro_id = (select auth.uid())
    or exists (select 1 from public.cases c where c.id = job_extensions.case_id and c.customer_id = (select auth.uid()))
  );

-- ---------------------------------------------------------------------------
-- Pro: ask for another day. Returns the request id.
-- Errors: not_found, invalid_step, invalid_extension, invalid_slot, slot_unavailable,
--         pro_busy_in_slot, multi_day_limit, too_many_visits.
-- ---------------------------------------------------------------------------
create function public.request_extension(
  p_job_id uuid,
  p_reason public.extension_reason,
  p_done text,
  p_left text,
  p_slot_start timestamptz
) returns uuid
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_pro uuid := auth.uid();
  v_job public.jobs;
  v_case public.cases;
  v_done text := btrim(coalesce(p_done, ''));
  v_left text := btrim(coalesce(p_left, ''));
  v_id uuid;
begin
  select * into v_job from public.jobs where id = p_job_id and pro_id = v_pro for update;
  if not found then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  select * into v_case from public.cases where id = v_job.case_id;
  -- Only while working, and for an inspection job only after the customer approved the quote.
  if v_job.status <> 'started'
     or (v_case.job_type = 'diagnose_and_fix' and v_case.status <> 'approved')
     or (v_case.job_type <> 'diagnose_and_fix' and v_case.status <> 'in_progress') then
    raise exception using errcode = 'P0001', message = 'invalid_step';
  end if;
  if p_reason is null or char_length(v_done) not between 3 and 500 or char_length(v_left) not between 3 and 500 then
    raise exception using errcode = 'P0001', message = 'invalid_extension';
  end if;
  if v_job.visit_no >= 5 then
    raise exception using errcode = 'P0001', message = 'too_many_visits';
  end if;

  perform private.check_slot(p_slot_start);
  if p_slot_start > now() + interval '7 days' then
    raise exception using errcode = 'P0001', message = 'slot_unavailable';
  end if;
  if exists (
    select 1 from public.jobs j join public.cases c on c.id = j.case_id
     where j.pro_id = v_pro and j.id <> p_job_id
       and j.status in ('accepted', 'en_route', 'arrived', 'started')
       and coalesce(j.next_visit_start, c.slot_start) = p_slot_start
  ) then
    raise exception using errcode = 'P0001', message = 'pro_busy_in_slot';
  end if;
  if exists (
    select 1 from public.jobs j
     where j.pro_id = v_pro and j.id <> p_job_id and j.visit_no > 1
       and j.status in ('accepted', 'en_route', 'arrived', 'started')
  ) or exists (
    select 1 from public.job_extensions e where e.pro_id = v_pro and e.job_id <> p_job_id and e.status = 'pending'
  ) then
    raise exception using errcode = 'P0001', message = 'multi_day_limit';
  end if;

  -- A new request replaces one still waiting for the customer.
  update public.job_extensions set status = 'expired', decided_at = now()
   where job_id = p_job_id and status = 'pending';
  insert into public.job_extensions (job_id, case_id, pro_id, for_visit, reason, done_note, left_note, slot_start, slot_end)
  values (p_job_id, v_case.id, v_pro, v_job.visit_no, p_reason, v_done, v_left, p_slot_start, p_slot_start + interval '2 hours')
  returning id into v_id;
  return v_id;
end;
$$;

-- ---------------------------------------------------------------------------
-- Customer: approve or decline another day.
-- Errors: not_found, invalid_step, extension_expired.
-- ---------------------------------------------------------------------------
create function public.respond_extension(p_id uuid, p_approve boolean)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_ext public.job_extensions;
  v_job public.jobs;
begin
  select e.* into v_ext
    from public.job_extensions e join public.cases c on c.id = e.case_id
   where e.id = p_id and c.customer_id = auth.uid()
   for update of e;
  if not found then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  select * into v_job from public.jobs where id = v_ext.job_id for update;
  if v_ext.status <> 'pending' or p_approve is null
     or v_job.status <> 'started' or v_job.visit_no <> v_ext.for_visit or v_job.pro_id <> v_ext.pro_id then
    raise exception using errcode = 'P0001', message = 'invalid_step';
  end if;
  if v_ext.slot_start <= now() then
    update public.job_extensions set status = 'expired', decided_at = now() where id = p_id;
    raise exception using errcode = 'P0001', message = 'extension_expired';
  end if;

  if not p_approve then
    update public.job_extensions set status = 'declined', decided_at = now() where id = p_id;
    return;
  end if;

  update public.job_extensions set status = 'approved', decided_at = now() where id = p_id;
  insert into public.job_visits (job_id, visit_no, pro_id, en_route_at, arrived_at, started_at)
  values (v_job.id, v_job.visit_no, v_job.pro_id, v_job.en_route_at, v_job.arrived_at, v_job.started_at);
  update public.jobs
     set status = 'accepted',
         visit_no = visit_no + 1,
         next_visit_start = v_ext.slot_start,
         next_visit_end = v_ext.slot_end,
         en_route_at = null,
         arrived_at = null,
         started_at = null,
         start_code = lpad((floor(random() * 10000))::int::text, 4, '0')
   where id = v_job.id;
end;
$$;

-- ---------------------------------------------------------------------------
-- Pro moves a job forward. Same as before, plus: a later visit can start "on the way" only from
-- 2 hours before its slot, and starting a later visit keeps the case where it is (the quote stays
-- approved).
-- ---------------------------------------------------------------------------
create or replace function public.advance_job(p_job_id uuid, p_to public.job_status, p_code text default null)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_job public.jobs;
  v_case public.cases;
begin
  select * into v_job from public.jobs where id = p_job_id and pro_id = auth.uid() for update;
  if not found then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  select * into v_case from public.cases where id = v_job.case_id for update;

  if not (
       (v_job.status = 'accepted' and p_to = 'en_route')
    or (v_job.status = 'en_route' and p_to = 'arrived')
    or (v_job.status = 'arrived' and p_to = 'started')
    or (v_job.status = 'started' and p_to = 'work_done')
  ) then
    raise exception using errcode = 'P0001', message = 'invalid_step';
  end if;
  if p_to = 'en_route' and v_job.next_visit_start is not null
     and now() < v_job.next_visit_start - interval '2 hours' then
    raise exception using errcode = 'P0001', message = 'too_early';
  end if;
  if p_to = 'started' and coalesce(p_code, '') <> v_job.start_code then
    raise exception using errcode = 'P0001', message = 'wrong_code';
  end if;
  if p_to = 'work_done' and v_case.job_type = 'diagnose_and_fix' and v_case.status <> 'approved' then
    raise exception using errcode = 'P0001', message = 'quote_not_approved';
  end if;

  update public.jobs
     set status = p_to,
         en_route_at = case when p_to = 'en_route' then now() else en_route_at end,
         arrived_at = case when p_to = 'arrived' then now() else arrived_at end,
         started_at = case when p_to = 'started' then now() else started_at end,
         work_done_at = case when p_to = 'work_done' then now() else work_done_at end
   where id = p_job_id;
  -- Marking the work done ends any request for another day still waiting.
  if p_to = 'work_done' then
    update public.job_extensions set status = 'expired', decided_at = now()
     where job_id = p_job_id and status = 'pending';
  end if;
  update public.cases
     set status = case
                    when p_to = 'started' and v_job.visit_no > 1 then status
                    when p_to = 'started' and job_type = 'diagnose_and_fix' then 'inspected'::public.case_status
                    when p_to = 'started' then 'in_progress'::public.case_status
                    when p_to = 'work_done' then 'completed'::public.case_status
                    else status
                  end
   where id = v_job.case_id;
end;
$$;

-- ---------------------------------------------------------------------------
-- Matching: same as inspection_quotes, plus the next-visit reservations described at the top.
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
     -- "Now": not while on a live visit, or with a next visit within 3 hours.
     and (not v_now or not exists (
       select 1 from public.jobs j
        where j.pro_id = p.id
          and (j.status in ('en_route', 'arrived', 'started')
               or (j.status = 'accepted' and (j.next_visit_start is null or j.next_visit_start < now() + interval '3 hours')))
     ))
     -- Scheduled: not if the pro already has a visit in that slot.
     and (v_now or v_slot is null or not exists (
       select 1 from public.jobs j join public.cases c2 on c2.id = j.case_id
        where j.pro_id = p.id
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

-- Offers show the visit's own time (a handed-over job is offered for its next visit).
create or replace function public.pro_offers()
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_pro uuid := auth.uid();
begin
  if not exists (select 1 from public.pros where id = v_pro and status = 'active') then
    return '[]'::jsonb;
  end if;
  perform private.match_open_jobs();

  return coalesce((
    select jsonb_agg(jsonb_build_object(
             'job_id', j.id,
             'expires_at', o.expires_at,
             'trade', c.trade,
             'requested_now', c.requested_now and j.next_visit_start is null,
             'slot_start', coalesce(j.next_visit_start, c.slot_start),
             'estimate_paise', c.estimate_paise,
             'area', coalesce(h.landmark || ', ', '') || h.pincode,
             'items', (select coalesce(jsonb_agg(jsonb_build_object(
                         'name_en', s.name_en, 'name_hi', s.name_hi, 'quantity', ci.quantity) order by s.sort_order), '[]'::jsonb)
                         from public.case_items ci join public.services s on s.id = ci.service_id
                        where ci.case_id = c.id)
           ) order by o.expires_at)
      from public.job_offers o
      join public.jobs j on j.id = o.job_id
      join public.cases c on c.id = j.case_id
      join public.homes h on h.id = c.home_id
     where o.pro_id = v_pro and o.status = 'pending' and o.expires_at > now() and j.status = 'requested'
  ), '[]'::jsonb);
end;
$$;

-- ---------------------------------------------------------------------------
-- Pro: current jobs, now with the visit number, the next visit, the latest request for another
-- day on this visit, and the handover notes from the last approved request.
-- ---------------------------------------------------------------------------
create or replace function public.pro_jobs()
returns jsonb
language sql
security definer
set search_path = ''
as $$
  select coalesce(jsonb_agg(jsonb_build_object(
           'job_id', j.id,
           'status', j.status,
           'trade', c.trade,
           'job_type', c.job_type,
           'case_status', c.status,
           'requested_now', c.requested_now and j.next_visit_start is null,
           'slot_start', coalesce(j.next_visit_start, c.slot_start),
           'estimate_paise', c.estimate_paise,
           'description', c.description,
           'customer_name', split_part(coalesce(pr.full_name, ''), ' ', 1),
           'address', h.address_line || coalesce(', ' || h.landmark, '') || ' - ' || h.pincode,
           'items', (select coalesce(jsonb_agg(jsonb_build_object(
                       'name_en', s.name_en, 'name_hi', s.name_hi, 'quantity', ci.quantity) order by s.sort_order), '[]'::jsonb)
                       from public.case_items ci join public.services s on s.id = ci.service_id
                      where ci.case_id = c.id),
           'quote_total_paise', c.quote_total_paise,
           'quote_note', c.quote_note,
           'quote', (select coalesce(jsonb_agg(jsonb_build_object(
                       'service_id', qi.service_id, 'name_en', s.name_en, 'name_hi', s.name_hi,
                       'quantity', qi.quantity, 'unit_price_paise', qi.unit_price_paise) order by s.sort_order), '[]'::jsonb)
                       from public.quote_items qi join public.services s on s.id = qi.service_id
                      where qi.case_id = c.id),
           'visit_no', j.visit_no,
           'next_visit_end', j.next_visit_end,
           'extension', (select jsonb_build_object('id', e.id, 'status', e.status, 'slot_start', e.slot_start)
                           from public.job_extensions e
                          where e.job_id = j.id and e.for_visit = j.visit_no and e.status in ('pending', 'declined')
                          order by e.created_at desc limit 1),
           'handover', (select jsonb_build_object('done', e.done_note, 'left', e.left_note)
                          from public.job_extensions e
                         where e.case_id = c.id and e.status = 'approved'
                         order by e.created_at desc limit 1)
         ) order by j.accepted_at), '[]'::jsonb)
    from public.jobs j
    join public.cases c on c.id = j.case_id
    join public.homes h on h.id = c.home_id
    left join public.profiles pr on pr.id = c.customer_id
   where j.pro_id = auth.uid() and j.status in ('accepted', 'en_route', 'arrived', 'started');
$$;

-- ---------------------------------------------------------------------------
-- Customer: live status, now with the visit, the next visit, a late flag and the request for
-- another day waiting for an answer.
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
                    'jobs_done', (select count(*) from public.jobs d where d.pro_id = p.id and d.status in ('work_done', 'paid', 'closed'))
                  ) end,
           'visit_no', j.visit_no,
           'next_visit_start', j.next_visit_start,
           'next_visit_end', j.next_visit_end,
           'late', j.status = 'accepted' and j.next_visit_start is not null
                   and now() > j.next_visit_start + interval '30 minutes',
           'extension', (select jsonb_build_object(
                           'id', e.id, 'reason', e.reason, 'done', e.done_note, 'left', e.left_note,
                           'slot_start', e.slot_start, 'slot_end', e.slot_end)
                           from public.job_extensions e
                          where e.job_id = j.id and e.for_visit = j.visit_no and e.status = 'pending'
                            and j.status = 'started')
         )
    into v_result
    from public.jobs j
    left join public.pros p on p.id = j.pro_id
   where j.id = v_job.id;
  return v_result;
end;
$$;

-- ---------------------------------------------------------------------------
-- Location is shared only while the expert is on the way.
-- ---------------------------------------------------------------------------
create or replace function public.pro_ping_location(
  p_lat double precision,
  p_lng double precision,
  p_accuracy_m integer default null
) returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_uid uuid := auth.uid();
begin
  if v_uid is null then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  if p_lat is null or p_lng is null or p_lat not between -90 and 90 or p_lng not between -180 and 180 then
    raise exception using errcode = 'P0001', message = 'invalid_location';
  end if;
  if p_accuracy_m is not null and p_accuracy_m > 2000 then
    return;
  end if;
  if not exists (select 1 from public.jobs where pro_id = v_uid and status = 'en_route') then
    return;
  end if;
  update public.pros
     set last_location = extensions.st_setsrid(extensions.st_makepoint(p_lng, p_lat), 4326)::extensions.geography,
         last_location_at = now()
   where id = v_uid;
end;
$$;

-- ---------------------------------------------------------------------------
-- Staff: multi-day jobs (between visits, or with a request waiting) with a late flag.
-- ---------------------------------------------------------------------------
create function public.staff_multi_day_jobs()
returns table (
  job_id uuid,
  case_id uuid,
  job_status public.job_status,
  trade public.trade,
  visit_no smallint,
  next_visit_start timestamptz,
  late boolean,
  pending_extension boolean,
  done_note text,
  left_note text,
  address text,
  customer_name text,
  customer_phone text,
  pro_name text,
  pro_phone text,
  pro_no_shows integer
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
  select j.id, c.id, j.status, c.trade, j.visit_no, j.next_visit_start,
         j.status = 'accepted' and j.next_visit_start is not null and now() > j.next_visit_start + interval '30 minutes',
         exists (select 1 from public.job_extensions e where e.job_id = j.id and e.status = 'pending'),
         x.done_note, x.left_note,
         h.address_line || coalesce(', ' || h.landmark, '') || ' - ' || h.pincode,
         cp.full_name, cp.phone, pp.full_name, pp.phone, p.no_show_count
    from public.jobs j
    join public.cases c on c.id = j.case_id
    join public.homes h on h.id = c.home_id
    left join public.profiles cp on cp.id = c.customer_id
    left join public.profiles pp on pp.id = j.pro_id
    left join public.pros p on p.id = j.pro_id
    left join lateral (
      select e.done_note, e.left_note from public.job_extensions e
       where e.case_id = c.id order by e.created_at desc limit 1
    ) x on true
   where j.status in ('requested', 'accepted', 'en_route', 'arrived', 'started')
     and (j.visit_no > 1 or exists (select 1 from public.job_extensions e where e.job_id = j.id and e.status = 'pending'))
   order by 7 desc, j.next_visit_start nulls last
   limit 200;
end;
$$;

-- Staff: give a job that is between visits to another expert, for a new slot. The current job is
-- cancelled (its visits stay on record) and a new job for the same case and visit is offered to
-- other pros. If the visit was late, the old pro gets a no-show strike.
-- Errors: not_found, invalid_step, invalid_slot, slot_unavailable, reason_required.
create function public.staff_reassign_job(p_job_id uuid, p_slot_start timestamptz, p_note text)
returns uuid
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_job public.jobs;
  v_new uuid;
begin
  if not private.is_staff() then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  if char_length(btrim(coalesce(p_note, ''))) < 3 then
    raise exception using errcode = 'P0001', message = 'reason_required';
  end if;
  select * into v_job from public.jobs where id = p_job_id for update;
  if not found then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  if v_job.status <> 'accepted' or v_job.visit_no < 2 then
    raise exception using errcode = 'P0001', message = 'invalid_step';
  end if;
  perform private.check_slot(p_slot_start);

  if now() > v_job.next_visit_start + interval '30 minutes' then
    update public.pros set no_show_count = no_show_count + 1 where id = v_job.pro_id;
  end if;
  update public.jobs set status = 'cancelled', cancelled_at = now() where id = p_job_id;
  insert into public.jobs (case_id, visit_no, next_visit_start, next_visit_end)
  values (v_job.case_id, v_job.visit_no, p_slot_start, p_slot_start + interval '2 hours')
  returning id into v_new;
  perform private.match_job(v_new);
  return v_new;
end;
$$;

-- ---------------------------------------------------------------------------
-- Function privileges
-- ---------------------------------------------------------------------------
revoke all on function public.request_extension(uuid, public.extension_reason, text, text, timestamptz),
  public.respond_extension(uuid, boolean), public.staff_multi_day_jobs(),
  public.staff_reassign_job(uuid, timestamptz, text) from public, anon;
grant execute on function public.request_extension(uuid, public.extension_reason, text, text, timestamptz),
  public.respond_extension(uuid, boolean), public.staff_multi_day_jobs(),
  public.staff_reassign_job(uuid, timestamptz, text) to authenticated;
