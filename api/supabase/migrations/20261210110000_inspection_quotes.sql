-- Inspection and quote workflow ("Describe the problem" bookings).
--
--   1. The customer books a Rs 99 inspection visit for a trade (book_case, unchanged).
--   2. Scheduled bookings are now offered to pros straight away (before this, only "now" bookings
--      created a job). The pro accepts; the case becomes inspection_booked (a scheduled quick fix
--      becomes scheduled, as before).
--   3. At the door the pro types the customer's code: the case becomes inspected.
--   4. The pro builds a quote from the catalogue (submit_quote): quick fixes at their fixed price,
--      after-inspection services at a price between the rate card and rate card x quote_max_factor.
--      The case becomes quoted.
--   5. The customer approves (the visit fee is waived, the quote is the bill) or declines (only the
--      visit fee is due, the visit is closed) with respond_quote.
--   6. After approval the pro does the work and marks it done. If more work turns up, the pro sends
--      a revised quote and the customer approves again.
--
-- Prices are never trusted from the apps: the server checks every quote line against the rate card.

-- ---------------------------------------------------------------------------
-- Settings
-- ---------------------------------------------------------------------------
insert into private.settings (key, value) values
  ('quote_max_factor', '2'),          -- after-inspection price may be up to 2x the rate card
  ('scheduled_offer_minutes', '10')   -- how long a pro has to accept a scheduled booking
on conflict (key) do nothing;

-- ---------------------------------------------------------------------------
-- Quote on the case
-- ---------------------------------------------------------------------------
alter table public.cases
  add column quote_total_paise integer check (quote_total_paise >= 0),
  add column quote_note text check (char_length(quote_note) <= 500),
  add column quoted_at timestamptz,
  add column quote_decided_at timestamptz;

create table public.quote_items (
  case_id uuid not null references public.cases (id) on delete cascade,
  service_id uuid not null references public.services (id) on delete restrict,
  quantity smallint not null check (quantity between 1 and 10),
  unit_price_paise integer not null check (unit_price_paise >= 0),
  created_at timestamptz not null default now(),
  primary key (case_id, service_id)
);
comment on table public.quote_items is 'Lines of the quote a pro sends after an inspection visit. Written only by submit_quote.';

revoke all on public.quote_items from anon, authenticated;
grant select on public.quote_items to authenticated;
alter table public.quote_items enable row level security;

create policy "Customer, assigned pro and staff read quote lines" on public.quote_items
  for select to authenticated
  using (
    (select private.is_staff())
    or exists (select 1 from public.cases c where c.id = case_id and c.customer_id = (select auth.uid()))
    or exists (
      select 1 from public.jobs j
       where j.case_id = quote_items.case_id and j.pro_id = (select auth.uid()) and j.status <> 'cancelled'
    )
  );

-- ---------------------------------------------------------------------------
-- Matching: scheduled bookings get a longer accept window, and a pro busy on a live job may still
-- accept a booking for a later slot. Everything else is unchanged from live_matching.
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

  select c.trade, c.customer_id, c.requested_now,
         coalesce(h.zone_id, (select z.id from public.zones z where z.is_active order by z.created_at limit 1)),
         h.location
    into v_trade, v_customer, v_now, v_zone, v_location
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
     and (not v_now or not exists (
       select 1 from public.jobs j
        where j.pro_id = p.id and j.status in ('accepted', 'en_route', 'arrived', 'started')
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

-- Every scheduled booking gets a job when it is created, so pros are alerted. ("Now" bookings
-- already create theirs inside book_case.)
create function private.dispatch_scheduled_case()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_job_id uuid;
begin
  insert into public.jobs (case_id) values (new.id) returning id into v_job_id;
  perform private.match_job(v_job_id);
  return new;
end;
$$;

create trigger cases_dispatch_scheduled after insert on public.cases
  for each row when (not new.requested_now and new.slot_start is not null)
  execute function private.dispatch_scheduled_case();

-- Scheduled bookings made before this migration: give the open ones a job too.
insert into public.jobs (case_id)
select c.id
  from public.cases c
 where not c.requested_now
   and c.slot_start > now()
   and c.status in ('new', 'triaged')
   and not exists (select 1 from public.jobs j where j.case_id = c.id and j.status <> 'cancelled');

-- Pro accepts: an inspection visit becomes inspection_booked, anything else scheduled.
create or replace function public.accept_offer(p_job_id uuid)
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
     set status = case when c.job_type = 'diagnose_and_fix' then 'inspection_booked'::public.case_status
                       else 'scheduled'::public.case_status end
    from public.jobs j
   where j.id = p_job_id and c.id = j.case_id and c.status in ('new', 'triaged');
end;
$$;

-- ---------------------------------------------------------------------------
-- Pro moves a job forward. For an inspection visit, starting means "inspecting", and the work can
-- be marked done only after the customer approved the quote.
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
  update public.cases
     set status = case
                    when p_to = 'started' and job_type = 'diagnose_and_fix' then 'inspected'::public.case_status
                    when p_to = 'started' then 'in_progress'::public.case_status
                    when p_to = 'work_done' then 'completed'::public.case_status
                    else status
                  end
   where id = v_job.case_id;
end;
$$;

-- ---------------------------------------------------------------------------
-- Pro: services that can go on the quote for a job, with the allowed price range.
-- Quick fixes are fixed price (min = max); after-inspection services may be raised up to the factor.
-- ---------------------------------------------------------------------------
create function public.pro_quote_options(p_job_id uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_case public.cases;
  v_factor numeric := (select value::numeric from private.settings where key = 'quote_max_factor');
begin
  select c.* into v_case
    from public.jobs j join public.cases c on c.id = j.case_id
   where j.id = p_job_id and j.pro_id = auth.uid() and j.status <> 'cancelled';
  if not found then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;

  return coalesce((
    select jsonb_agg(jsonb_build_object(
             'service_id', s.id,
             'code', s.code,
             'job_type', s.job_type,
             'name_en', s.name_en,
             'name_hi', s.name_hi,
             'category_en', cat.name_en,
             'category_hi', cat.name_hi,
             'min_paise', rc.price_paise,
             'max_paise', case when s.job_type = 'after_inspection' then floor(rc.price_paise * v_factor)::int else rc.price_paise end
           ) order by (s.job_type <> 'after_inspection'), cat.sort_order, s.sort_order)
      from public.services s
      join public.rate_card rc on rc.service_id = s.id and rc.city_tier = v_case.city_tier
      left join public.service_categories cat on cat.id = s.category_id
     where s.trade = v_case.trade
       and s.is_active
       and coalesce(cat.is_active, true)
       and s.job_type in ('quick_fix', 'after_inspection')
  ), '[]'::jsonb);
end;
$$;

-- ---------------------------------------------------------------------------
-- Pro: send (or revise) the quote. p_items: [{"service_id": uuid, "quantity": 1-10, "unit_price_paise": int}]
-- Errors: not_found, invalid_step, invalid_items, price_out_of_range.
-- ---------------------------------------------------------------------------
create function public.submit_quote(p_job_id uuid, p_items jsonb, p_note text default null)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_job public.jobs;
  v_case public.cases;
  v_factor numeric := (select value::numeric from private.settings where key = 'quote_max_factor');
  v_note text := nullif(btrim(coalesce(p_note, '')), '');
  v_rows int;
  v_distinct int;
  v_matched int;
  v_bad_qty int;
  v_bad_price int;
  v_total bigint;
begin
  select * into v_job from public.jobs where id = p_job_id and pro_id = auth.uid() for update;
  if not found then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  select * into v_case from public.cases where id = v_job.case_id for update;
  if v_job.status <> 'started' or v_case.job_type <> 'diagnose_and_fix'
     or v_case.status not in ('inspected', 'quoted', 'approved') then
    raise exception using errcode = 'P0001', message = 'invalid_step';
  end if;

  if p_items is null or jsonb_typeof(p_items) <> 'array'
     or jsonb_array_length(p_items) not between 1 and 15
     or (v_note is not null and char_length(v_note) > 500) then
    raise exception using errcode = 'P0001', message = 'invalid_items';
  end if;
  if exists (
    select 1 from jsonb_array_elements(p_items) e
     where jsonb_typeof(e) <> 'object'
        or coalesce(e ->> 'service_id', '') !~ '^[0-9a-fA-F-]{36}$'
        or coalesce(e ->> 'quantity', '') !~ '^[0-9]{1,2}$'
        or coalesce(e ->> 'unit_price_paise', '') !~ '^[0-9]{1,9}$'
  ) then
    raise exception using errcode = 'P0001', message = 'invalid_items';
  end if;

  with req as (
    select (e ->> 'service_id')::uuid as service_id,
           (e ->> 'quantity')::int as quantity,
           (e ->> 'unit_price_paise')::int as price
      from jsonb_array_elements(p_items) e
  )
  select count(*),
         count(distinct r.service_id),
         count(rc.price_paise),
         count(*) filter (where r.quantity not between 1 and 10),
         count(*) filter (where rc.price_paise is not null and (
           r.price < rc.price_paise
           or r.price > case when s.job_type = 'after_inspection' then floor(rc.price_paise * v_factor) else rc.price_paise end
         )),
         coalesce(sum(r.price::bigint * r.quantity), 0)
    into v_rows, v_distinct, v_matched, v_bad_qty, v_bad_price, v_total
    from req r
    left join public.services s
      on s.id = r.service_id and s.is_active and s.trade = v_case.trade
     and s.job_type in ('quick_fix', 'after_inspection')
     and not exists (select 1 from public.service_categories cat where cat.id = s.category_id and not cat.is_active)
    left join public.rate_card rc on rc.service_id = s.id and rc.city_tier = v_case.city_tier;

  if v_distinct <> v_rows or v_matched <> v_rows or v_bad_qty > 0 then
    raise exception using errcode = 'P0001', message = 'invalid_items';
  end if;
  if v_bad_price > 0 then
    raise exception using errcode = 'P0001', message = 'price_out_of_range';
  end if;

  delete from public.quote_items where case_id = v_case.id;
  insert into public.quote_items (case_id, service_id, quantity, unit_price_paise)
  select v_case.id, (e ->> 'service_id')::uuid, (e ->> 'quantity')::int, (e ->> 'unit_price_paise')::int
    from jsonb_array_elements(p_items) e;

  update public.cases
     set status = 'quoted',
         quote_total_paise = v_total,
         quote_note = v_note,
         quoted_at = now(),
         quote_decided_at = null
   where id = v_case.id;
end;
$$;

-- ---------------------------------------------------------------------------
-- Customer: approve or decline the quote.
--   approve: the quote becomes the bill and the visit fee is waived.
--   decline: only the visit fee is due; the visit is closed.
-- Errors: not_found, invalid_step.
-- ---------------------------------------------------------------------------
create function public.respond_quote(p_case_id uuid, p_approve boolean)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_case public.cases;
  v_visit_fee bigint;
begin
  select * into v_case from public.cases where id = p_case_id and customer_id = auth.uid() for update;
  if not found then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  if v_case.status <> 'quoted' or p_approve is null then
    raise exception using errcode = 'P0001', message = 'invalid_step';
  end if;

  if p_approve then
    update public.cases
       set status = 'approved', estimate_paise = quote_total_paise, quote_decided_at = now()
     where id = p_case_id;
  else
    select coalesce(sum(unit_price_paise::bigint * quantity), 0) into v_visit_fee
      from public.case_items where case_id = p_case_id;
    update public.cases
       set status = 'closed', estimate_paise = v_visit_fee, quote_decided_at = now()
     where id = p_case_id;
    update public.jobs
       set status = 'work_done', work_done_at = now()
     where case_id = p_case_id and status = 'started';
  end if;
end;
$$;

-- ---------------------------------------------------------------------------
-- Pro: current jobs, now with the case and quote details the pro app needs.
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
           'requested_now', c.requested_now,
           'slot_start', c.slot_start,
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
                      where qi.case_id = c.id)
         ) order by j.accepted_at), '[]'::jsonb)
    from public.jobs j
    join public.cases c on c.id = j.case_id
    join public.homes h on h.id = c.home_id
    left join public.profiles pr on pr.id = c.customer_id
   where j.pro_id = auth.uid() and j.status in ('accepted', 'en_route', 'arrived', 'started');
$$;

-- ---------------------------------------------------------------------------
-- Function privileges
-- ---------------------------------------------------------------------------
revoke execute on function private.dispatch_scheduled_case() from public, anon, authenticated;
revoke execute on function public.pro_quote_options(uuid), public.submit_quote(uuid, jsonb, text),
  public.respond_quote(uuid, boolean) from public, anon;
grant execute on function public.pro_quote_options(uuid), public.submit_quote(uuid, jsonb, text),
  public.respond_quote(uuid, boolean) to authenticated;
