-- Appliance quotes: a repair line must be for an appliance that is on the booking.
-- Before this, any appliance repair could be quoted on any appliance case.

create or replace function public.submit_quote(p_job_id uuid, p_items jsonb, p_note text default null, p_parts jsonb default '[]'::jsonb)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_job public.jobs;
  v_case public.cases;
  v_factor numeric := (select value::numeric from private.settings where key = 'quote_max_factor');
  v_factor_survey numeric := (select value::numeric from private.settings where key = 'quote_max_factor_survey');
  v_note text := nullif(btrim(coalesce(p_note, '')), '');
  v_rows int;
  v_distinct int;
  v_matched int;
  v_bad_qty int;
  v_bad_price int;
  v_total bigint;
  v_part_rows int;
  v_part_distinct int;
  v_part_matched int;
  v_part_bad int;
  v_parts_total bigint;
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
     or p_parts is null or jsonb_typeof(p_parts) <> 'array'
     or jsonb_array_length(p_parts) > 10
     or (v_note is not null and char_length(v_note) > 500) then
    raise exception using errcode = 'P0001', message = 'invalid_items';
  end if;
  if exists (
    select 1 from jsonb_array_elements(p_items) e
     where jsonb_typeof(e) <> 'object'
        or coalesce(e ->> 'service_id', '') !~ '^[0-9a-fA-F-]{36}$'
        or coalesce(e ->> 'quantity', '') !~ '^[0-9]{1,2}$'
        or coalesce(e ->> 'unit_price_paise', '') !~ '^[0-9]{1,9}$'
  ) or exists (
    select 1 from jsonb_array_elements(p_parts) e
     where jsonb_typeof(e) <> 'object'
        or coalesce(e ->> 'part_id', '') !~ '^[0-9a-fA-F-]{36}$'
        or coalesce(e ->> 'quantity', '') !~ '^[0-9]{1,2}$'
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
           or r.price > case when s.job_type = 'after_inspection'
                             then floor(rc.price_paise * case when s.survey_first then v_factor_survey else v_factor end)
                             else rc.price_paise end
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
  -- An appliance repair line must be for an appliance that is on this booking.
  if exists (
    select 1
      from jsonb_array_elements(p_items) e
      join public.services s on s.id = (e ->> 'service_id')::uuid
     where s.code ~ '^ap_[a-z_]+_repair$'
       and not exists (
         select 1 from public.case_appliances ca
          where ca.case_id = v_case.id
            and 'ap_' || ca.appliance_type || '_repair' = s.code)
  ) then
    raise exception using errcode = 'P0001', message = 'appliance_not_on_booking';
  end if;

  with req as (
    select (e ->> 'part_id')::uuid as part_id, (e ->> 'quantity')::int as quantity
      from jsonb_array_elements(p_parts) e
  )
  select count(*),
         count(distinct r.part_id),
         count(pr.price_paise),
         count(*) filter (where r.quantity not between 1 and 10),
         coalesce(sum(pr.price_paise::bigint * r.quantity), 0)
    into v_part_rows, v_part_distinct, v_part_matched, v_part_bad, v_parts_total
    from req r
    left join public.parts pt on pt.id = r.part_id and pt.is_active and pt.trade = v_case.trade
    left join public.part_rate_card pr on pr.part_id = pt.id and pr.city_tier = v_case.city_tier;

  if v_part_distinct <> v_part_rows or v_part_matched <> v_part_rows or v_part_bad > 0 then
    raise exception using errcode = 'P0001', message = 'invalid_items';
  end if;

  delete from public.quote_items where case_id = v_case.id;
  insert into public.quote_items (case_id, service_id, quantity, unit_price_paise)
  select v_case.id, (e ->> 'service_id')::uuid, (e ->> 'quantity')::int, (e ->> 'unit_price_paise')::int
    from jsonb_array_elements(p_items) e;

  delete from public.quote_parts where case_id = v_case.id;
  insert into public.quote_parts (case_id, part_id, quantity, unit_price_paise)
  select v_case.id, r.part_id, r.quantity, pr.price_paise
    from (select (e ->> 'part_id')::uuid as part_id, (e ->> 'quantity')::int as quantity
            from jsonb_array_elements(p_parts) e) r
    join public.part_rate_card pr on pr.part_id = r.part_id and pr.city_tier = v_case.city_tier;

  update public.cases
     set status = 'quoted',
         quote_total_paise = v_total + v_parts_total,
         parts_total_paise = v_parts_total,
         advice_only = false,
         quote_note = v_note,
         quoted_at = now(),
         quote_decided_at = null
   where id = v_case.id;
end;
$$;
