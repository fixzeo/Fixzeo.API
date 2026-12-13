-- Teams work both ways: anyone in a team can ask a teammate.
--
-- Until now only the leader could ask members to come along on a job or to take it. Now every
-- person in a team (the leader and each member) can ask any teammate, the leader included, about
-- a job they hold - their own order or one a teammate gave them. The leader still decides who is in
-- the team (invite and remove).
--
-- jobs.given_by remembers who gave a job, so "Can't go" hands it back to that person (before, it
-- always went to the leader). A job a teammate gave you can't be passed on again; you can still
-- take someone along on it.
--
-- Customers see the team name only when a team is involved in the visit (the job was given within
-- a team, or a teammate is coming along), not on a team member's own solo job.

alter table public.jobs add column given_by uuid references public.pros (id);

-- ---------------------------------------------------------------------------
-- Private helpers
-- ---------------------------------------------------------------------------

-- The team this pro is in, as leader or active member, or null.
create function private.crew_of(p_pro uuid)
returns uuid
language sql
stable
security definer
set search_path = ''
as $$
  select coalesce(
    (select id from public.crews where leader_id = p_pro),
    (select crew_id from public.crew_members where pro_id = p_pro and status = 'active')
  );
$$;

-- Is this pro in this team, as leader or active member?
create function private.in_crew(p_crew uuid, p_pro uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (select 1 from public.crews where id = p_crew and leader_id = p_pro)
      or exists (select 1 from public.crew_members where crew_id = p_crew and pro_id = p_pro and status = 'active');
$$;

revoke all on function private.crew_of(uuid), private.in_crew(uuid, uuid) from public, anon, authenticated;

-- A member leaves or is removed: jobs a teammate gave him and that have not set off go back to
-- the giver, he stops going along on team jobs that have not set off, and open requests to or
-- from him in this team are cancelled.
create or replace function private.crew_member_gone(p_crew uuid, p_member uuid)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_job record;
begin
  for v_job in
    select id, given_by from public.jobs
     where crew_id = p_crew and pro_id = p_member and given_by is not null and status = 'accepted'
       for update
  loop
    update public.jobs set pro_id = v_job.given_by, given_by = null where id = v_job.id;
    insert into public.crew_job_events (job_id, crew_id, actor, kind, pro_id)
    values (v_job.id, p_crew, auth.uid(), 'handed_back', p_member);
  end loop;
  for v_job in
    select jp.job_id from public.job_partners jp join public.jobs j on j.id = jp.job_id
     where jp.crew_id = p_crew and jp.pro_id = p_member and jp.status = 'active' and j.status = 'accepted'
  loop
    update public.job_partners set status = 'removed', ended_at = now()
     where job_id = v_job.job_id and pro_id = p_member;
    insert into public.crew_job_events (job_id, crew_id, actor, kind, pro_id)
    values (v_job.job_id, p_crew, auth.uid(), 'partner_removed', p_member);
  end loop;
  update public.crew_job_requests set status = 'cancelled', decided_at = now()
   where crew_id = p_crew and (to_pro = p_member or from_pro = p_member) and status = 'pending';
end;
$$;

-- Pro photos: also the customer's partners on his jobs, and everyone in the same team.
create or replace function private.can_read_pro_photo(p_name text)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select private.is_staff()
      or split_part(p_name, '/', 1) = (select auth.uid())::text
      or exists (
           select 1
             from public.jobs j
             join public.cases c on c.id = j.case_id
             join public.pros p on p.id = j.pro_id
            where c.customer_id = (select auth.uid())
              and p.photo_path = p_name
         )
      or exists (
           select 1
             from public.jobs j
             join public.cases c on c.id = j.case_id
             join public.job_partners jp on jp.job_id = j.id and jp.status = 'active'
             join public.pros p on p.id = jp.pro_id
            where c.customer_id = (select auth.uid())
              and p.photo_path = p_name
         )
      or exists (
           select 1
             from public.pros p
            where p.photo_path = p_name
              and private.crew_of(p.id) is not null
              and private.crew_of(p.id) = private.crew_of((select auth.uid()))
         );
$$;

-- ---------------------------------------------------------------------------
-- What the pro app shows: as before, plus "mates" (everyone else in my team, leader first) and
-- "jobs_out" (jobs I gave to a teammate, still open). Requests name the teammate who asked.
-- ---------------------------------------------------------------------------
create or replace function public.my_crew()
returns jsonb
language sql
stable
security definer
set search_path = ''
as $$
  select jsonb_build_object(
    'led', (
      select jsonb_build_object(
        'id', cr.id,
        'name', cr.name,
        'members', (select coalesce(jsonb_agg(jsonb_build_object(
                      'pro_id', p.id,
                      'name', p.full_name,
                      'photo_path', p.photo_path,
                      'trades', p.trades,
                      'level', p.level,
                      'active', p.status = 'active',
                      'verified', private.pro_is_verified(p.id),
                      'busy', not private.pro_free(p.id, null, null)
                    ) order by p.full_name), '[]'::jsonb)
                      from public.crew_members m join public.pros p on p.id = m.pro_id
                     where m.crew_id = cr.id and m.status = 'active'),
        'invites', (select coalesce(jsonb_agg(jsonb_build_object('id', i.id, 'phone_last4', right(i.phone, 4), 'created_at', i.created_at)
                      order by i.created_at desc), '[]'::jsonb)
                      from public.crew_invites i where i.crew_id = cr.id and i.status = 'pending')
      )
        from public.crews cr where cr.leader_id = auth.uid()
    ),
    'member_of', (
      select jsonb_build_object('crew_id', cr.id, 'name', cr.name, 'leader_name', lp.full_name)
        from public.crew_members m
        join public.crews cr on cr.id = m.crew_id
        join public.pros lp on lp.id = cr.leader_id
       where m.pro_id = auth.uid() and m.status = 'active'
    ),
    'mates', (
      select coalesce(jsonb_agg(jsonb_build_object(
               'pro_id', p.id,
               'name', p.full_name,
               'photo_path', p.photo_path,
               'trades', p.trades,
               'level', p.level,
               'is_leader', p.id = cr.leader_id,
               'active', p.status = 'active',
               'verified', private.pro_is_verified(p.id),
               'busy', not private.pro_free(p.id, null, null)
             ) order by p.id <> cr.leader_id, p.full_name), '[]'::jsonb)
        from public.crews cr
        join public.pros p
          on p.id = cr.leader_id
          or p.id in (select m.pro_id from public.crew_members m where m.crew_id = cr.id and m.status = 'active')
       where cr.id = private.crew_of(auth.uid()) and p.id <> auth.uid()
    ),
    'jobs_out', (
      select coalesce(jsonb_agg(jsonb_build_object(
               'job_id', j.id, 'status', j.status, 'trade', c.trade, 'member_name', p.full_name,
               'slot_start', coalesce(j.next_visit_start, c.slot_start), 'requested_now', c.requested_now
             ) order by j.accepted_at), '[]'::jsonb)
        from public.jobs j join public.cases c on c.id = j.case_id join public.pros p on p.id = j.pro_id
       where j.given_by = auth.uid() and j.status in ('accepted', 'en_route', 'arrived', 'started')
    ),
    'invites_for_me', (
      select coalesce(jsonb_agg(jsonb_build_object('id', i.id, 'crew_name', cr.name, 'leader_name', lp.full_name)
               order by i.created_at desc), '[]'::jsonb)
        from public.crew_invites i
        join public.crews cr on cr.id = i.crew_id
        join public.pros lp on lp.id = cr.leader_id
       where i.status = 'pending' and i.phone = (select phone from public.profiles where id = auth.uid())
    ),
    -- Before he accepts, the teammate sees the area only, not the full address.
    'requests_for_me', (
      select coalesce(jsonb_agg(jsonb_build_object(
               'id', r.id,
               'kind', r.kind,
               'from_name', fp.full_name,
               'crew_name', cr.name,
               'trade', c.trade,
               'job_type', c.job_type,
               'requested_now', c.requested_now and j.next_visit_start is null,
               'slot_start', coalesce(j.next_visit_start, c.slot_start),
               'area', concat_ws(' - ', nullif(h.landmark, ''), h.pincode),
               'estimate_paise', case when r.kind = 'transfer' then c.estimate_paise end,
               'items', (select coalesce(jsonb_agg(jsonb_build_object(
                           'name_en', s.name_en, 'name_hi', s.name_hi, 'quantity', ci.quantity) order by s.sort_order), '[]'::jsonb)
                           from public.case_items ci join public.services s on s.id = ci.service_id
                          where ci.case_id = c.id),
               'created_at', r.created_at
             ) order by r.created_at), '[]'::jsonb)
        from public.crew_job_requests r
        join public.jobs j on j.id = r.job_id
        join public.cases c on c.id = j.case_id
        join public.homes h on h.id = c.home_id
        join public.crews cr on cr.id = r.crew_id
        join public.pros fp on fp.id = r.from_pro
       where r.to_pro = auth.uid() and r.status = 'pending'
         and j.pro_id = r.from_pro
         and j.sos_hold_at is null
         and (j.status = 'accepted' or (r.kind = 'join' and j.status in ('en_route', 'arrived', 'started')))
    )
  );
$$;

-- ---------------------------------------------------------------------------
-- Ask a teammate about a job I hold
-- ---------------------------------------------------------------------------

-- kind 'join': "come with me" (while the job is booked, on the way, at the door or started).
-- kind 'transfer': "take this job" (only while it is booked, and not for a job a teammate gave me).
-- Errors: not_found, invalid_step, job_on_hold, not_active, job_was_given, not_in_crew,
-- not_verified, wrong_trade, already_on_job, too_many_partners, person_busy.
create or replace function public.crew_request(p_job_id uuid, p_member uuid, p_kind text)
returns uuid
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_crew uuid := private.crew_of(auth.uid());
  v_job public.jobs;
  v_case public.cases;
  v_id uuid;
begin
  if v_crew is null then
    raise exception using errcode = 'P0001', message = 'not_in_crew';
  end if;
  select * into v_job from public.jobs where id = p_job_id and pro_id = auth.uid() for update;
  if not found then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  if p_kind not in ('join', 'transfer')
     or (p_kind = 'transfer' and v_job.status <> 'accepted')
     or (p_kind = 'join' and v_job.status not in ('accepted', 'en_route', 'arrived', 'started')) then
    raise exception using errcode = 'P0001', message = 'invalid_step';
  end if;
  if v_job.sos_hold_at is not null then
    raise exception using errcode = 'P0001', message = 'job_on_hold';
  end if;
  if not exists (select 1 from public.pros where id = auth.uid() and status = 'active') then
    raise exception using errcode = 'P0001', message = 'not_active';
  end if;
  if p_kind = 'transfer' and v_job.given_by is not null then
    raise exception using errcode = 'P0001', message = 'job_was_given';
  end if;
  if p_member = auth.uid() or not private.in_crew(v_crew, p_member) then
    raise exception using errcode = 'P0001', message = 'not_in_crew';
  end if;
  select * into v_case from public.cases where id = v_job.case_id;
  if not exists (select 1 from public.pros where id = p_member and status = 'active')
     or not private.pro_is_verified(p_member) then
    raise exception using errcode = 'P0001', message = 'not_verified';
  end if;
  if not exists (select 1 from public.pros where id = p_member and v_case.trade = any (trades)) then
    raise exception using errcode = 'P0001', message = 'wrong_trade';
  end if;
  if exists (select 1 from public.job_partners where job_id = p_job_id and pro_id = p_member and status = 'active') then
    raise exception using errcode = 'P0001', message = 'already_on_job';
  end if;

  select id into v_id from public.crew_job_requests
   where job_id = p_job_id and to_pro = p_member and status = 'pending';
  if v_id is not null then
    if (select kind from public.crew_job_requests where id = v_id) = p_kind then
      return v_id;
    end if;
    update public.crew_job_requests set status = 'cancelled', decided_at = now() where id = v_id;
  end if;

  if p_kind = 'join'
     and (select count(*) from public.job_partners where job_id = p_job_id and status = 'active')
       + (select count(*) from public.crew_job_requests where job_id = p_job_id and kind = 'join' and status = 'pending') >= 3 then
    raise exception using errcode = 'P0001', message = 'too_many_partners';
  end if;
  if not private.pro_free(p_member, p_job_id,
           case when v_job.status <> 'accepted' then null
                else coalesce(v_job.next_visit_start, case when v_case.requested_now then null else v_case.slot_start end) end) then
    raise exception using errcode = 'P0001', message = 'person_busy';
  end if;
  -- One "take this job" at a time: a new one replaces the old.
  if p_kind = 'transfer' then
    update public.crew_job_requests set status = 'cancelled', decided_at = now()
     where job_id = p_job_id and kind = 'transfer' and status = 'pending';
  end if;

  insert into public.crew_job_requests (job_id, crew_id, from_pro, to_pro, kind)
  values (p_job_id, v_crew, auth.uid(), p_member, p_kind)
  returning id into v_id;
  insert into public.crew_job_events (job_id, crew_id, actor, kind, pro_id)
  values (p_job_id, v_crew, auth.uid(), case p_kind when 'join' then 'asked_join' else 'asked_transfer' end, p_member);
  return v_id;
end;
$$;

-- The teammate answers. Everything is checked again: the job may have moved on since.
-- Errors: not_found, invalid_step, job_on_hold, not_in_crew, not_verified, person_busy, too_many_partners.
create or replace function public.crew_answer_request(p_request uuid, p_accept boolean)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_req public.crew_job_requests;
  v_job public.jobs;
  v_case public.cases;
begin
  select * into v_req from public.crew_job_requests
   where id = p_request and to_pro = auth.uid() and status = 'pending'
   for update;
  if not found then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  if p_accept is not true then
    update public.crew_job_requests set status = 'declined', decided_at = now() where id = p_request;
    insert into public.crew_job_events (job_id, crew_id, actor, kind, pro_id)
    values (v_req.job_id, v_req.crew_id, auth.uid(), 'declined', auth.uid());
    return;
  end if;

  -- One answer at a time per person, so the "is he free" check below can't pass twice.
  perform pg_advisory_xact_lock(hashtextextended('crew_person:' || auth.uid()::text, 0));
  select * into v_job from public.jobs where id = v_req.job_id for update;
  if v_job.pro_id <> v_req.from_pro
     or (v_req.kind = 'transfer' and (v_job.status <> 'accepted' or v_job.given_by is not null))
     or (v_req.kind = 'join' and v_job.status not in ('accepted', 'en_route', 'arrived', 'started')) then
    -- (A stale request is hidden by my_crew; raising here would undo any update.)
    raise exception using errcode = 'P0001', message = 'invalid_step';
  end if;
  if v_job.sos_hold_at is not null then
    raise exception using errcode = 'P0001', message = 'job_on_hold';
  end if;
  if not private.in_crew(v_req.crew_id, auth.uid()) or not private.in_crew(v_req.crew_id, v_req.from_pro) then
    raise exception using errcode = 'P0001', message = 'not_in_crew';
  end if;
  if not exists (select 1 from public.pros where id = auth.uid() and status = 'active')
     or not private.pro_is_verified(auth.uid()) then
    raise exception using errcode = 'P0001', message = 'not_verified';
  end if;
  select * into v_case from public.cases where id = v_job.case_id;
  if not private.pro_free(auth.uid(), v_job.id,
           case when v_job.status <> 'accepted' then null
                else coalesce(v_job.next_visit_start, case when v_case.requested_now then null else v_case.slot_start end) end) then
    raise exception using errcode = 'P0001', message = 'person_busy';
  end if;

  if v_req.kind = 'join' then
    if (select count(*) from public.job_partners where job_id = v_job.id and status = 'active') >= 3 then
      raise exception using errcode = 'P0001', message = 'too_many_partners';
    end if;
    insert into public.job_partners (job_id, pro_id, crew_id) values (v_job.id, auth.uid(), v_req.crew_id)
    on conflict (job_id, pro_id) do update set status = 'active', crew_id = excluded.crew_id, added_at = now(), ended_at = null;
    insert into public.crew_job_events (job_id, crew_id, actor, kind, pro_id)
    values (v_job.id, v_req.crew_id, auth.uid(), 'joined', auth.uid());
  else
    update public.jobs set pro_id = auth.uid(), crew_id = v_req.crew_id, given_by = v_req.from_pro where id = v_job.id;
    -- He no longer goes along as a partner: he is the job's expert now.
    update public.job_partners set status = 'left', ended_at = now()
     where job_id = v_job.id and pro_id = auth.uid() and status = 'active';
    update public.crew_job_requests set status = 'cancelled', decided_at = now()
     where job_id = v_job.id and kind = 'transfer' and status = 'pending' and id <> p_request;
    insert into public.crew_job_events (job_id, crew_id, actor, kind, pro_id)
    values (v_job.id, v_req.crew_id, auth.uid(), 'transferred', auth.uid());
  end if;
  update public.crew_job_requests set status = 'accepted', decided_at = now() where id = p_request;
end;
$$;

-- A teammate who took a job can't go after all: it goes back to whoever gave it (before setting off).
create or replace function public.crew_return_job(p_job_id uuid)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_job public.jobs;
begin
  select * into v_job from public.jobs where id = p_job_id and pro_id = auth.uid() and given_by is not null for update;
  if not found then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  if v_job.status <> 'accepted' then
    raise exception using errcode = 'P0001', message = 'invalid_step';
  end if;
  update public.jobs set pro_id = v_job.given_by, given_by = null where id = p_job_id;
  insert into public.crew_job_events (job_id, crew_id, actor, kind, pro_id)
  values (p_job_id, v_job.crew_id, auth.uid(), 'handed_back', auth.uid());
end;
$$;

-- ---------------------------------------------------------------------------
-- Pro jobs: can_ask for anyone in a team holding the job; can_give unless a teammate gave it to
-- him; sent_by names the teammate who gave it.
-- ---------------------------------------------------------------------------
create or replace function public.pro_jobs()
returns jsonb
language sql
security definer
set search_path = ''
as $$
  select coalesce(jsonb_agg(jsonb_build_object(
           'job_id', j.id,
           'role', case when j.pro_id = auth.uid() then 'lead' else 'partner' end,
           'status', j.status,
           'trade', c.trade,
           'job_type', c.job_type,
           'case_status', c.status,
           'requested_now', c.requested_now and j.next_visit_start is null,
           'slot_start', coalesce(j.next_visit_start, c.slot_start),
           'estimate_paise', case when j.pro_id = auth.uid() then c.estimate_paise end,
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
$$;

-- ---------------------------------------------------------------------------
-- Customer live status: the team is shown only when a team is part of this visit.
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
                    'verified', private.pro_is_verified(p.id)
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
