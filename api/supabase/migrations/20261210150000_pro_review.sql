-- Staff review of pro applications: list pros with their phone numbers, change a pro's status
-- along allowed steps, and keep a history of who changed what and why.

create table public.pro_status_events (
  id uuid primary key default gen_random_uuid(),
  pro_id uuid not null references public.pros (id) on delete cascade,
  from_status public.pro_status not null,
  to_status public.pro_status not null,
  note text check (char_length(note) <= 500),
  changed_by uuid not null references public.profiles (id),
  created_at timestamptz not null default now()
);
create index pro_status_events_pro_idx on public.pro_status_events (pro_id, created_at desc);

alter table public.pro_status_events enable row level security;
create policy "Staff read pro status history" on public.pro_status_events
  for select to authenticated using ((select private.is_staff()));
grant select on public.pro_status_events to authenticated;

-- Every pro, newest first, with what staff need to decide: phone, trades, jobs done, latest note.
create function public.staff_pros(p_status public.pro_status default null)
returns table (
  id uuid,
  full_name text,
  phone text,
  trades public.trade[],
  status public.pro_status,
  level smallint,
  is_online boolean,
  created_at timestamptz,
  jobs_done bigint,
  live_job boolean,
  last_note text,
  last_changed_at timestamptz
)
language plpgsql
stable
security definer
set search_path = ''
as $$
begin
  if not private.is_staff() then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  return query
  select p.id, p.full_name, pr.phone, p.trades, p.status, p.level, p.is_online, p.created_at,
         (select count(*) from public.jobs j where j.pro_id = p.id and j.status in ('work_done', 'paid', 'closed')),
         exists (select 1 from public.jobs j where j.pro_id = p.id and j.status in ('accepted', 'en_route', 'arrived', 'started')),
         e.note, e.created_at
    from public.pros p
    left join public.profiles pr on pr.id = p.id
    left join lateral (
      select ev.note, ev.created_at from public.pro_status_events ev
       where ev.pro_id = p.id order by ev.created_at desc limit 1
    ) e on true
   where p_status is null or p.status = p_status
   order by (p.status in ('applied', 'verifying', 'training')) desc, p.created_at desc
   limit 500;
end;
$$;

-- Move a pro to another status. Only these steps are allowed:
--   applied   -> verifying, training, active, rejected
--   verifying -> training, active, rejected
--   training  -> active, rejected
--   active    -> paused, suspended
--   paused    -> active, suspended
--   suspended -> active, rejected
--   rejected  -> applied (reopen)
-- Rejecting, pausing or suspending needs a reason, takes the pro offline, and is refused while the
-- pro is on a live job (reassign or finish that first).
create function public.staff_set_pro_status(p_id uuid, p_status public.pro_status, p_note text default null)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_from public.pro_status;
  v_note text := nullif(btrim(p_note), '');
begin
  if not private.is_staff() then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  select status into v_from from public.pros where id = p_id for update;
  if not found then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  if v_from = p_status then
    return;
  end if;
  if not (
       (v_from = 'applied' and p_status in ('verifying', 'training', 'active', 'rejected'))
    or (v_from = 'verifying' and p_status in ('training', 'active', 'rejected'))
    or (v_from = 'training' and p_status in ('active', 'rejected'))
    or (v_from = 'active' and p_status in ('paused', 'suspended'))
    or (v_from = 'paused' and p_status in ('active', 'suspended'))
    or (v_from = 'suspended' and p_status in ('active', 'rejected'))
    or (v_from = 'rejected' and p_status = 'applied')
  ) then
    raise exception using errcode = 'P0001', message = 'status_change_not_allowed';
  end if;
  if p_status in ('rejected', 'paused', 'suspended') then
    if v_note is null or char_length(v_note) < 3 then
      raise exception using errcode = 'P0001', message = 'reason_required';
    end if;
    if exists (select 1 from public.jobs where pro_id = p_id and status in ('accepted', 'en_route', 'arrived', 'started')) then
      raise exception using errcode = 'P0001', message = 'pro_has_live_job';
    end if;
  end if;
  if char_length(v_note) > 500 then
    raise exception using errcode = 'P0001', message = 'note_too_long';
  end if;

  update public.pros
     set status = p_status,
         is_online = case when p_status = 'active' then is_online else false end
   where id = p_id;
  insert into public.pro_status_events (pro_id, from_status, to_status, note, changed_by)
  values (p_id, v_from, p_status, v_note, auth.uid());
end;
$$;

revoke all on function public.staff_pros(public.pro_status) from public, anon;
revoke all on function public.staff_set_pro_status(uuid, public.pro_status, text) from public, anon;
grant execute on function public.staff_pros(public.pro_status) to authenticated;
grant execute on function public.staff_set_pro_status(uuid, public.pro_status, text) to authenticated;
