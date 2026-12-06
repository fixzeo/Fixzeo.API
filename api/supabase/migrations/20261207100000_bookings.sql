-- Bookings v1: a customer books a Quick Fix (items from the rate card) or a diagnosis visit
-- ("Tell us the problem") for one of their homes, in a 2-hour time slot.
--
-- Prices are never sent by the app. book_case() reads them from rate_card for the home's city
-- tier and stores them on the case, so the customer sees exactly what they agreed to even if
-- the rate card changes later. Slot rules must match packages/shared/src/BookingSlots.ts.

-- ---------------------------------------------------------------------------
-- Case: booking details (written only by book_case / cancel_case)
-- ---------------------------------------------------------------------------
alter table public.cases
  add column slot_start timestamptz,
  add column slot_end timestamptz,
  add column city_tier smallint check (city_tier between 1 and 3),
  add column estimate_paise integer check (estimate_paise >= 0),
  add column cancelled_at timestamptz,
  add constraint cases_slot_order check (slot_end > slot_start);

-- ---------------------------------------------------------------------------
-- Case items: the rate-card lines a customer booked, with the price at booking time
-- ---------------------------------------------------------------------------
create table public.case_items (
  case_id uuid not null references public.cases (id) on delete cascade,
  service_id uuid not null references public.services (id) on delete restrict,
  quantity smallint not null check (quantity between 1 and 10),
  unit_price_paise integer not null check (unit_price_paise >= 0),
  created_at timestamptz not null default now(),
  primary key (case_id, service_id)
);
comment on table public.case_items is 'Rate-card lines of a case. Price copied from rate_card when booked.';

revoke all on public.case_items from anon, authenticated;
grant select on public.case_items to authenticated;
alter table public.case_items enable row level security;

create policy "Read items of own cases; staff read all" on public.case_items
  for select to authenticated
  using (exists (
    select 1 from public.cases c
    where c.id = case_id and (c.customer_id = (select auth.uid()) or (select private.is_staff()))
  ));

-- ---------------------------------------------------------------------------
-- Slot rules (Asia/Kolkata): 2-hour windows starting 08, 10, 12, 14, 16, 18;
-- at least 90 minutes from now; today plus the next 6 days.
-- ---------------------------------------------------------------------------
create function private.check_slot(p_slot_start timestamptz)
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
  if p_slot_start < now() + interval '90 minutes' then
    raise exception using errcode = 'P0001', message = 'slot_unavailable';
  end if;
  if v_local::date > (now() at time zone 'Asia/Kolkata')::date + 6 then
    raise exception using errcode = 'P0001', message = 'slot_unavailable';
  end if;
end;
$$;

-- ---------------------------------------------------------------------------
-- book_case: the only way the apps create a priced booking
--
-- p_items: [{"service_id": uuid, "quantity": 1-10}, ...]
--   * Quick Fix: 1-10 quick_fix services of p_trade, total at least the minimum booking (Rs 149).
--   * Diagnosis: exactly one diagnose_and_fix service of p_trade, or no items (price after visit);
--     a description of the problem is required.
-- p_case_id is chosen by the app, so a retry after a dropped connection never books twice.
-- Errors (message): home_not_found, no_service_area, invalid_items, below_minimum,
--   description_required, invalid_slot, slot_unavailable, too_many_open.
-- ---------------------------------------------------------------------------
create function public.book_case(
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
begin
  if v_user is null then
    raise exception using errcode = '42501', message = 'not_signed_in';
  end if;

  -- Same booking sent again: return it unchanged.
  if exists (select 1 from public.cases where id = p_case_id and customer_id = v_user) then
    return p_case_id;
  end if;

  -- Home must be the customer's. Until zones are matched by location, a home without a zone
  -- uses the first active zone (the launch zone).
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
       where customer_id = v_user and status in ('new', 'triaged', 'inspection_booked', 'scheduled')) >= 5 then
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
    -- One diagnosis visit (quantity 1) or no item at all.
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

  perform private.check_slot(p_slot_start);

  -- Title for staff lists; the apps show item names in the customer's language instead.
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
    slot_start, slot_end, city_tier, estimate_paise
  ) values (
    p_case_id, v_user, p_home_id, p_trade, v_job_type, 'new', left(v_title, 120), v_description,
    p_slot_start, p_slot_start + interval '2 hours', v_tier, case when v_rows = 0 then null else v_total end
  );

  insert into public.case_items (case_id, service_id, quantity, unit_price_paise)
  select p_case_id, (e ->> 'service_id')::uuid, (e ->> 'quantity')::int, rc.price_paise
    from jsonb_array_elements(p_items) e
    join public.rate_card rc on rc.service_id = (e ->> 'service_id')::uuid and rc.city_tier = v_tier;

  return p_case_id;
end;
$$;

-- ---------------------------------------------------------------------------
-- cancel_case: free while no pro is on the way (plan: cancellation policy).
-- Later, once jobs exist, this also checks the job status and charges the fee after "en_route".
-- ---------------------------------------------------------------------------
create function public.cancel_case(p_case_id uuid)
returns void
language plpgsql
security definer
set search_path = ''
as $$
begin
  update public.cases
     set status = 'cancelled', cancelled_at = now()
   where id = p_case_id
     and customer_id = auth.uid()
     and status in ('new', 'triaged', 'inspection_booked', 'scheduled');
  if not found then
    raise exception using errcode = 'P0001', message = 'cannot_cancel';
  end if;
end;
$$;

revoke execute on function public.book_case(uuid, uuid, public.trade, jsonb, timestamptz, text) from public, anon;
revoke execute on function public.cancel_case(uuid) from public, anon;
revoke execute on function private.check_slot(timestamptz) from public, anon, authenticated;
grant execute on function public.book_case(uuid, uuid, public.trade, jsonb, timestamptz, text) to authenticated;
grant execute on function public.cancel_case(uuid) to authenticated;
