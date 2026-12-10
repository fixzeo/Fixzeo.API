-- Multi-day jobs: the next visit may be booked up to 7 calendar days ahead (IST), the same days
-- the pro app lists. Before, the limit was 7 x 24 hours from now, which cut off the last day's slots.
create or replace function public.request_extension(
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
  if (p_slot_start at time zone 'Asia/Kolkata')::date > (now() at time zone 'Asia/Kolkata')::date + 7 then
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
