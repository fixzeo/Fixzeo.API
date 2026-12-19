-- Appliances, slice B: taking an appliance to the workshop, with everything visible to the customer.
--
-- The expert proposes a shop (one he is linked to, that handles every appliance on the booking) after the
-- customer has approved the quote. The customer approves the shop. Then:
--   pickup   customer shows a 4-digit handover code, the expert enters it and adds photos
--   at_shop  shop receipt, with photos
--   diagnosed -> repairing -> ready   (photos on "ready")
--   delivery customer gives a delivery code, the expert enters it with a photo; the job is then done and payment follows
-- Every step is logged in workshop_events with its photos. A shop only takes appliances up to its value cap
-- (default 15,000 rupees for a new shop; staff can raise it). A problem after delivery goes to the same shop
-- through the existing "Report a problem" (staff see the shop on the claim).
-- Shop staff have no app yet: the linked expert records the shop steps and the photos.

alter table public.shops add column value_cap_paise integer not null default 1500000
  check (value_cap_paise between 100000 and 10000000);

create table public.workshop_orders (
  id uuid primary key default gen_random_uuid(),
  case_id uuid not null references public.cases (id) on delete cascade,
  job_id uuid not null references public.jobs (id) on delete cascade,
  pro_id uuid not null references public.pros (id) on delete cascade,
  shop_id uuid not null references public.shops (id) on delete restrict,
  status text not null default 'proposed'
    check (status in ('proposed', 'approved', 'declined', 'picked_up', 'at_shop', 'diagnosed', 'repairing',
                      'ready', 'delivered', 'cancelled')),
  declared_value_paise integer not null check (declared_value_paise between 0 and 10000000),
  promised_days smallint not null check (promised_days between 1 and 14),
  due_at timestamptz,
  pickup_code text not null default lpad((floor(random() * 10000))::int::text, 4, '0'),
  delivery_code text not null default lpad((floor(random() * 10000))::int::text, 4, '0'),
  note text check (char_length(note) <= 500),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
-- One live order per booking.
create unique index workshop_orders_live_idx on public.workshop_orders (case_id)
  where status not in ('declined', 'cancelled');
create index workshop_orders_shop_idx on public.workshop_orders (shop_id, status);
revoke all on public.workshop_orders from anon, authenticated;
alter table public.workshop_orders enable row level security;

create table public.workshop_events (
  id uuid primary key default gen_random_uuid(),
  order_id uuid not null references public.workshop_orders (id) on delete cascade,
  stage text not null,
  photos text[] not null default '{}' check (cardinality(photos) <= 4),
  note text check (char_length(note) <= 500),
  created_at timestamptz not null default now()
);
create index workshop_events_order_idx on public.workshop_events (order_id, created_at);
revoke all on public.workshop_events from anon, authenticated;
alter table public.workshop_events enable row level security;

-- Photos: workshop-photos/<case id>/<order id>/<file>. The expert on the job uploads; the customer, the expert
-- and staff read.
create function private.can_read_workshop_photo(p_name text) returns boolean
language sql stable security definer set search_path = ''
as $$
  select private.is_staff()
      or private.is_on_case(((storage.foldername(p_name))[1])::uuid)
      or exists (select 1 from public.cases c
                  where c.id = ((storage.foldername(p_name))[1])::uuid and c.customer_id = auth.uid())
$$;
revoke all on function private.can_read_workshop_photo(text) from public, anon;
grant execute on function private.can_read_workshop_photo(text) to authenticated;

insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('workshop-photos', 'workshop-photos', false, 5242880, array['image/jpeg', 'image/png', 'image/webp'])
on conflict (id) do nothing;

create policy "Expert on the job uploads workshop photos" on storage.objects
  for insert to authenticated
  with check (bucket_id = 'workshop-photos' and (select private.is_on_case(((storage.foldername(name))[1])::uuid)));
create policy "Read workshop photos you may see" on storage.objects
  for select to authenticated
  using (bucket_id = 'workshop-photos' and (select private.can_read_workshop_photo(name)));

-- Is a photo list valid for this order? Each path must be <case>/<order>/<file>; at most 4.
create function private.workshop_photos(p_order public.workshop_orders, p_photos jsonb) returns text[]
language plpgsql stable set search_path = ''
as $$
declare
  v_prefix text := p_order.case_id::text || '/' || p_order.id::text || '/';
  v_paths text[];
begin
  if p_photos is null or jsonb_typeof(p_photos) <> 'array' then
    return '{}';
  end if;
  if jsonb_array_length(p_photos) > 4
     or exists (select 1 from jsonb_array_elements(p_photos) e
                 where jsonb_typeof(e) <> 'string'
                    or left(e #>> '{}', char_length(v_prefix)) <> v_prefix
                    or char_length(e #>> '{}') > 200) then
    raise exception using errcode = 'P0001', message = 'invalid_photos';
  end if;
  select coalesce(array_agg(e #>> '{}'), '{}') into v_paths from jsonb_array_elements(p_photos) e;
  return v_paths;
end;
$$;
revoke all on function private.workshop_photos(public.workshop_orders, jsonb) from public, anon, authenticated;

-- Is this shop one the expert may use for this booking? Linked and approved for every appliance, active workshop.
create function private.pro_shop_ok(p_pro uuid, p_shop uuid, p_case uuid) returns boolean
language sql stable security definer set search_path = ''
as $$
  select exists (select 1 from public.case_appliances where case_id = p_case)
     and exists (select 1 from public.shops s join public.shop_links l on l.shop_id = s.id and l.pro_id = p_pro
                  where s.id = p_shop and s.status = 'active' and 'workshop' = any (s.abilities) and l.status = 'approved')
     and not exists (
       select 1 from public.case_appliances ca
        where ca.case_id = p_case
          and not exists (select 1 from public.shops s join public.shop_links l on l.shop_id = s.id and l.pro_id = p_pro
                           where s.id = p_shop and l.status = 'approved'
                             and ca.appliance_type = any (l.appliances) and ca.appliance_type = any (s.appliances)))
$$;
revoke all on function private.pro_shop_ok(uuid, uuid, uuid) from public, anon, authenticated;

-- Expert: the shops he can take this job to (linked, approved, active, handles every appliance), with the value cap.
-- Errors: not_found.
create function public.workshop_shops(p_job_id uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_job public.jobs;
begin
  select * into v_job from public.jobs where id = p_job_id and pro_id = auth.uid();
  if not found then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  return coalesce((
    select jsonb_agg(jsonb_build_object('id', s.id, 'name', s.name, 'address', s.address, 'phone', s.phone,
                                        'hours', s.hours, 'value_cap_paise', s.value_cap_paise) order by s.name)
      from public.shops s
     where private.pro_shop_ok(auth.uid(), s.id, v_job.case_id)
  ), '[]'::jsonb);
end;
$$;

-- Expert: propose taking the appliance to a shop. The quote must already be approved.
-- Errors: not_found, invalid_step, shop_not_ok, value_too_high, invalid_order.
create function public.workshop_propose(p_job_id uuid, p_shop_id uuid, p_value_paise integer, p_days integer)
returns uuid
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_job public.jobs;
  v_case public.cases;
  v_cap integer;
  v_id uuid;
begin
  select * into v_job from public.jobs where id = p_job_id and pro_id = auth.uid() for update;
  if not found then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  select * into v_case from public.cases where id = v_job.case_id for update;
  if v_case.trade <> 'appliances' or v_job.status <> 'started' or v_case.status <> 'approved' then
    raise exception using errcode = 'P0001', message = 'invalid_step';
  end if;
  if p_value_paise is null or p_value_paise < 0 or p_days is null or p_days not between 1 and 14 then
    raise exception using errcode = 'P0001', message = 'invalid_order';
  end if;
  if not private.pro_shop_ok(auth.uid(), p_shop_id, v_case.id) then
    raise exception using errcode = 'P0001', message = 'shop_not_ok';
  end if;
  select value_cap_paise into v_cap from public.shops where id = p_shop_id;
  if p_value_paise > v_cap then
    raise exception using errcode = 'P0001', message = 'value_too_high';
  end if;
  -- A new proposal replaces one the customer has not answered.
  update public.workshop_orders set status = 'cancelled', updated_at = now()
   where case_id = v_case.id and status = 'proposed';
  begin
    insert into public.workshop_orders (case_id, job_id, pro_id, shop_id, declared_value_paise, promised_days)
    values (v_case.id, v_job.id, auth.uid(), p_shop_id, p_value_paise, p_days)
    returning id into v_id;
  exception when unique_violation then
    raise exception using errcode = 'P0001', message = 'invalid_step';
  end;
  return v_id;
end;
$$;

-- Customer: approve or decline the shop. Declining ends the proposal; the expert can propose another.
-- Errors: not_found, invalid_step.
create function public.workshop_respond(p_case_id uuid, p_approve boolean)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_order public.workshop_orders;
begin
  select w.* into v_order from public.workshop_orders w join public.cases c on c.id = w.case_id
   where w.case_id = p_case_id and c.customer_id = auth.uid() and w.status = 'proposed' for update of w;
  if not found then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  update public.workshop_orders
     set status = case when p_approve then 'approved' else 'declined' end,
         due_at = case when p_approve then now() + make_interval(days => promised_days) end,
         updated_at = now()
   where id = v_order.id;
end;
$$;

-- Expert: pick the appliance up. Needs the customer's handover code and at least 2 photos.
-- Errors: not_found, invalid_step, wrong_code, invalid_photos, photos_needed.
create function public.workshop_pickup(p_order_id uuid, p_code text, p_photos jsonb, p_note text default null)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_order public.workshop_orders;
  v_paths text[];
begin
  select * into v_order from public.workshop_orders where id = p_order_id and pro_id = auth.uid() for update;
  if not found then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  if v_order.status <> 'approved' then
    raise exception using errcode = 'P0001', message = 'invalid_step';
  end if;
  if coalesce(p_code, '') <> v_order.pickup_code then
    raise exception using errcode = 'P0001', message = 'wrong_code';
  end if;
  v_paths := private.workshop_photos(v_order, p_photos);
  if cardinality(v_paths) < 2 then
    raise exception using errcode = 'P0001', message = 'photos_needed';
  end if;
  update public.workshop_orders set status = 'picked_up', updated_at = now() where id = v_order.id;
  insert into public.workshop_events (order_id, stage, photos, note)
  values (v_order.id, 'picked_up', v_paths, nullif(btrim(coalesce(p_note, '')), ''));
end;
$$;

-- Expert: record the next stage at the shop. picked_up -> at_shop (receipt, 2+ photos) -> diagnosed -> repairing
-- -> ready (1+ photo). Errors: not_found, invalid_step, invalid_photos, photos_needed.
create function public.workshop_stage(p_order_id uuid, p_to text, p_photos jsonb, p_note text default null)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_order public.workshop_orders;
  v_paths text[];
  v_need integer;
begin
  select * into v_order from public.workshop_orders where id = p_order_id and pro_id = auth.uid() for update;
  if not found then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  if not (
       (v_order.status = 'picked_up' and p_to = 'at_shop')
    or (v_order.status = 'at_shop' and p_to = 'diagnosed')
    or (v_order.status = 'diagnosed' and p_to = 'repairing')
    or (v_order.status = 'repairing' and p_to = 'ready')
  ) then
    raise exception using errcode = 'P0001', message = 'invalid_step';
  end if;
  v_paths := private.workshop_photos(v_order, p_photos);
  v_need := case p_to when 'at_shop' then 2 when 'ready' then 1 else 0 end;
  if cardinality(v_paths) < v_need then
    raise exception using errcode = 'P0001', message = 'photos_needed';
  end if;
  update public.workshop_orders set status = p_to, updated_at = now() where id = v_order.id;
  insert into public.workshop_events (order_id, stage, photos, note)
  values (v_order.id, p_to, v_paths, nullif(btrim(coalesce(p_note, '')), ''));
end;
$$;

-- Expert: hand the repaired appliance back. Needs the customer's delivery code and a photo. This finishes the
-- job (the same as marking the work done); payment is collected after.
-- Errors: not_found, invalid_step, wrong_code, invalid_photos, photos_needed.
create function public.workshop_deliver(p_order_id uuid, p_code text, p_photos jsonb, p_note text default null)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_order public.workshop_orders;
  v_paths text[];
begin
  select * into v_order from public.workshop_orders where id = p_order_id and pro_id = auth.uid() for update;
  if not found then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  if v_order.status <> 'ready' then
    raise exception using errcode = 'P0001', message = 'invalid_step';
  end if;
  if coalesce(p_code, '') <> v_order.delivery_code then
    raise exception using errcode = 'P0001', message = 'wrong_code';
  end if;
  v_paths := private.workshop_photos(v_order, p_photos);
  if cardinality(v_paths) < 1 then
    raise exception using errcode = 'P0001', message = 'photos_needed';
  end if;
  update public.workshop_orders set status = 'delivered', updated_at = now() where id = v_order.id;
  insert into public.workshop_events (order_id, stage, photos, note)
  values (v_order.id, 'delivered', v_paths, nullif(btrim(coalesce(p_note, '')), ''));
  update public.jobs set status = 'work_done', work_done_at = now() where id = v_order.job_id and status = 'started';
  update public.job_extensions set status = 'expired', decided_at = now() where job_id = v_order.job_id and status = 'pending';
  update public.cases set status = 'completed' where id = v_order.case_id;
end;
$$;

-- Customer or the expert on the job: the workshop order for a booking, with its steps and photo paths. The
-- customer also gets the codes: the handover code once approved, the delivery code once ready.
create function public.workshop_for_case(p_case_id uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_order public.workshop_orders;
  v_customer boolean;
begin
  select exists (select 1 from public.cases c where c.id = p_case_id and c.customer_id = auth.uid()) into v_customer;
  if not (v_customer or private.is_on_case(p_case_id) or private.is_staff()) then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  select * into v_order from public.workshop_orders
   where case_id = p_case_id and status not in ('declined', 'cancelled')
   order by created_at desc limit 1;
  if not found then
    -- The customer is told when a proposal was declined or cancelled, so the app can stop showing it.
    return null;
  end if;
  return jsonb_build_object(
    'id', v_order.id, 'status', v_order.status, 'declared_value_paise', v_order.declared_value_paise,
    'promised_days', v_order.promised_days, 'due_at', v_order.due_at,
    'overdue', v_order.due_at is not null and v_order.due_at < now() and v_order.status <> 'delivered',
    'pickup_code', case when v_customer and v_order.status = 'approved' then v_order.pickup_code end,
    'delivery_code', case when v_customer and v_order.status = 'ready' then v_order.delivery_code end,
    'shop', (select jsonb_build_object('name', s.name, 'address', s.address, 'phone', s.phone, 'hours', s.hours)
               from public.shops s where s.id = v_order.shop_id),
    'events', coalesce((select jsonb_agg(jsonb_build_object('stage', e.stage, 'photos', e.photos, 'note', e.note,
                                                            'at', e.created_at) order by e.created_at)
                          from public.workshop_events e where e.order_id = v_order.id), '[]'::jsonb));
end;
$$;

-- Staff: workshop orders, open ones first, overdue marked. Optional status filter.
create function public.staff_workshop_orders(p_status text default null)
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
             'id', w.id, 'case_id', w.case_id, 'status', w.status, 'declared_value_paise', w.declared_value_paise,
             'due_at', w.due_at, 'created_at', w.created_at, 'updated_at', w.updated_at,
             'overdue', w.due_at is not null and w.due_at < now() and w.status not in ('delivered', 'cancelled', 'declined'),
             'title', c.title, 'shop_name', s.name, 'shop_phone', s.phone, 'pro_name', p.full_name, 'pro_phone', pau.phone,
             'customer_name', cu.full_name, 'customer_phone', au.phone,
             'last_stage_at', (select max(e.created_at) from public.workshop_events e where e.order_id = w.id)
           ) order by (w.status in ('delivered', 'cancelled', 'declined')), w.updated_at desc)
      from public.workshop_orders w
      join public.cases c on c.id = w.case_id
      join public.shops s on s.id = w.shop_id
      join public.pros p on p.id = w.pro_id
      join auth.users pau on pau.id = w.pro_id
      join public.profiles cu on cu.id = c.customer_id
      join auth.users au on au.id = c.customer_id
     where p_status is null or w.status = p_status
  ), '[]'::jsonb);
end;
$$;

-- Staff: end an order that is stuck (needs a note). Errors: not_found, invalid_step, invalid_note.
create function public.staff_cancel_workshop(p_order_id uuid, p_note text)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_note text := nullif(btrim(coalesce(p_note, '')), '');
begin
  if not (select private.is_staff()) then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  if v_note is null or char_length(v_note) > 500 then
    raise exception using errcode = 'P0001', message = 'invalid_note';
  end if;
  update public.workshop_orders set status = 'cancelled', note = v_note, updated_at = now()
   where id = p_order_id and status not in ('delivered', 'cancelled', 'declined');
  if not found then
    raise exception using errcode = 'P0001', message = 'invalid_step';
  end if;
end;
$$;

-- Staff: set how much one appliance can be worth at a shop (1,000 to 100,000 rupees, in paise).
create function public.staff_set_shop_cap(p_shop_id uuid, p_paise integer)
returns void
language plpgsql
security definer
set search_path = ''
as $$
begin
  if not (select private.is_staff()) then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  if p_paise is null or p_paise not between 100000 and 10000000 then
    raise exception using errcode = 'P0001', message = 'invalid_shop';
  end if;
  update public.shops set value_cap_paise = p_paise where id = p_shop_id;
  if not found then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
end;
$$;

revoke execute on function public.workshop_shops(uuid), public.workshop_propose(uuid, uuid, integer, integer),
  public.workshop_respond(uuid, boolean), public.workshop_pickup(uuid, text, jsonb, text),
  public.workshop_stage(uuid, text, jsonb, text), public.workshop_deliver(uuid, text, jsonb, text),
  public.workshop_for_case(uuid), public.staff_workshop_orders(text), public.staff_cancel_workshop(uuid, text),
  public.staff_set_shop_cap(uuid, integer) from public, anon;
grant execute on function public.workshop_shops(uuid), public.workshop_propose(uuid, uuid, integer, integer),
  public.workshop_respond(uuid, boolean), public.workshop_pickup(uuid, text, jsonb, text),
  public.workshop_stage(uuid, text, jsonb, text), public.workshop_deliver(uuid, text, jsonb, text),
  public.workshop_for_case(uuid), public.staff_workshop_orders(text), public.staff_cancel_workshop(uuid, text),
  public.staff_set_shop_cap(uuid, integer) to authenticated;

-- Staff shop list now carries the value cap.
create or replace function public.staff_shops(p_status text default null)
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
             'id', s.id, 'name', s.name, 'address', s.address, 'pincode', s.pincode,
             'lat', extensions.st_y(s.location::extensions.geometry), 'lng', extensions.st_x(s.location::extensions.geometry),
             'phone', s.phone, 'hours', s.hours, 'abilities', s.abilities, 'appliances', s.appliances,
             'address_proof_kind', s.address_proof_kind, 'status', s.status,
             'owner_name', s.owner_name, 'licence_note', s.licence_note, 'owner_id_last4', s.owner_id_last4,
             'deposit_paise', s.deposit_paise, 'value_cap_paise', s.value_cap_paise,
             'visited_at', s.visited_at, 'note', s.note, 'created_at', s.created_at
           ) order by (s.status in ('rejected', 'paused')), s.created_at desc)
      from public.shops s
     where p_status is null or s.status = p_status
  ), '[]'::jsonb);
end;
$$;

-- Claims show the shop the appliance was repaired at, so the problem goes back to the same place.
create or replace function public.staff_claims(p_status text default null)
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
             'pro_name', p.full_name, 'pro_phone', pau.phone,
             'shop_name', (select s.name from public.workshop_orders o join public.shops s on s.id = o.shop_id
                            where o.case_id = w.case_id and o.status = 'delivered' limit 1),
             'shop_phone', (select s.phone from public.workshop_orders o join public.shops s on s.id = o.shop_id
                             where o.case_id = w.case_id and o.status = 'delivered' limit 1)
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

-- pro_jobs now carries the case id (the app needs it to read the workshop order).
create or replace function public.pro_jobs()
returns jsonb
language sql
security definer
set search_path = ''
as $$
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
$$;

-- Marking the work done at home is not allowed while the appliance is out at a shop.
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
  if p_to = 'en_route' and v_job.next_visit_start is not null
     and now() < v_job.next_visit_start - interval '2 hours' then
    raise exception using errcode = 'P0001', message = 'too_early';
  end if;
  if p_to = 'started' and coalesce(p_code, '') <> v_job.start_code then
    raise exception using errcode = 'P0001', message = 'wrong_code';
  end if;
  if p_to = 'work_done' and exists (select 1 from public.workshop_orders w where w.case_id = v_job.case_id
                                   and w.status not in ('delivered', 'cancelled', 'declined')) then
    raise exception using errcode = 'P0001', message = 'workshop_open';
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
  -- Marking the work done ends any request for another day still waiting.
  if p_to = 'work_done' then
    update public.job_extensions set status = 'expired', decided_at = now()
     where job_id = p_job_id and status = 'pending';
  end if;
  update public.cases
     set status = case
                    when p_to = 'started' and v_job.visit_no > 1 then status
                    when p_to = 'started' and job_type = 'diagnose_and_fix' then 'inspected'::public.case_status
                    when p_to = 'started' then 'in_progress'::public.case_status
                    when p_to = 'work_done' then 'completed'::public.case_status
                    else status
                  end
   where id = v_job.case_id;
end;
$$;

-- Cash is not collected until the appliance has been handed back.
create or replace function public.collect_cash(p_job_id uuid)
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
