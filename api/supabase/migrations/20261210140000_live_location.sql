-- Live tracking: the expert's phone shares its position while a job is accepted or on the way, and the
-- customer of that job (only) can read it while the expert is on the way. Positions older than
-- 10 minutes are not shown, so a stale dot never looks live.

alter table public.pros add column last_location_at timestamptz;

-- Called by the pro app every few seconds while it is open on an accepted / on-the-way job.
-- Outside such a job the call does nothing, so a pro's position is not recorded between jobs.
create function public.pro_ping_location(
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
  -- Very rough fixes (over 2 km) would make the dot jump around; ignore them.
  if p_accuracy_m is not null and p_accuracy_m > 2000 then
    return;
  end if;
  if not exists (select 1 from public.jobs where pro_id = v_uid and status in ('accepted', 'en_route')) then
    return;
  end if;
  update public.pros
     set last_location = extensions.st_setsrid(extensions.st_makepoint(p_lng, p_lat), 4326)::extensions.geography,
         last_location_at = now()
   where id = v_uid;
end;
$$;

-- What the customer's tracking map needs for one job. The expert's position is returned only while
-- the job is on the way and the last fix is fresh; the home pin whenever the home has one.
create function public.job_live_location(p_job_id uuid)
returns table (
  job_status text,
  home_id uuid,
  home_lat double precision,
  home_lng double precision,
  expert_lat double precision,
  expert_lng double precision,
  expert_at timestamptz
)
language sql
stable
security definer
set search_path = ''
as $$
  select j.status::text,
         h.id,
         extensions.st_y(h.location::extensions.geometry),
         extensions.st_x(h.location::extensions.geometry),
         case when live then extensions.st_y(p.last_location::extensions.geometry) end,
         case when live then extensions.st_x(p.last_location::extensions.geometry) end,
         case when live then p.last_location_at end
    from public.jobs j
    join public.cases c on c.id = j.case_id
    join public.homes h on h.id = c.home_id
    left join public.pros p on p.id = j.pro_id
    cross join lateral (
      select j.status = 'en_route'
             and p.last_location is not null
             and p.last_location_at > now() - interval '10 minutes' as live
    ) l
   where j.id = p_job_id
     and c.customer_id = auth.uid();
$$;

revoke all on function public.pro_ping_location(double precision, double precision, integer) from public, anon;
revoke all on function public.job_live_location(uuid) from public, anon;
grant execute on function public.pro_ping_location(double precision, double precision, integer) to authenticated;
grant execute on function public.job_live_location(uuid) to authenticated;
