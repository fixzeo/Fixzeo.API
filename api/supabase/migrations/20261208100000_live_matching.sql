-- Live matching (plan 9.1), like ride-hailing: a customer books a Quick Fix "now", the nearest
-- free pros for that trade get an alert (3 at a time, 45 seconds to accept), and the first to
-- accept wins with one atomic update. Then the job moves on: on the way -> arrived ->
-- started (customer's 4-digit code) -> work done.
--
-- Matching runs inside the RPCs both apps already poll (booking_live_status for the customer,
-- pro_offers for pros), so no background worker is needed yet. A pg_cron tick or Realtime can
-- be added later without changing the apps.
--
-- Also: scheduled bookings may now be made up to 30 days ahead (the app shows "tomorrow" by
-- default and a custom date picker for later).

-- ---------------------------------------------------------------------------
-- Operating settings (server-only). Instant bookings are taken between these IST hours.
-- ---------------------------------------------------------------------------
create table private.settings (
  key text primary key,
  value text not null
);
insert into private.settings (key, value) values ('now_start_hour', '7'), ('now_end_hour', '21');

-- ---------------------------------------------------------------------------
-- Cases booked for "now"
-- ---------------------------------------------------------------------------
alter table public.cases add column requested_now boolean not null default false;

-- ---------------------------------------------------------------------------
-- Jobs and offers
-- ---------------------------------------------------------------------------
create table public.jobs (
  id uuid primary key default gen_random_uuid(),
  case_id uuid not null references public.cases (id) on delete cascade,
  pro_id uuid references public.pros (id),
  status public.job_status not null default 'requested',
  search_started_at timestamptz not null default now(),
  search_round integer not null default 0,
  -- Shown to the customer only (via job_status); the pro must type it to start work.
  start_code text not null default lpad((floor(random() * 10000))::int::text, 4, '0'),
  accepted_at timestamptz,
  en_route_at timestamptz,
  arrived_at timestamptz,
  started_at timestamptz,
  work_done_at timestamptz,
  cancelled_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  constraint jobs_pro_when_accepted check (status in ('requested', 'cancelled') or pro_id is not null)
);
create unique index jobs_one_open_per_case on public.jobs (case_id) where status <> 'cancelled';
create index jobs_pro_idx on public.jobs (pro_id, status);

create trigger jobs_updated_at before update on public.jobs
  for each row execute function private.set_updated_at();

create table public.job_offers (
  job_id uuid not null references public.jobs (id) on delete cascade,
  pro_id uuid not null references public.pros (id) on delete cascade,
  round integer not null,
  status text not null default 'pending' check (status in ('pending', 'accepted', 'declined', 'expired', 'withdrawn')),
  offered_at timestamptz not null default now(),
  expires_at timestamptz not null,
  responded_at timestamptz,
  primary key (job_id, pro_id)
);
create index job_offers_pro_pending_idx on public.job_offers (pro_id) where status = 'pending';

-- Apps read jobs and offers only through the functions below; staff read the tables directly.
revoke all on public.jobs, public.job_offers from anon, authenticated;
grant select (id, case_id, pro_id, status, search_started_at, accepted_at, en_route_at, arrived_at,
              started_at, work_done_at, cancelled_at, created_at, updated_at)
  on public.jobs to authenticated;
grant select on public.job_offers to authenticated;
alter table public.jobs enable row level security;
alter table public.job_offers enable row level security;

create policy "Customers read jobs of their cases; pros read their jobs; staff read all" on public.jobs
  for select to authenticated
  using (
    pro_id = (select auth.uid())
    or (select private.is_staff())
    or exists (select 1 from public.cases c where c.id = case_id and c.customer_id = (select auth.uid()))
  );
create policy "Pros read their own offers; staff read all" on public.job_offers
  for select to authenticated
  using (pro_id = (select auth.uid()) or (select private.is_staff()));

-- ---------------------------------------------------------------------------
-- Matching (plan 9.1): top 3 free pros, 45 s to accept, radius 5 km widening to 10 km after 60 s.
-- Distance is used when both the home and the pro have a location; otherwise pros of the same
-- zone are offered, higher level first.
-- ---------------------------------------------------------------------------
create function private.match_job(p_job_id uuid)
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
  v_radius_m integer;
begin
  -- Lock the job so two callers never send overlapping rounds.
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

  select c.trade, c.customer_id,
         coalesce(h.zone_id, (select z.id from public.zones z where z.is_active order by z.created_at limit 1)),
         h.location
    into v_trade, v_customer, v_zone, v_location
    from public.cases c
    join public.homes h on h.id = c.home_id
   where c.id = v_job.case_id;

  v_radius_m := case when now() - v_job.search_started_at > interval '60 seconds' then 10000 else 5000 end;

  insert into public.job_offers (job_id, pro_id, round, expires_at)
  select p_job_id, p.id, v_job.search_round + 1, now() + interval '45 seconds'
    from public.pros p
   where p.status = 'active'
     and p.is_online
     and v_trade = any (p.trades)
     and p.id <> v_customer
     and (p.home_zone_id is null or p.home_zone_id = v_zone)
     and not exists (select 1 from public.job_offers o where o.job_id = p_job_id and o.pro_id = p.id)
     -- A pro already on a job is not disturbed.
     and not exists (
       select 1 from public.jobs j
        where j.pro_id = p.id and j.status in ('accepted', 'en_route', 'arrived', 'started')
     )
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

-- Run matching for every open job (called from the apps' polls; later from pg_cron).
create function private.match_open_jobs()
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_id uuid;
begin
  for v_id in select id from public.jobs where status = 'requested' loop
    perform private.match_job(v_id);
  end loop;
end;
$$;

-- ---------------------------------------------------------------------------
-- Slots: today (90 min ahead) up to 30 days ahead. Rules match packages/shared/src/BookingSlots.ts.
-- ---------------------------------------------------------------------------
create or replace function private.check_slot(p_slot_start timestamptz)
returns void
language plpgsql
stable
set search_path = ''
as $$
declare
  v_local timestamp := p_slot_start at time zone 'Asia/Kolkata';
begin
  if p_slot_start is null
     or extract(hour from v_local)::int not in (8, 10, 12, 14, 16, 18)
     or date_trunc('hour', v_local) <> v_local then
    raise exception using errcode = 'P0001', message = 'invalid_slot';
  end if;
  if p_slot_start < now() + interval '90 minutes'
     or v_local::date > (now() at time zone 'Asia/Kolkata')::date + 30 then
    raise exception using errcode = 'P0001', message = 'slot_unavailable';
  end if;
end;
$$;

-- ---------------------------------------------------------------------------
-- book_case: p_slot_start = null books a Quick Fix for now (within the now_* hours in
-- private.settings, IST) and starts matching.
-- Everything else is unchanged from the bookings migration.
-- ---------------------------------------------------------------------------
create or replace function public.book_case(
  p_case_id uuid,
  p_home_id uuid,
  p_trade public.trade,
  p_items jsonb,
  p_slot_start timestamptz,
  p_description text default null
)
returns uuid
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_user uuid := auth.uid();
  v_tier smallint;
  v_description text := nullif(btrim(coalesce(p_description, '')), '');
  v_rows int;
  v_distinct int;
  v_matched int;
  v_quick int;
  v_diagnose int;
  v_qty_ok boolean;
  v_total bigint;
  v_max_qty int;
  v_job_type public.job_type;
  v_title text;
  v_now boolean := p_slot_start is null;
  v_hour int := extract(hour from (now() at time zone 'Asia/Kolkata'))::int;
  v_job_id uuid;
begin
  if v_user is null then
    raise exception using errcode = '42501', message = 'not_signed_in';
  end if;

  if exists (select 1 from public.cases where id = p_case_id and customer_id = v_user) then
    return p_case_id;
  end if;

  select coalesce(
           z.city_tier,
           (select az.city_tier from public.zones az where az.is_active order by az.created_at limit 1)
         )
    into v_tier
    from public.homes h
    left join public.zones z on z.id = h.zone_id
   where h.id = p_home_id and h.owner_id = v_user;
  if not found then
    raise exception using errcode = 'P0001', message = 'home_not_found';
  end if;
  if v_tier is null then
    raise exception using errcode = 'P0001', message = 'no_service_area';
  end if;

  if (select count(*) from public.cases
       where customer_id = v_user and status in ('new', 'triaged', 'inspection_booked', 'scheduled', 'in_progress')) >= 5 then
    raise exception using errcode = 'P0001', message = 'too_many_open';
  end if;

  if p_items is null or jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items) > 10 then
    raise exception using errcode = 'P0001', message = 'invalid_items';
  end if;
  if exists (
    select 1 from jsonb_array_elements(p_items) e
     where jsonb_typeof(e) <> 'object'
        or coalesce(e ->> 'service_id', '') !~ '^[0-9a-fA-F-]{36}$'
        or coalesce(e ->> 'quantity', '') !~ '^[0-9]{1,2}$'
  ) then
    raise exception using errcode = 'P0001', message = 'invalid_items';
  end if;

  with req as (
    select (e ->> 'service_id')::uuid as service_id, (e ->> 'quantity')::int as quantity
      from jsonb_array_elements(p_items) e
  )
  select count(*),
         count(distinct r.service_id),
         count(rc.price_paise),
         count(*) filter (where s.job_type = 'quick_fix'),
         count(*) filter (where s.job_type = 'diagnose_and_fix'),
         coalesce(bool_and(r.quantity between 1 and 10), true),
         coalesce(sum(rc.price_paise::bigint * r.quantity), 0),
         coalesce(max(r.quantity), 0)
    into v_rows, v_distinct, v_matched, v_quick, v_diagnose, v_qty_ok, v_total, v_max_qty
    from req r
    left join public.services s on s.id = r.service_id and s.is_active and s.trade = p_trade
    left join public.rate_card rc on rc.service_id = s.id and rc.city_tier = v_tier;

  if v_distinct <> v_rows or v_matched <> v_rows or not v_qty_ok then
    raise exception using errcode = 'P0001', message = 'invalid_items';
  end if;

  if v_rows > 0 and v_quick = v_rows then
    v_job_type := 'quick_fix';
    if v_total < 14900 then
      raise exception using errcode = 'P0001', message = 'below_minimum';
    end if;
  elsif v_rows = 0 or (v_rows = 1 and v_diagnose = 1 and v_max_qty = 1) then
    v_job_type := 'diagnose_and_fix';
    if v_description is null or char_length(v_description) < 10 then
      raise exception using errcode = 'P0001', message = 'description_required';
    end if;
  else
    raise exception using errcode = 'P0001', message = 'invalid_items';
  end if;

  if v_description is not null and char_length(v_description) > 2000 then
    raise exception using errcode = 'P0001', message = 'invalid_items';
  end if;

  if v_now then
    -- Instant booking: fixed-price Quick Fix only, during working hours.
    if v_job_type <> 'quick_fix'
       or v_hour < (select value::int from private.settings where key = 'now_start_hour')
       or v_hour >= (select value::int from private.settings where key = 'now_end_hour') then
      raise exception using errcode = 'P0001', message = 'now_unavailable';
    end if;
  else
    perform private.check_slot(p_slot_start);
  end if;

  if v_rows = 0 then
    v_title := initcap(p_trade::text) || ' problem';
  else
    select s.name_en || case when v_rows > 1 then ' + ' || (v_rows - 1) || ' more' else '' end
      into v_title
      from jsonb_array_elements(p_items) e
      join public.services s on s.id = (e ->> 'service_id')::uuid
     order by s.sort_order
     limit 1;
  end if;

  insert into public.cases (
    id, customer_id, home_id, trade, job_type, status, title, description,
    slot_start, slot_end, city_tier, estimate_paise, requested_now
  ) values (
    p_case_id, v_user, p_home_id, p_trade, v_job_type, 'new', left(v_title, 120), v_description,
    p_slot_start, p_slot_start + interval '2 hours', v_tier, case when v_rows = 0 then null else v_total end, v_now
  );

  insert into public.case_items (case_id, service_id, quantity, unit_price_paise)
  select p_case_id, (e ->> 'service_id')::uuid, (e ->> 'quantity')::int, rc.price_paise
    from jsonb_array_elements(p_items) e
    join public.rate_card rc on rc.service_id = (e ->> 'service_id')::uuid and rc.city_tier = v_tier;

  if v_now then
    insert into public.jobs (case_id) values (p_case_id) returning id into v_job_id;
    perform private.match_job(v_job_id);
  end if;

  return p_case_id;
end;
$$;

-- ---------------------------------------------------------------------------
-- cancel_case: free until the pro is on the way.
-- ---------------------------------------------------------------------------
create or replace function public.cancel_case(p_case_id uuid)
returns void
language plpgsql
security definer
set search_path = ''
as $$
begin
  if exists (
    select 1 from public.jobs
     where case_id = p_case_id and status in ('en_route', 'arrived', 'started', 'work_done', 'paid', 'closed')
  ) then
    raise exception using errcode = 'P0001', message = 'cannot_cancel';
  end if;

  update public.cases
     set status = 'cancelled', cancelled_at = now()
   where id = p_case_id
     and customer_id = auth.uid()
     and status in ('new', 'triaged', 'inspection_booked', 'scheduled');
  if not found then
    raise exception using errcode = 'P0001', message = 'cannot_cancel';
  end if;

  update public.job_offers o
     set status = 'withdrawn', responded_at = now()
    from public.jobs j
   where j.id = o.job_id and j.case_id = p_case_id and o.status = 'pending';
  update public.jobs
     set status = 'cancelled', cancelled_at = now()
   where case_id = p_case_id and status <> 'cancelled';
end;
$$;

-- ---------------------------------------------------------------------------
-- Customer: live status of a booking (polled every few seconds while the screen is open).
-- ---------------------------------------------------------------------------
create function public.booking_live_status(p_case_id uuid)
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
           -- Shown until work starts, so the customer can give it to the pro at the door.
           'start_code', case when j.status in ('accepted', 'en_route', 'arrived') then j.start_code end,
           'pro', case when p.id is null then null else jsonb_build_object(
                    'name', p.full_name,
                    'level', p.level,
                    'jobs_done', (select count(*) from public.jobs d where d.pro_id = p.id and d.status in ('work_done', 'paid', 'closed'))
                  ) end
         )
    into v_result
    from public.jobs j
    left join public.pros p on p.id = j.pro_id
   where j.id = v_job.id;
  return v_result;
end;
$$;

-- ---------------------------------------------------------------------------
-- Pro: incoming offers. Address details are withheld until the pro accepts.
-- ---------------------------------------------------------------------------
create function public.pro_offers()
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
             'requested_now', c.requested_now,
             'slot_start', c.slot_start,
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

-- Pro: accept. The first pro to accept wins; everyone else's offer is withdrawn.
create function public.accept_offer(p_job_id uuid)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_pro uuid := auth.uid();
begin
  update public.jobs j
     set status = 'accepted', pro_id = v_pro, accepted_at = now()
   where j.id = p_job_id
     and j.status = 'requested'
     and exists (
       select 1 from public.job_offers o
        where o.job_id = j.id and o.pro_id = v_pro and o.status = 'pending' and o.expires_at > now()
     );
  if not found then
    raise exception using errcode = 'P0001', message = 'offer_taken';
  end if;

  update public.job_offers
     set status = case when pro_id = v_pro then 'accepted' else 'withdrawn' end, responded_at = now()
   where job_id = p_job_id and status = 'pending';
  update public.cases c
     set status = 'scheduled'
    from public.jobs j
   where j.id = p_job_id and c.id = j.case_id and c.status in ('new', 'triaged');
end;
$$;

-- Pro: decline (no penalty, plan 13). The next pro is alerted straight away.
create function public.decline_offer(p_job_id uuid)
returns void
language plpgsql
security definer
set search_path = ''
as $$
begin
  update public.job_offers
     set status = 'declined', responded_at = now()
   where job_id = p_job_id and pro_id = auth.uid() and status = 'pending';
  perform private.match_job(p_job_id);
end;
$$;

-- Pro: current jobs with the full address.
create function public.pro_jobs()
returns jsonb
language sql
security definer
set search_path = ''
as $$
  select coalesce(jsonb_agg(jsonb_build_object(
           'job_id', j.id,
           'status', j.status,
           'trade', c.trade,
           'requested_now', c.requested_now,
           'slot_start', c.slot_start,
           'estimate_paise', c.estimate_paise,
           'description', c.description,
           'customer_name', split_part(coalesce(pr.full_name, ''), ' ', 1),
           'address', h.address_line || coalesce(', ' || h.landmark, '') || ' - ' || h.pincode,
           'items', (select coalesce(jsonb_agg(jsonb_build_object(
                       'name_en', s.name_en, 'name_hi', s.name_hi, 'quantity', ci.quantity) order by s.sort_order), '[]'::jsonb)
                       from public.case_items ci join public.services s on s.id = ci.service_id
                      where ci.case_id = c.id)
         ) order by j.accepted_at), '[]'::jsonb)
    from public.jobs j
    join public.cases c on c.id = j.case_id
    join public.homes h on h.id = c.home_id
    left join public.profiles pr on pr.id = c.customer_id
   where j.pro_id = auth.uid() and j.status in ('accepted', 'en_route', 'arrived', 'started');
$$;

-- Pro: move a job forward. 'started' needs the customer's 4-digit code.
create function public.advance_job(p_job_id uuid, p_to public.job_status, p_code text default null)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_job public.jobs;
begin
  select * into v_job from public.jobs where id = p_job_id and pro_id = auth.uid() for update;
  if not found then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  if not (
       (v_job.status = 'accepted' and p_to = 'en_route')
    or (v_job.status = 'en_route' and p_to = 'arrived')
    or (v_job.status = 'arrived' and p_to = 'started')
    or (v_job.status = 'started' and p_to = 'work_done')
  ) then
    raise exception using errcode = 'P0001', message = 'invalid_step';
  end if;
  if p_to = 'started' and coalesce(p_code, '') <> v_job.start_code then
    raise exception using errcode = 'P0001', message = 'wrong_code';
  end if;

  update public.jobs
     set status = p_to,
         en_route_at = case when p_to = 'en_route' then now() else en_route_at end,
         arrived_at = case when p_to = 'arrived' then now() else arrived_at end,
         started_at = case when p_to = 'started' then now() else started_at end,
         work_done_at = case when p_to = 'work_done' then now() else work_done_at end
   where id = p_job_id;
  update public.cases
     set status = case p_to when 'started' then 'in_progress'::public.case_status
                            when 'work_done' then 'completed'::public.case_status
                            else status end
   where id = v_job.case_id;
end;
$$;

-- ---------------------------------------------------------------------------
-- Pros: a pro may go online only while active (already enforced by RLS); going offline
-- withdraws their pending offers so the next pro is alerted.
-- ---------------------------------------------------------------------------
create function private.pro_went_offline()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if old.is_online and not new.is_online then
    update public.job_offers set status = 'withdrawn', responded_at = now()
     where pro_id = new.id and status = 'pending';
  end if;
  return new;
end;
$$;
create trigger pros_offline after update of is_online on public.pros
  for each row execute function private.pro_went_offline();

-- ---------------------------------------------------------------------------
-- Function privileges
-- ---------------------------------------------------------------------------
revoke execute on function private.match_job(uuid), private.match_open_jobs() from public, anon, authenticated;
revoke execute on function public.booking_live_status(uuid), public.pro_offers(), public.accept_offer(uuid),
  public.decline_offer(uuid), public.pro_jobs(), public.advance_job(uuid, public.job_status, text)
  from public, anon;
grant execute on function public.booking_live_status(uuid), public.pro_offers(), public.accept_offer(uuid),
  public.decline_offer(uuid), public.pro_jobs(), public.advance_job(uuid, public.job_status, text)
  to authenticated;
