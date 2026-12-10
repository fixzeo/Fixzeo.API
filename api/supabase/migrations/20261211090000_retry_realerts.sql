-- "Search again" re-alerts experts who missed the first alert.
--
-- job_offers is keyed by (job_id, pro_id) and match_job never offers a job twice to the same pro,
-- so after a search ran out, "Search again" alerted nobody when the only nearby expert had
-- simply let the first alert expire. Expired alerts are now cleared before the new search;
-- experts who declined are still not asked again.

create or replace function public.retry_now_search(p_case_id uuid)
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
  delete from public.job_offers
   where job_id = v_job.id
     and (status = 'expired' or (status = 'pending' and expires_at <= now()));
  update public.jobs set search_started_at = now() where id = v_job.id;
  perform private.match_job(v_job.id);
end;
$$;
