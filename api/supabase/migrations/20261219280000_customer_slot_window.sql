-- A customer books for today or tomorrow only. The instant option is the first choice; a time slot is the backup
-- (and the choice for someone who wants a visit later today or tomorrow). Nobody books a slot five days away and
-- then does not come home. Only the customer's own booking and "move my instant booking to a slot" use this stricter
-- window: an expert's multi-day extension and staff reassignments keep the 30 day window of check_slot.

create function private.check_customer_slot(p_slot_start timestamptz)
returns void
language plpgsql
stable
set search_path = ''
as $$
begin
  perform private.check_slot(p_slot_start);
  if (p_slot_start at time zone 'Asia/Kolkata')::date > (now() at time zone 'Asia/Kolkata')::date + 1 then
    raise exception using errcode = 'P0001', message = 'slot_unavailable';
  end if;
end;
$$;
revoke execute on function private.check_customer_slot(timestamptz) from public, anon, authenticated;

CREATE OR REPLACE FUNCTION public.book_case(p_case_id uuid, p_home_id uuid, p_trade trade, p_items jsonb, p_slot_start timestamp with time zone, p_description text DEFAULT NULL::text)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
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
    perform private.check_customer_slot(p_slot_start);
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
$function$;

CREATE OR REPLACE FUNCTION public.move_now_to_slot(p_case_id uuid, p_slot_start timestamp with time zone)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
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
  perform private.check_customer_slot(p_slot_start);

  update public.job_offers set status = 'withdrawn', responded_at = now()
   where job_id = v_job.id and status = 'pending';
  update public.jobs set status = 'cancelled', cancelled_at = now() where id = v_job.id;
  update public.cases
     set requested_now = false, slot_start = p_slot_start, slot_end = p_slot_start + interval '2 hours'
   where id = p_case_id;
  insert into public.jobs (case_id) values (p_case_id) returning id into v_new;
  perform private.match_job(v_new);
end;
$function$;
