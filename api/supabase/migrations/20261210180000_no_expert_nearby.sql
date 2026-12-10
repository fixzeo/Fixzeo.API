-- "Book now" when no expert is nearby.
--
-- Before: an instant booking was accepted anywhere and searched forever, even with nobody online.
-- Now:
--   * Service area: each home gets the zone that covers its pinned location (or, without a pin,
--     its pincode). Bookings for a home outside every active zone fail with no_service_area.
--     The pilot zone covers 25 km around Hyderabad and 500xxx pincodes; staff can change this.
--   * Presence: a pro counts as online for instant jobs only while their app is open (the offers
--     poll marks them seen; seen within 2 minutes). Online pros also share their position for
--     matching; customers still see it only while the expert is on the way to them.
--   * Before booking: now_availability tells the app whether "now" can work (closed, no service
--     area, no expert free within 10 km), and book_case refuses "now" with no_expert_nearby.
--   * Search limit: after now_search_minutes (5) with nobody accepting, no more experts are
--     alerted and the customer chooses: search again, move to a time slot, or cancel free.
--   * Staff see searches that ran out in staff_unmatched_searches.

insert into private.settings (key, value) values ('now_search_minutes', '5') on conflict (key) do nothing;

alter table public.pros add column last_seen_at timestamptz;
alter table public.zones add column pincode_prefixes text[] not null default '{}';

-- Pilot area: 25 km around Hyderabad city centre, plus Hyderabad pincodes (500xxx).
update public.zones
   set boundary = extensions.st_multi(
         extensions.st_buffer(extensions.st_setsrid(extensions.st_makepoint(78.4867, 17.3850), 4326)::extensions.geography, 25000)::extensions.geometry
       )::extensions.geography,
       pincode_prefixes = '{500}',
       city = 'Hyderabad'
 where code = 'pilot-1' and boundary is null;

-- ---------------------------------------------------------------------------
-- Zone of a home: the active zone covering its pin; without a pin, the zone of its pincode.
-- ---------------------------------------------------------------------------
create function private.zone_for_home(p_location extensions.geography, p_pincode text)
returns uuid
language sql
stable
set search_path = ''
as $$
  select z.id
    from public.zones z
   where z.is_active
     and case when p_location is not null
              then z.boundary is not null and extensions.st_covers(z.boundary, p_location)
              else exists (select 1 from unnest(z.pincode_prefixes) pre where p_pincode like pre || '%')
         end
   order by z.created_at
   limit 1;
$$;

create function private.homes_set_zone()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  new.zone_id := private.zone_for_home(new.location, new.pincode);
  return new;
end;
$$;
create trigger homes_set_zone before insert or update of location, pincode, zone_id on public.homes
  for each row execute function private.homes_set_zone();

update public.homes set zone_id = private.zone_for_home(location, pincode);

-- ---------------------------------------------------------------------------
-- Is an expert free for an instant job at this home? Active, online with the app open, right
-- trade, same zone, not on a live visit (or a next visit within 3 hours), and within 10 km when
-- both positions are known.
-- ---------------------------------------------------------------------------
create function private.now_expert_available(p_home_id uuid, p_trade public.trade, p_customer uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (
    select 1
      from public.homes h, public.pros p
     where h.id = p_home_id
       and p.status = 'active'
       and p.is_online
       and p.last_seen_at > now() - interval '2 minutes'
       and p_trade = any (p.trades)
       and p.id <> p_customer
       and (p.home_zone_id is null or p.home_zone_id = h.zone_id)
       and not exists (
         select 1 from public.jobs j
          where j.pro_id = p.id
            and (j.status in ('en_route', 'arrived', 'started')
                 or (j.status = 'accepted' and (j.next_visit_start is null or j.next_visit_start < now() + interval '3 hours')))
       )
       and (h.location is null or p.last_location is null
            or extensions.st_dwithin(p.last_location, h.location, 10000))
  );
$$;

-- Customer: can "now" work for this home and trade?
-- Returns 'available', 'closed', 'no_service_area' or 'no_expert_nearby'. Errors: home_not_found.
create function public.now_availability(p_home_id uuid, p_trade public.trade)
returns text
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_zone uuid;
  v_hour int := extract(hour from (now() at time zone 'Asia/Kolkata'))::int;
begin
  select zone_id into v_zone from public.homes where id = p_home_id and owner_id = auth.uid();
  if not found then
    raise exception using errcode = 'P0001', message = 'home_not_found';
  end if;
  if v_zone is null then
    return 'no_service_area';
  end if;
  if v_hour < (select value::int from private.settings where key = 'now_start_hour')
     or v_hour >= (select value::int from private.settings where key = 'now_end_hour') then
    return 'closed';
  end if;
  if not private.now_expert_available(p_home_id, p_trade, auth.uid()) then
    return 'no_expert_nearby';
  end if;
  return 'available';
end;
$$;

-- Every new booking: the home must be in a service area; an instant one needs a free expert.
create function private.cases_check_area()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if not exists (select 1 from public.homes h join public.zones z on z.id = h.zone_id and z.is_active
                  where h.id = new.home_id) then
    raise exception using errcode = 'P0001', message = 'no_service_area';
  end if;
  if new.requested_now and not private.now_expert_available(new.home_id, new.trade, new.customer_id) then
    raise exception using errcode = 'P0001', message = 'no_expert_nearby';
  end if;
  return new;
end;
$$;
create trigger cases_check_area before insert on public.cases
  for each row execute function private.cases_check_area();

-- ---------------------------------------------------------------------------
-- Matching: as in multi_day_jobs, plus: instant jobs go only to pros whose app is open, and
-- stop alerting once the search limit has passed.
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
     -- "Now": only pros with the app open, not on a live visit or with a next visit within 3 hours.
     and (not v_now or (
       p.last_seen_at > now() - interval '2 minutes'
       and not exists (
         select 1 from public.jobs j
          where j.pro_id = p.id
            and (j.status in ('en_route', 'arrived', 'started')
                 or (j.status = 'accepted' and (j.next_visit_start is null or j.next_visit_start < now() + interval '3 hours')))
       )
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

-- Offers poll: as in multi_day_jobs, and it marks the pro as seen (app open).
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
  update public.pros set last_seen_at = now()
   where id = v_pro and (last_seen_at is null or last_seen_at < now() - interval '20 seconds');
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

-- Position: recorded while the pro is online (for matching) or on the way to a job.
-- Customers see it only on the way (job_live_location).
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
  if not exists (select 1 from public.jobs where pro_id = v_uid and status = 'en_route')
     and not exists (select 1 from public.pros where id = v_uid and status = 'active' and is_online) then
    return;
  end if;
  update public.pros
     set last_location = extensions.st_setsrid(extensions.st_makepoint(p_lng, p_lat), 4326)::extensions.geography,
         last_location_at = now()
   where id = v_uid;
end;
$$;

-- ---------------------------------------------------------------------------
-- Customer: live status, as in multi_day_jobs, plus search_expired.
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
                    'jobs_done', (select count(*) from public.jobs d where d.pro_id = p.id and d.status in ('work_done', 'paid', 'closed'))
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

-- ---------------------------------------------------------------------------
-- Customer: after the search ran out, look again (only if an expert is free now).
-- Errors: not_found, invalid_step, no_expert_nearby.
-- ---------------------------------------------------------------------------
create function public.retry_now_search(p_case_id uuid)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_case public.cases;
  v_job public.jobs;
begin
  select * into v_case from public.cases where id = p_case_id and customer_id = auth.uid();
  if not found then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  select * into v_job from public.jobs where case_id = p_case_id and status = 'requested' for update;
  if not found or not v_case.requested_now or v_job.next_visit_start is not null then
    raise exception using errcode = 'P0001', message = 'invalid_step';
  end if;
  if not private.now_expert_available(v_case.home_id, v_case.trade, v_case.customer_id) then
    raise exception using errcode = 'P0001', message = 'no_expert_nearby';
  end if;
  update public.jobs set search_started_at = now() where id = v_job.id;
  perform private.match_job(v_job.id);
end;
$$;

-- Customer: turn an instant booking that nobody has accepted into a booking for a time slot.
-- Same items and price; experts are alerted for the slot.
-- Errors: not_found, invalid_step, invalid_slot, slot_unavailable.
create function public.move_now_to_slot(p_case_id uuid, p_slot_start timestamptz)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_case public.cases;
  v_job public.jobs;
  v_new uuid;
begin
  select * into v_case from public.cases where id = p_case_id and customer_id = auth.uid() for update;
  if not found then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  select * into v_job from public.jobs where case_id = p_case_id and status = 'requested' for update;
  if not found or not v_case.requested_now or v_case.status not in ('new', 'triaged') then
    raise exception using errcode = 'P0001', message = 'invalid_step';
  end if;
  perform private.check_slot(p_slot_start);

  update public.job_offers set status = 'withdrawn', responded_at = now()
   where job_id = v_job.id and status = 'pending';
  update public.jobs set status = 'cancelled', cancelled_at = now() where id = v_job.id;
  update public.cases
     set requested_now = false, slot_start = p_slot_start, slot_end = p_slot_start + interval '2 hours'
   where id = p_case_id;
  insert into public.jobs (case_id) values (p_case_id) returning id into v_new;
  perform private.match_job(v_new);
end;
$$;

-- ---------------------------------------------------------------------------
-- Staff: instant bookings whose search ran out with nobody accepting (call an expert, or the
-- customer to move it to a slot).
-- ---------------------------------------------------------------------------
create function public.staff_unmatched_searches()
returns table (
  case_id uuid,
  trade public.trade,
  title text,
  search_started_at timestamptz,
  pros_alerted bigint,
  address text,
  customer_name text,
  customer_phone text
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
  select c.id, c.trade, c.title, j.search_started_at,
         (select count(*) from public.job_offers o where o.job_id = j.id),
         h.address_line || coalesce(', ' || h.landmark, '') || ' - ' || h.pincode,
         cp.full_name, cp.phone
    from public.jobs j
    join public.cases c on c.id = j.case_id
    join public.homes h on h.id = c.home_id
    left join public.profiles cp on cp.id = c.customer_id
   where j.status = 'requested'
     and c.requested_now
     and j.next_visit_start is null
     and now() - j.search_started_at
         > make_interval(mins => (select value::int from private.settings where key = 'now_search_minutes'))
   order by j.search_started_at
   limit 100;
end;
$$;

-- ---------------------------------------------------------------------------
-- Function privileges
-- ---------------------------------------------------------------------------
revoke all on function private.zone_for_home(extensions.geography, text), private.homes_set_zone(),
  private.now_expert_available(uuid, public.trade, uuid), private.cases_check_area()
  from public, anon, authenticated;
revoke all on function public.now_availability(uuid, public.trade), public.retry_now_search(uuid),
  public.move_now_to_slot(uuid, timestamptz), public.staff_unmatched_searches() from public, anon;
grant execute on function public.now_availability(uuid, public.trade), public.retry_now_search(uuid),
  public.move_now_to_slot(uuid, timestamptz), public.staff_unmatched_searches() to authenticated;
