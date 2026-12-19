-- Priority fee: "add extra to get a faster expert", like Uber.
--
--   * While an instant booking is still looking for an expert, the customer can add a priority fee
--     (whole rupees, up to Rs 100, only upwards). It re-alerts the nearest free experts and restarts the
--     search clock, exactly like "look again". Every offer shows the fee, so the first expert to accept
--     earns it.
--   * The fee is billed with the job: the customer pays bill + fee in cash, and the expert gets 100% of the fee
--     on top of their share of labour and parts. Nothing is charged if nobody accepts or the booking is
--     cancelled (it is only billed when the cash is collected).
--   * A booking moved to a time slot loses its fee: priority only makes sense for an instant request.
--   * The fee is kept apart from the estimate on purpose: the estimate is replaced when a quote is approved.

alter table public.cases
  add column priority_paise integer not null default 0 check (priority_paise between 0 and 10000 and priority_paise % 100 = 0);

alter table public.job_payments
  add column priority_paise integer not null default 0 check (priority_paise >= 0);
alter table public.job_payments drop constraint job_payments_parts_add_up;
alter table public.job_payments
  add constraint job_payments_parts_add_up check (labour_paise + parts_paise + priority_paise = total_paise);

-- Customer: add (or raise) the priority fee of an instant booking that is still searching.
-- p_paise is the whole fee, not an increase. Errors: not_found, invalid_step, invalid_amount, no_expert_nearby.
create function public.add_priority(p_case_id uuid, p_paise integer)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_case public.cases;
  v_job public.jobs;
begin
  select * into v_case from public.cases where id = p_case_id and customer_id = auth.uid() for update;
  if not found then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  select * into v_job from public.jobs where case_id = p_case_id and status = 'requested' for update;
  if not found or not v_case.requested_now or v_job.next_visit_start is not null
     or v_case.status not in ('new', 'triaged') then
    raise exception using errcode = 'P0001', message = 'invalid_step';
  end if;
  if p_paise is null or p_paise <= v_case.priority_paise or p_paise > 10000 or p_paise % 100 <> 0 then
    raise exception using errcode = 'P0001', message = 'invalid_amount';
  end if;
  if not private.now_expert_available(v_case.home_id, v_case.trade, v_case.customer_id) then
    raise exception using errcode = 'P0001', message = 'no_expert_nearby';
  end if;

  update public.cases set priority_paise = p_paise where id = p_case_id;
  delete from public.job_offers
   where job_id = v_job.id
     and (status = 'expired' or (status = 'pending' and expires_at <= now()));
  update public.jobs set search_started_at = now() where id = v_job.id;
  perform private.match_job(v_job.id);
end;
$$;
revoke all on function public.add_priority(uuid, integer) from public, anon;
grant execute on function public.add_priority(uuid, integer) to authenticated;

-- A booking moved to a slot is no longer instant: its priority fee goes.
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
     set requested_now = false, slot_start = p_slot_start, slot_end = p_slot_start + interval '2 hours', priority_paise = 0
   where id = p_case_id;
  insert into public.jobs (case_id) values (p_case_id) returning id into v_new;
  perform private.match_job(v_new);
end;
$function$;

-- Experts see the fee on the offer and on their job.
CREATE OR REPLACE FUNCTION public.pro_offers()
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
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
             'priority_paise', c.priority_paise,
             'area', coalesce(h.landmark || ', ', '') || h.pincode,
             'items', (select coalesce(jsonb_agg(jsonb_build_object(
                         'name_en', s.name_en, 'name_hi', s.name_hi, 'quantity', ci.quantity) order by s.sort_order), '[]'::jsonb)
                         from public.case_items ci join public.services s on s.id = ci.service_id
                        where ci.case_id = c.id),
             'appliances', (select coalesce(jsonb_agg(jsonb_build_object('name_en', at.name_en, 'name_hi', at.name_hi) order by ca.created_at), '[]'::jsonb)
                              from public.case_appliances ca join public.appliance_types at on at.code = ca.appliance_type
                             where ca.case_id = c.id)
           ) order by o.expires_at)
      from public.job_offers o
      join public.jobs j on j.id = o.job_id
      join public.cases c on c.id = j.case_id
      join public.homes h on h.id = c.home_id
     where o.pro_id = v_pro and o.status = 'pending' and o.expires_at > now() and j.status = 'requested'
  ), '[]'::jsonb);
end;
$function$;

CREATE OR REPLACE FUNCTION public.pro_jobs()
 RETURNS jsonb
 LANGUAGE sql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
  select coalesce(jsonb_agg(jsonb_build_object(
           'job_id', j.id,
           'case_id', c.id,
           'role', case when j.pro_id = auth.uid() then 'lead' else 'partner' end,
           'status', j.status,
           'trade', c.trade,
           'job_type', c.job_type,
           'case_status', c.status,
           'requested_now', c.requested_now and j.next_visit_start is null,
           'slot_start', coalesce(j.next_visit_start, c.slot_start),
           'estimate_paise', case when j.pro_id = auth.uid() then c.estimate_paise end,
           'priority_paise', case when j.pro_id = auth.uid() then c.priority_paise end,
           'description', c.description,
           'customer_name', split_part(coalesce(pr.full_name, ''), ' ', 1),
           'address', h.address_line || coalesce(', ' || h.landmark, '') || ' - ' || h.pincode,
           'items', (select coalesce(jsonb_agg(jsonb_build_object(
                       'name_en', s.name_en, 'name_hi', s.name_hi, 'quantity', ci.quantity) order by s.sort_order), '[]'::jsonb)
                       from public.case_items ci join public.services s on s.id = ci.service_id
                      where ci.case_id = c.id),
           'quote_total_paise', case when j.pro_id = auth.uid() then c.quote_total_paise end,
           'quote_note', c.quote_note,
           'quote', (select coalesce(jsonb_agg(jsonb_build_object(
                       'service_id', qi.service_id, 'name_en', s.name_en, 'name_hi', s.name_hi,
                       'quantity', qi.quantity, 'unit_price_paise', qi.unit_price_paise) order by s.sort_order), '[]'::jsonb)
                       from public.quote_items qi join public.services s on s.id = qi.service_id
                      where qi.case_id = c.id and j.pro_id = auth.uid()),
           'quote_parts', (select coalesce(jsonb_agg(jsonb_build_object(
                       'part_id', qp.part_id, 'name_en', pt.name_en, 'name_hi', pt.name_hi,
                       'quantity', qp.quantity, 'unit_price_paise', qp.unit_price_paise) order by pt.sort_order), '[]'::jsonb)
                       from public.quote_parts qp join public.parts pt on pt.id = qp.part_id
                      where qp.case_id = c.id and j.pro_id = auth.uid()),
           'advice_only', c.advice_only,
           'appliances', (select coalesce(jsonb_agg(jsonb_build_object(
                          'type', ca.appliance_type, 'name_en', at.name_en, 'name_hi', at.name_hi,
                          'brand', ca.brand, 'age_years', ca.age_years, 'problem', ca.problem) order by ca.created_at), '[]'::jsonb)
                          from public.case_appliances ca join public.appliance_types at on at.code = ca.appliance_type
                         where ca.case_id = c.id),
           'photos', (select coalesce(jsonb_agg(jsonb_build_object('path', cp.path, 'kind', cp.kind) order by cp.created_at), '[]'::jsonb)
                        from public.case_photos cp where cp.case_id = c.id),
           'bringing', (select coalesce(jsonb_agg(jsonb_build_object(
                          'part_id', jb.part_id, 'name_en', pt.name_en, 'name_hi', pt.name_hi,
                          'quantity', jb.quantity, 'price_paise', pr.price_paise) order by pt.sort_order), '[]'::jsonb)
                        from public.job_bring jb
                        join public.parts pt on pt.id = jb.part_id
                        left join public.part_rate_card pr on pr.part_id = pt.id and pr.city_tier = c.city_tier
                       where jb.job_id = j.id),
           'visit_no', j.visit_no,
           'next_visit_end', j.next_visit_end,
           'extension', (select jsonb_build_object('id', e.id, 'status', e.status, 'slot_start', e.slot_start)
                           from public.job_extensions e
                          where e.job_id = j.id and e.for_visit = j.visit_no and e.status in ('pending', 'declined')
                            and j.pro_id = auth.uid()
                          order by e.created_at desc limit 1),
           'handover', (select jsonb_build_object('done', e.done_note, 'left', e.left_note)
                          from public.job_extensions e
                         where e.case_id = c.id and e.status = 'approved'
                         order by e.created_at desc limit 1),
           'lead_name', lp.full_name,
           'can_ask', j.pro_id = auth.uid() and private.crew_of(auth.uid()) is not null,
           'can_give', j.pro_id = auth.uid() and private.crew_of(auth.uid()) is not null and j.given_by is null,
           'sent_by', (select jsonb_build_object('crew_name', cr.name, 'giver_name', gp.full_name)
                         from public.crews cr, public.pros gp
                        where cr.id = j.crew_id and gp.id = j.given_by and j.pro_id = auth.uid()),
           'partners', (select coalesce(jsonb_agg(jsonb_build_object(
                          'pro_id', pp.id, 'name', pp.full_name, 'photo_path', pp.photo_path) order by jp.added_at), '[]'::jsonb)
                          from public.job_partners jp join public.pros pp on pp.id = jp.pro_id
                         where jp.job_id = j.id and jp.status = 'active'),
           'requests', (select coalesce(jsonb_agg(jsonb_build_object(
                          'id', r.id, 'kind', r.kind, 'status', r.status, 'pro_id', rp.id, 'name', rp.full_name)
                          order by r.created_at), '[]'::jsonb)
                          from public.crew_job_requests r join public.pros rp on rp.id = r.to_pro
                         where r.job_id = j.id and r.from_pro = auth.uid() and j.pro_id = auth.uid()
                           and (r.status = 'pending' or (r.status = 'declined' and r.decided_at > now() - interval '1 day')))
         ) order by j.accepted_at), '[]'::jsonb)
    from public.jobs j
    join public.cases c on c.id = j.case_id
    join public.homes h on h.id = c.home_id
    join public.pros lp on lp.id = j.pro_id
    left join public.profiles pr on pr.id = c.customer_id
   where (j.pro_id = auth.uid()
          or exists (select 1 from public.job_partners jp
                      where jp.job_id = j.id and jp.pro_id = auth.uid() and jp.status = 'active'))
     and j.status in ('accepted', 'en_route', 'arrived', 'started');
$function$;

-- The unpaid list shows what the customer owes in total, fee included.
CREATE OR REPLACE FUNCTION public.pro_earnings()
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  select jsonb_build_object(
    'week_paise', coalesce((select sum(p.pro_paise) from public.job_payments p
                             where p.pro_id = auth.uid() and p.status = 'captured'
                               and p.collected_at > now() - interval '7 days'), 0),
    'total_paise', coalesce((select sum(p.pro_paise) from public.job_payments p
                              where p.pro_id = auth.uid() and p.status = 'captured'), 0),
    'jobs_paid', (select count(*) from public.job_payments p where p.pro_id = auth.uid() and p.status = 'captured'),
    'cash_to_settle_paise', coalesce((select sum(p.fixzeo_paise) from public.job_payments p
                                       where p.pro_id = auth.uid() and p.status = 'captured'
                                         and p.method = 'cash' and p.settled_at is null), 0),
    'rating_avg', (select pr.rating_avg from public.pros pr where pr.id = auth.uid()),
    'rating_count', (select pr.rating_count from public.pros pr where pr.id = auth.uid()),
    'unpaid', (select coalesce(jsonb_agg(jsonb_build_object(
                  'job_id', j.id, 'title', c.title, 'trade', c.trade,
                  'total_paise', c.estimate_paise + c.priority_paise, 'done_at', j.work_done_at) order by j.work_done_at desc), '[]'::jsonb)
                 from public.jobs j join public.cases c on c.id = j.case_id
                where j.pro_id = auth.uid() and j.status = 'work_done' and coalesce(c.estimate_paise, 0) > 0
                  and not exists (select 1 from public.job_payments p where p.case_id = c.id)),
    'recent', (select coalesce(jsonb_agg(r.j order by r.at desc), '[]'::jsonb)
                 from (select jsonb_build_object(
                              'job_id', p.job_id, 'title', c.title, 'trade', c.trade, 'method', p.method,
                              'total_paise', p.total_paise, 'pro_paise', p.pro_paise,
                              'parts_paise', p.parts_paise, 'at', p.collected_at) as j,
                              p.collected_at as at
                         from public.job_payments p join public.cases c on c.id = p.case_id
                        where p.pro_id = auth.uid() and p.status = 'captured'
                        order by p.collected_at desc limit 20) r)
  );
$function$;

-- Cash: the fee is added to the bill and goes 100% to the expert.
CREATE OR REPLACE FUNCTION public.collect_cash(p_job_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_job public.jobs;
  v_case public.cases;
  v_pay public.job_payments;
  v_total bigint;
  v_parts bigint;
  v_labour bigint;
  v_pro bigint;
  v_priority bigint;
begin
  select * into v_job from public.jobs where id = p_job_id and pro_id = auth.uid() for update;
  if not found then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  select * into v_case from public.cases where id = v_job.case_id for update;

  if exists (select 1 from public.workshop_orders w where w.case_id = v_case.id
               and w.status not in ('delivered', 'cancelled', 'declined')) then
    raise exception using errcode = 'P0001', message = 'invalid_step';
  end if;

  select * into v_pay from public.job_payments where case_id = v_case.id;
  if not found then
    if v_job.status not in ('started', 'work_done')
       or (v_case.job_type = 'diagnose_and_fix' and v_case.status not in ('approved', 'completed', 'closed')) then
      raise exception using errcode = 'P0001', message = 'invalid_step';
    end if;
    v_total := coalesce(v_case.estimate_paise, 0);
    if v_total <= 0 then
      raise exception using errcode = 'P0001', message = 'invalid_step';
    end if;
    -- Parts are billed only when the quote was approved (not for a declined quote or advice only).
    v_parts := case when v_case.status = 'closed' then 0 else least(v_case.parts_total_paise, v_total) end;
    v_labour := v_total - v_parts;
    v_priority := v_case.priority_paise;
    v_pro := private.pro_share_of_labour(v_labour) + v_parts + v_priority;
    v_total := v_total + v_priority;
    insert into public.job_payments
      (case_id, job_id, customer_id, pro_id, method, status, total_paise, labour_paise, parts_paise,
       pro_paise, fixzeo_paise, gateway_paise, priority_paise, collected_at)
    values
      (v_case.id, v_job.id, v_case.customer_id, v_job.pro_id, 'cash', 'captured', v_total, v_labour, v_parts,
       v_pro, v_total - v_pro, 0, v_priority, now())
    returning * into v_pay;
  end if;

  return jsonb_build_object(
    'payment_id', v_pay.id, 'status', v_pay.status, 'method', v_pay.method,
    'total_paise', v_pay.total_paise, 'labour_paise', v_pay.labour_paise, 'parts_paise', v_pay.parts_paise,
    'pro_paise', v_pay.pro_paise, 'fixzeo_paise', v_pay.fixzeo_paise, 'priority_paise', v_pay.priority_paise);
end;
$function$;
