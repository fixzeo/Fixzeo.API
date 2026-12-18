-- After the job: cash payment ledger, ratings, warranty claims, pro earnings, and two small rules.
--
--   * job_payments: one row per case. The server works out the bill and the split, never the app.
--       labour = bill - parts. The pro gets 80% of labour (the same as an online payment would give) plus
--       100% of parts. For cash there is no gateway fee, so Fixzeo's share is labour - the pro's share
--       (its 18% plus the 2% a gateway would have taken) and is marked "to settle" until staff settle it.
--       An online method is allowed by the table but nothing creates one yet.
--   * job_ratings: the customer rates the expert once per case (1-5 stars, a few tags, a short comment).
--       pros.rating_avg / rating_count are kept up to date and shown on the expert card.
--   * warranty_claims: "Report a problem" inside the guarantee (30 days for a quick fix, 90 for a repair,
--       longer when a part on the bill has a longer guarantee). Staff follow it up.
--   * Quick fixes may ask for another day only once, and only to wait for a part.
--   * offer_to_preferred_pro: "book my previous expert": that expert is alerted first, alone, for a short
--       window; normal matching goes on after it.

-- ---------------------------------------------------------------------------
-- Ratings
-- ---------------------------------------------------------------------------
alter table public.pros
  add column rating_avg numeric(3, 2) check (rating_avg between 1 and 5),
  add column rating_count integer not null default 0 check (rating_count >= 0);

create table public.job_ratings (
  case_id uuid primary key references public.cases (id) on delete cascade,
  job_id uuid not null references public.jobs (id) on delete cascade,
  customer_id uuid not null references public.profiles (id) on delete cascade,
  pro_id uuid not null references public.pros (id) on delete cascade,
  stars smallint not null check (stars between 1 and 5),
  tags text[] not null default '{}',
  comment text check (char_length(comment) <= 300),
  created_at timestamptz not null default now()
);
create index job_ratings_pro_idx on public.job_ratings (pro_id, created_at desc);

revoke all on public.job_ratings from anon, authenticated;
grant select on public.job_ratings to authenticated;
alter table public.job_ratings enable row level security;
create policy "Customer, rated pro and staff read ratings" on public.job_ratings
  for select to authenticated
  using (customer_id = (select auth.uid()) or pro_id = (select auth.uid()) or (select private.is_staff()));

create function public.rate_job(p_case_id uuid, p_stars integer, p_tags text[] default '{}', p_comment text default null)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_job public.jobs;
  v_comment text := nullif(btrim(coalesce(p_comment, '')), '');
  v_tags text[] := coalesce(p_tags, '{}');
begin
  if not exists (select 1 from public.cases where id = p_case_id and customer_id = auth.uid()) then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  select * into v_job from public.jobs
   where case_id = p_case_id and status in ('work_done', 'paid', 'closed') and pro_id is not null
   order by created_at desc limit 1;
  if not found then
    raise exception using errcode = 'P0001', message = 'invalid_step';
  end if;
  if p_stars is null or p_stars not between 1 and 5
     or cardinality(v_tags) > 4
     or not (v_tags <@ array['on_time', 'polite', 'clean_work', 'explained_well', 'fair_price',
                             'late', 'rude', 'messy', 'overcharged'])
     or (v_comment is not null and char_length(v_comment) > 300) then
    raise exception using errcode = 'P0001', message = 'invalid_rating';
  end if;
  if exists (select 1 from public.job_ratings where case_id = p_case_id) then
    raise exception using errcode = 'P0001', message = 'already_rated';
  end if;

  insert into public.job_ratings (case_id, job_id, customer_id, pro_id, stars, tags, comment)
  values (p_case_id, v_job.id, auth.uid(), v_job.pro_id, p_stars, v_tags, v_comment);
  update public.pros
     set rating_avg = (select round(avg(stars)::numeric, 2) from public.job_ratings where pro_id = v_job.pro_id),
         rating_count = (select count(*) from public.job_ratings where pro_id = v_job.pro_id)
   where id = v_job.pro_id;
end;
$$;

-- ---------------------------------------------------------------------------
-- Cash payments
-- ---------------------------------------------------------------------------
create table public.job_payments (
  id uuid primary key default gen_random_uuid(),
  case_id uuid not null unique references public.cases (id) on delete restrict,
  job_id uuid not null references public.jobs (id) on delete restrict,
  customer_id uuid not null references public.profiles (id) on delete restrict,
  pro_id uuid not null references public.pros (id) on delete restrict,
  method text not null default 'cash' check (method in ('cash', 'online')),
  status public.payment_status not null default 'created',
  total_paise integer not null check (total_paise > 0),
  labour_paise integer not null check (labour_paise >= 0),
  parts_paise integer not null check (parts_paise >= 0),
  pro_paise integer not null check (pro_paise >= 0),
  fixzeo_paise integer not null check (fixzeo_paise >= 0),
  gateway_paise integer not null default 0 check (gateway_paise >= 0),
  collected_at timestamptz,
  settled_at timestamptz,
  created_at timestamptz not null default now(),
  constraint job_payments_sum check (pro_paise + fixzeo_paise + gateway_paise = total_paise),
  constraint job_payments_parts_add_up check (labour_paise + parts_paise = total_paise)
);
create index job_payments_pro_idx on public.job_payments (pro_id, collected_at desc);

revoke all on public.job_payments from anon, authenticated;
grant select on public.job_payments to authenticated;
alter table public.job_payments enable row level security;
create policy "Customer, paid pro and staff read payments" on public.job_payments
  for select to authenticated
  using (customer_id = (select auth.uid()) or pro_id = (select auth.uid()) or (select private.is_staff()));

-- The pro's share of a labour amount: 80%, the rest after the 2% gateway and 18% Fixzeo shares.
-- Same rounding as splitLabour in @fixzeo/shared (round half up).
create function private.pro_share_of_labour(p_labour bigint) returns bigint
language sql immutable
as $$
  select p_labour - round(p_labour::numeric * 200 / 10000)::bigint - round(p_labour::numeric * 1800 / 10000)::bigint
$$;
revoke all on function private.pro_share_of_labour(bigint) from public, anon, authenticated;

-- Pro: record that the customer paid the bill in cash. Safe to call twice (returns the same payment).
-- Errors: not_found, invalid_step.
create function public.collect_cash(p_job_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_job public.jobs;
  v_case public.cases;
  v_pay public.job_payments;
  v_total bigint;
  v_parts bigint;
  v_labour bigint;
  v_pro bigint;
begin
  select * into v_job from public.jobs where id = p_job_id and pro_id = auth.uid() for update;
  if not found then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  select * into v_case from public.cases where id = v_job.case_id for update;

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
    v_pro := private.pro_share_of_labour(v_labour) + v_parts;
    insert into public.job_payments
      (case_id, job_id, customer_id, pro_id, method, status, total_paise, labour_paise, parts_paise,
       pro_paise, fixzeo_paise, gateway_paise, collected_at)
    values
      (v_case.id, v_job.id, v_case.customer_id, v_job.pro_id, 'cash', 'captured', v_total, v_labour, v_parts,
       v_pro, v_total - v_pro, 0, now())
    returning * into v_pay;
  end if;

  return jsonb_build_object(
    'payment_id', v_pay.id, 'status', v_pay.status, 'method', v_pay.method,
    'total_paise', v_pay.total_paise, 'labour_paise', v_pay.labour_paise, 'parts_paise', v_pay.parts_paise,
    'pro_paise', v_pay.pro_paise, 'fixzeo_paise', v_pay.fixzeo_paise);
end;
$$;

-- Pro: what I earned, what is still to collect, what I owe Fixzeo for cash jobs, my rating.
create function public.pro_earnings()
returns jsonb
language sql
stable
security definer
set search_path = ''
as $$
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
                  'total_paise', c.estimate_paise, 'done_at', j.work_done_at) order by j.work_done_at desc), '[]'::jsonb)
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
$$;

-- Staff: mark a pro's cash commission as settled (they paid Fixzeo). Returns the amount settled.
create function public.staff_settle_cash(p_pro_id uuid)
returns bigint
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_sum bigint;
begin
  if not (select private.is_staff()) then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  select coalesce(sum(fixzeo_paise), 0) into v_sum from public.job_payments
   where pro_id = p_pro_id and method = 'cash' and status = 'captured' and settled_at is null;
  update public.job_payments set settled_at = now()
   where pro_id = p_pro_id and method = 'cash' and status = 'captured' and settled_at is null;
  return v_sum;
end;
$$;

-- Staff: pros who still owe Fixzeo its share of cash jobs, biggest first.
create function public.staff_cash_to_settle()
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
begin
  if not (select private.is_staff()) then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  return coalesce((
    select jsonb_agg(jsonb_build_object(
             'pro_id', p.id, 'name', p.full_name, 'phone', au.phone, 'jobs', x.jobs, 'amount_paise', x.amount
           ) order by x.amount desc)
      from (select pay.pro_id, count(*) as jobs, sum(pay.fixzeo_paise) as amount
              from public.job_payments pay
             where pay.method = 'cash' and pay.status = 'captured' and pay.settled_at is null
             group by pay.pro_id) x
      join public.pros p on p.id = x.pro_id
      join auth.users au on au.id = p.id
  ), '[]'::jsonb);
end;
$$;

-- ---------------------------------------------------------------------------
-- Warranty claims ("Report a problem")
-- ---------------------------------------------------------------------------
create table public.warranty_claims (
  id uuid primary key default gen_random_uuid(),
  case_id uuid not null references public.cases (id) on delete cascade,
  job_id uuid not null references public.jobs (id) on delete cascade,
  customer_id uuid not null references public.profiles (id) on delete cascade,
  pro_id uuid not null references public.pros (id) on delete cascade,
  description text not null check (char_length(description) between 10 and 500),
  status text not null default 'open' check (status in ('open', 'in_progress', 'resolved', 'rejected')),
  resolution_note text check (char_length(resolution_note) <= 500),
  created_at timestamptz not null default now(),
  resolved_at timestamptz,
  resolved_by uuid references public.profiles (id)
);
create index warranty_claims_case_idx on public.warranty_claims (case_id, created_at desc);
create index warranty_claims_open_idx on public.warranty_claims (status) where status in ('open', 'in_progress');

revoke all on public.warranty_claims from anon, authenticated;
grant select on public.warranty_claims to authenticated;
alter table public.warranty_claims enable row level security;
create policy "Customer, the pro and staff read claims" on public.warranty_claims
  for select to authenticated
  using (customer_id = (select auth.uid()) or pro_id = (select auth.uid()) or (select private.is_staff()));

-- Days of guarantee on a finished case: 30 for a quick fix, 90 for a repair, or longer when a part on the bill has more.
create function private.guarantee_days(p_case_id uuid) returns integer
language sql stable
as $$
  select greatest(
    (select case c.job_type when 'quick_fix' then 30 else 90 end from public.cases c where c.id = p_case_id),
    coalesce((select max(pt.guarantee_days) from public.quote_parts qp join public.parts pt on pt.id = qp.part_id
               where qp.case_id = p_case_id), 0))
$$;
revoke all on function private.guarantee_days(uuid) from public, anon, authenticated;

-- Customer: report a problem with finished work, inside the guarantee.
-- Errors: not_found, invalid_step, invalid_claim, guarantee_expired, claim_open.
create function public.report_problem(p_case_id uuid, p_description text)
returns uuid
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_case public.cases;
  v_job public.jobs;
  v_text text := btrim(coalesce(p_description, ''));
  v_id uuid;
begin
  select * into v_case from public.cases where id = p_case_id and customer_id = auth.uid();
  if not found then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  select * into v_job from public.jobs
   where case_id = p_case_id and status in ('work_done', 'paid', 'closed') and pro_id is not null
   order by created_at desc limit 1;
  -- Only finished work: not a declined quote or an advice-only visit.
  if not found or v_case.status <> 'completed' or v_case.advice_only then
    raise exception using errcode = 'P0001', message = 'invalid_step';
  end if;
  if char_length(v_text) not between 10 and 500 then
    raise exception using errcode = 'P0001', message = 'invalid_claim';
  end if;
  if v_job.work_done_at < now() - make_interval(days => private.guarantee_days(p_case_id)) then
    raise exception using errcode = 'P0001', message = 'guarantee_expired';
  end if;
  if exists (select 1 from public.warranty_claims where case_id = p_case_id and status in ('open', 'in_progress')) then
    raise exception using errcode = 'P0001', message = 'claim_open';
  end if;

  insert into public.warranty_claims (case_id, job_id, customer_id, pro_id, description)
  values (p_case_id, v_job.id, auth.uid(), v_job.pro_id, v_text)
  returning id into v_id;
  return v_id;
end;
$$;

-- Staff: claims to follow up (optionally one status), newest first.
create function public.staff_claims(p_status text default null)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
begin
  if not (select private.is_staff()) then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  return coalesce((
    select jsonb_agg(jsonb_build_object(
             'id', w.id, 'case_id', w.case_id, 'status', w.status, 'description', w.description,
             'resolution_note', w.resolution_note, 'created_at', w.created_at, 'resolved_at', w.resolved_at,
             'title', c.title, 'trade', c.trade, 'job_type', c.job_type,
             'work_done_at', j.work_done_at,
             'guarantee_days', private.guarantee_days(w.case_id),
             'customer_name', cu.full_name, 'customer_phone', au.phone,
             'pro_name', p.full_name, 'pro_phone', pau.phone
           ) order by (w.status in ('resolved', 'rejected')), w.created_at desc)
      from public.warranty_claims w
      join public.cases c on c.id = w.case_id
      join public.jobs j on j.id = w.job_id
      join public.profiles cu on cu.id = w.customer_id
      join auth.users au on au.id = w.customer_id
      join public.pros p on p.id = w.pro_id
      join auth.users pau on pau.id = w.pro_id
     where p_status is null or w.status = p_status
  ), '[]'::jsonb);
end;
$$;

-- Staff: move a claim on. Errors: not_found, invalid_step, invalid_claim.
create function public.staff_resolve_claim(p_claim_id uuid, p_status text, p_note text default null)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_claim public.warranty_claims;
  v_note text := nullif(btrim(coalesce(p_note, '')), '');
begin
  if not (select private.is_staff()) then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  select * into v_claim from public.warranty_claims where id = p_claim_id for update;
  if not found then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  if p_status not in ('in_progress', 'resolved', 'rejected') or v_claim.status in ('resolved', 'rejected') then
    raise exception using errcode = 'P0001', message = 'invalid_step';
  end if;
  if p_status in ('resolved', 'rejected') and (v_note is null or char_length(v_note) > 500) then
    raise exception using errcode = 'P0001', message = 'invalid_claim';
  end if;
  update public.warranty_claims
     set status = p_status,
         resolution_note = coalesce(v_note, resolution_note),
         resolved_at = case when p_status in ('resolved', 'rejected') then now() else null end,
         resolved_by = case when p_status in ('resolved', 'rejected') then auth.uid() else null end
   where id = p_claim_id;
end;
$$;

-- ---------------------------------------------------------------------------
-- "Book my previous expert": alert him first, alone, for a short window. Only an expert who
-- finished a job for this customer before, is online and does this trade. Returns whether he was alerted;
-- when false, normal matching carries on as usual.
-- ---------------------------------------------------------------------------
create function public.offer_to_preferred_pro(p_case_id uuid, p_pro_id uuid)
returns boolean
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_case public.cases;
  v_job public.jobs;
  v_now boolean;
  v_window interval;
begin
  select * into v_case from public.cases where id = p_case_id and customer_id = auth.uid();
  if not found then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  select * into v_job from public.jobs where case_id = p_case_id and status = 'requested' order by created_at desc limit 1;
  if not found then
    return false;
  end if;
  v_now := v_case.requested_now and v_job.next_visit_start is null;

  if not exists (
    select 1 from public.jobs d join public.cases dc on dc.id = d.case_id
     where dc.customer_id = auth.uid() and d.pro_id = p_pro_id and d.status in ('work_done', 'paid', 'closed')
  ) or not exists (
    select 1 from public.pros p
     where p.id = p_pro_id and p.status = 'active' and p.is_online and v_case.trade = any (p.trades)
       and p.id <> auth.uid()
       and (not v_now or p.last_seen_at > now() - interval '2 minutes')
  ) or exists (
    select 1 from public.job_offers o where o.job_id = v_job.id and o.pro_id = p_pro_id
  ) then
    return false;
  end if;

  v_window := case when v_now then interval '45 seconds'
                   else make_interval(mins => (select value::int from private.settings where key = 'scheduled_offer_minutes'))
              end;
  update public.job_offers set status = 'expired', responded_at = now()
   where job_id = v_job.id and status = 'pending';
  insert into public.job_offers (job_id, pro_id, round, expires_at)
  values (v_job.id, p_pro_id, v_job.search_round + 1, now() + v_window);
  update public.jobs set search_round = search_round + 1 where id = v_job.id;
  return true;
end;
$$;

revoke execute on function public.rate_job(uuid, integer, text[], text), public.collect_cash(uuid), public.pro_earnings(),
  public.staff_settle_cash(uuid), public.staff_cash_to_settle(), public.report_problem(uuid, text), public.staff_claims(text),
  public.staff_resolve_claim(uuid, text, text), public.offer_to_preferred_pro(uuid, uuid) from public, anon;
grant execute on function public.rate_job(uuid, integer, text[], text), public.collect_cash(uuid), public.pro_earnings(),
  public.staff_settle_cash(uuid), public.staff_cash_to_settle(), public.report_problem(uuid, text), public.staff_claims(text),
  public.staff_resolve_claim(uuid, text, text), public.offer_to_preferred_pro(uuid, uuid) to authenticated;

-- ---------------------------------------------------------------------------
-- Customer live status: the expert's rating is shown on his card.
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
                    'jobs_done', (select count(*) from public.jobs d where d.pro_id = p.id and d.status in ('work_done', 'paid', 'closed')),
                    'photo_path', p.photo_path,
                    'verified', private.pro_is_verified(p.id),
                    'id', p.id,
                    'rating_avg', p.rating_avg,
                    'rating_count', p.rating_count
                  ) end,
           'crew', (select jsonb_build_object('name', cr.name, 'leader_name', lp.full_name)
                      from public.crews cr join public.pros lp on lp.id = cr.leader_id
                     where j.status <> 'requested'
                       and cr.id = coalesce(
                             j.crew_id,
                             (select jp.crew_id from public.job_partners jp
                               where jp.job_id = j.id and jp.status = 'active' and jp.crew_id is not null
                               order by jp.added_at limit 1))),
           'partners', (select coalesce(jsonb_agg(jsonb_build_object(
                          'name', pp.full_name,
                          'level', pp.level,
                          'photo_path', pp.photo_path,
                          'verified', private.pro_is_verified(pp.id)) order by jp.added_at), '[]'::jsonb)
                          from public.job_partners jp join public.pros pp on pp.id = jp.pro_id
                         where jp.job_id = j.id and jp.status = 'active'),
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
-- Another day: a quick fix may ask once, only to wait for a part.
-- ---------------------------------------------------------------------------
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
  -- A fixed-price quick fix may ask for one more day, and only to wait for a part.
  if v_case.job_type = 'quick_fix' and (p_reason <> 'waiting_for_material' or v_job.visit_no >= 2) then
    raise exception using errcode = 'P0001', message = 'not_allowed_for_quick_fix';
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
